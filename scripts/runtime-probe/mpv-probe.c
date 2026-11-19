/*
 * mpv-probe - drives libmpv (client API only) over one media file and prints what the playback line delivers as JSON lines.
 *
 * It exists for the runtime differential test (scripts/compare-runtimes.py): the same program is run once against the old and
 * once against the new runtime's libmpv, selected with DYLD_LIBRARY_PATH. Nothing here opens a window or an audio device:
 * every run uses vo=null / ao=null, or encode mode (framemd5 into a file).
 *
 *   mpv-probe --file FILE [--sub FILE]... [--af NAME=GRAPH]... [--start SECONDS|auto] [--work DIR]
 *             [--limit SECONDS] [--grid-ms N] [--phases identity,tracks,frames,subtitles] [--raw-dir DIR] --audio-format s32le|f32le
 *
 * Output: one JSON object per line on stdout, always ending with {"type":"done"} on success. A failure prints one
 * {"type":"error",...} line and exits non-zero; the caller must treat a result without the "done" line as no result at all.
 *
 *   {"type":"identity", "mpvVersion", "ffmpegVersion", "image", "ffmpegImages": {libname: path}}
 *   {"type":"tracks", "track-list", "duration", "chapter-list", "video-params", "audio-params", "file-format"}
 *   {"type":"frames", "name": "plain"|"seek"|"filter", "filter": NAME|null, "start": SECONDS|null,
 *                     "headers": ["#..."], "frames": [[stream, dts, pts, duration, size, "md5"], ...]}
 *   {"type":"raw", "name": "plain"|"seek"|"filter", "filter": NAME|null, "start": SECONDS|null, "file": NAME, "format": "s32le"|"f32le", "bytes": N}
 *                     (only with --raw-dir: the frames phase then writes the audio of every run as raw samples into DIR instead
 *                      of hashing it, so that two runtimes can be compared sample by sample.)
 *
 * Audio precision: every frames run (hashed or raw) encodes the audio as --audio-format, so that nothing of a sample is cut off
 * before it is hashed or written: s32le holds every sample of a lossless source (24 bit included) exactly, f32le every sample of a
 * lossy float decoder. A run through an audio graph (--af) is always f32le, because the graph computes in floating point.
 *   {"type":"subtitles", "key", "codec", "cues": [[startMs, endMs, "text"], ...], "ass": ["text-ass"|null, ...]}
 *   {"type":"note", "message"}
 *
 * Why the subtitle timeline is walked with exact seeks on a fixed grid: see walk_subtitle().
 */
#define _DARWIN_C_SOURCE
#include <dlfcn.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <mpv/client.h>

#define MAX_LIST 64
#define LOG_CAP 2048

/* ------------------------------------------------------------------------------------------------------------------------- */
/* output                                                                                                                    */

typedef struct {
    char *p;
    size_t n, cap;
} Buf;

static void b_reserve(Buf *b, size_t extra)
{
    if (b->n + extra + 1 <= b->cap)
        return;
    size_t cap = b->cap ? b->cap : 256;
    while (cap < b->n + extra + 1)
        cap *= 2;
    char *p = realloc(b->p, cap);
    if (!p) {
        static const char m[] = "{\"type\":\"error\",\"phase\":\"memory\",\"message\":\"out of memory\"}\n";
        (void)!write(1, m, sizeof m - 1);
        _exit(2);
    }
    b->p = p;
    b->cap = cap;
}

static void b_put(Buf *b, const char *s, size_t n)
{
    b_reserve(b, n);
    memcpy(b->p + b->n, s, n);
    b->n += n;
    b->p[b->n] = 0;
}

static void b_str(Buf *b, const char *s) { b_put(b, s, strlen(s)); }

static void b_fmt(Buf *b, const char *fmt, ...)
{
    char tmp[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(tmp, sizeof tmp, fmt, ap);
    va_end(ap);
    if (n < 0)
        return;
    if ((size_t)n >= sizeof tmp)
        n = (int)sizeof tmp - 1;
    b_put(b, tmp, (size_t)n);
}

static void b_free(Buf *b)
{
    free(b->p);
    b->p = NULL;
    b->n = b->cap = 0;
}

/* A JSON string. Invalid UTF-8 is replaced by U+FFFD so that the line is always valid JSON. */
static void b_json(Buf *b, const char *s)
{
    b_put(b, "\"", 1);
    const unsigned char *u = (const unsigned char *)(s ? s : "");
    while (*u) {
        unsigned char c = *u;
        if (c == '"' || c == '\\') {
            char e[2] = {'\\', (char)c};
            b_put(b, e, 2);
            u++;
        } else if (c == '\n') {
            b_str(b, "\\n");
            u++;
        } else if (c == '\r') {
            b_str(b, "\\r");
            u++;
        } else if (c == '\t') {
            b_str(b, "\\t");
            u++;
        } else if (c < 0x20) {
            b_fmt(b, "\\u%04x", c);
            u++;
        } else if (c < 0x80) {
            b_put(b, (const char *)u, 1);
            u++;
        } else {
            int len = (c >= 0xF0 && c < 0xF5) ? 4 : (c >= 0xE0) ? 3 : (c >= 0xC2 && c < 0xE0) ? 2 : 0;
            int ok = len > 0 && !(c >= 0xF5);
            for (int i = 1; ok && i < len; i++)
                if ((u[i] & 0xC0) != 0x80)
                    ok = 0;
            if (ok && len == 3 && c == 0xE0 && u[1] < 0xA0)
                ok = 0;
            if (ok && len == 3 && c == 0xED && u[1] >= 0xA0)
                ok = 0;
            if (ok && len == 4 && c == 0xF0 && u[1] < 0x90)
                ok = 0;
            if (ok && len == 4 && c == 0xF4 && u[1] >= 0x90)
                ok = 0;
            if (ok) {
                b_put(b, (const char *)u, (size_t)len);
                u += len;
            } else {
                b_str(b, "\\ufffd");
                u++;
            }
        }
    }
    b_put(b, "\"", 1);
}

static void emit(Buf *line)
{
    b_put(line, "\n", 1);
    size_t off = 0;
    while (off < line->n) {
        ssize_t w = write(1, line->p + off, line->n - off);
        if (w <= 0)
            _exit(2);
        off += (size_t)w;
    }
}

static void note(const char *fmt, ...)
{
    char msg[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    Buf b = {0};
    b_str(&b, "{\"type\":\"note\",\"message\":");
    b_json(&b, msg);
    b_str(&b, "}");
    emit(&b);
    b_free(&b);
}

static void die(const char *phase, const char *fmt, ...)
{
    char msg[2400];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    Buf b = {0};
    b_str(&b, "{\"type\":\"error\",\"phase\":");
    b_json(&b, phase);
    b_str(&b, ",\"message\":");
    b_json(&b, msg);
    b_str(&b, "}");
    emit(&b);
    exit(2);
}

static void on_alarm(int sig)
{
    static const char m[] = "{\"type\":\"error\",\"phase\":\"timeout\",\"message\":\"wall-clock limit reached\"}\n";
    (void)sig;
    (void)!write(1, m, sizeof m - 1);
    _exit(124);
}

/* ------------------------------------------------------------------------------------------------------------------------- */
/* mpv_node as JSON                                                                                                          */

static const char *base_name(const char *path)
{
    const char *s = strrchr(path, '/');
    return s ? s + 1 : path;
}

static void node_json(Buf *b, const mpv_node *n, const char *key)
{
    switch (n->format) {
    case MPV_FORMAT_STRING:
        /* A file name of an external track is reduced to its last component: no path of the machine in the result. */
        b_json(b, key && !strcmp(key, "external-filename") ? base_name(n->u.string) : n->u.string);
        break;
    case MPV_FORMAT_FLAG:
        b_str(b, n->u.flag ? "true" : "false");
        break;
    case MPV_FORMAT_INT64:
        b_fmt(b, "%lld", (long long)n->u.int64);
        break;
    case MPV_FORMAT_DOUBLE:
        if (isfinite(n->u.double_))
            b_fmt(b, "%.17g", n->u.double_);
        else
            b_str(b, "null");
        break;
    case MPV_FORMAT_NODE_ARRAY:
        b_str(b, "[");
        for (int i = 0; i < n->u.list->num; i++) {
            if (i)
                b_str(b, ",");
            node_json(b, &n->u.list->values[i], NULL);
        }
        b_str(b, "]");
        break;
    case MPV_FORMAT_NODE_MAP:
        b_str(b, "{");
        for (int i = 0; i < n->u.list->num; i++) {
            if (i)
                b_str(b, ",");
            b_json(b, n->u.list->keys[i]);
            b_str(b, ":");
            node_json(b, &n->u.list->values[i], n->u.list->keys[i]);
        }
        b_str(b, "}");
        break;
    default:
        b_str(b, "null");
    }
}

/* ------------------------------------------------------------------------------------------------------------------------- */
/* configuration                                                                                                             */

typedef struct {
    const char *name;
    const char *graph;
} Filter;

typedef struct {
    const char *file;
    const char *subs[MAX_LIST];
    int nsubs;
    Filter filters[MAX_LIST];
    int nfilters;
    const char *start; /* NULL: no seek run; "auto": middle of the duration */
    const char *work;
    int limit;
    int grid_ms;
    const char *raw_dir; /* NULL: framemd5 runs; else audio-only raw dumps into this folder */
    const char *audio_format; /* "s32le" or "f32le": the sample format of the plain and seek runs (graph runs are f32le) */
    int do_identity, do_tracks, do_frames, do_subtitles;
} Cfg;

/* One embedded or external text subtitle track as found by the tracks phase. */
typedef struct {
    char key[32];
    char codec[64];
    int id;           /* mpv track id; only valid for embedded tracks */
    int external;     /* index into Cfg.subs, or -1 */
} SubTrack;

static SubTrack g_subtracks[MAX_LIST];
static int g_nsubtracks;
static double g_duration = -1;

/* Options of every run. Anything that could make the result depend on the machine, the user or a script is switched off. */
static const char *const COMMON[][2] = {
    {"config", "no"},
    {"load-scripts", "no"},
    {"ytdl", "no"},
    {"terminal", "no"},
    {"audio-display", "no"},
    {"hwdec", "no"},
    {"vd-lavc-threads", "1"},
    {"ao", "null"},
    {"vo", "null"},
    {"untimed", "yes"},
    {"cache", "no"},
    /* Local files only: a playlist may not make libmpv open a network address. "%16%" is mpv's length prefix for a value with commas. */
    {"demuxer-lavf-o", "protocol_whitelist=%16%file,crypto,data"},
    {"sub-auto", "no"},
    {"audio-file-auto", "no"},
    {"cover-art-auto", "no"},
    {"resume-playback", "no"},
    {"save-position-on-quit", "no"},
    {"input-default-bindings", "no"},
    {"input-vo-keyboard", "no"},
    {"osc", "no"},
    {"keep-open", "no"},
    {"hr-seek", "yes"},
    {NULL, NULL},
};

typedef struct {
    mpv_handle *h;
    char log[LOG_CAP];
} Session;

static void log_add(Session *s, const mpv_event_log_message *m)
{
    size_t have = strlen(s->log);
    if (have >= LOG_CAP - 2)
        return;
    const char *t = m->text ? m->text : "";
    snprintf(s->log + have, LOG_CAP - have, "%s%s: %s", have ? " | " : "", m->prefix ? m->prefix : "", t);
    size_t n = strlen(s->log);
    while (n && (s->log[n - 1] == '\n' || s->log[n - 1] == '\r'))
        s->log[--n] = 0;
}

static void set_opt(Session *s, const char *phase, const char *k, const char *v)
{
    int e = mpv_set_option_string(s->h, k, v);
    if (e < 0)
        die(phase, "option %s=%s refused by libmpv: %s", k, v, mpv_error_string(e));
}

/* extra: NULL-terminated key/value pairs applied after the common set. */
static Session *open_session(const char *phase, const char *const extra[][2])
{
    Session *s = calloc(1, sizeof *s);
    if (!s)
        die(phase, "out of memory");
    s->h = mpv_create();
    if (!s->h)
        die(phase, "mpv_create failed");
    for (int i = 0; COMMON[i][0]; i++)
        set_opt(s, phase, COMMON[i][0], COMMON[i][1]);
    for (int i = 0; extra && extra[i][0]; i++)
        set_opt(s, phase, extra[i][0], extra[i][1]);
    mpv_request_log_messages(s->h, "error");
    int e = mpv_initialize(s->h);
    if (e < 0)
        die(phase, "mpv_initialize failed: %s %s", mpv_error_string(e), s->log);
    return s;
}

static void close_session(Session *s)
{
    mpv_terminate_destroy(s->h);
    free(s);
}

static void load(Session *s, const char *phase, const char *file)
{
    const char *cmd[] = {"loadfile", file, "replace", NULL};
    int e = mpv_command(s->h, cmd);
    if (e < 0)
        die(phase, "loadfile failed: %s", mpv_error_string(e));
}

/* Waits for one event id. Returns it, or MPV_EVENT_END_FILE / MPV_EVENT_SHUTDOWN when playback ended first (end-file with an
 * error is fatal: the sample cannot be played by this libmpv). */
static int wait_for(Session *s, const char *phase, int want)
{
    for (;;) {
        mpv_event *ev = mpv_wait_event(s->h, 1.0);
        switch (ev->event_id) {
        case MPV_EVENT_NONE:
            break;
        case MPV_EVENT_LOG_MESSAGE:
            log_add(s, ev->data);
            break;
        case MPV_EVENT_END_FILE: {
            mpv_event_end_file *ef = ev->data;
            if (ef->reason == MPV_END_FILE_REASON_ERROR) {
                /* libmpv hands out a pending event before a pending log message: the message that says why playback failed may
                 * still be queued behind this event. Read what is queued (not wait for more) so that the error names its cause. */
                for (int drained = 0; drained < 64; drained++) {
                    mpv_event *more = mpv_wait_event(s->h, 0);
                    if (more->event_id == MPV_EVENT_LOG_MESSAGE)
                        log_add(s, more->data);
                    else if (more->event_id == MPV_EVENT_NONE)
                        break;
                }
                die(phase, "playback failed: %s %s", mpv_error_string(ef->error), s->log);
            }
            return MPV_EVENT_END_FILE;
        }
        case MPV_EVENT_SHUTDOWN:
            return MPV_EVENT_SHUTDOWN;
        default:
            if ((int)ev->event_id == want)
                return want;
        }
    }
}

static int get_node(Session *s, const char *name, mpv_node *out)
{
    return mpv_get_property(s->h, name, MPV_FORMAT_NODE, out);
}

/* "key":value for a node property, null when the property is unavailable (for example audio-params of a silent file). */
static void put_prop(Buf *b, Session *s, const char *name, const char *key)
{
    b_json(b, key);
    b_str(b, ":");
    mpv_node n;
    if (get_node(s, name, &n) < 0) {
        b_str(b, "null");
        return;
    }
    node_json(b, &n, NULL);
    mpv_free_node_contents(&n);
}

/* ------------------------------------------------------------------------------------------------------------------------- */
/* phase: identity                                                                                                           */

static void phase_identity(void)
{
    Buf b = {0};
    Dl_info info;
    memset(&info, 0, sizeof info);
    if (!dladdr((void *)mpv_create, &info) || !info.dli_fname)
        die("identity", "dladdr could not locate the image that contains mpv_create");
    Session *s = open_session("identity", NULL);
    char *mv = mpv_get_property_string(s->h, "mpv-version");
    char *fv = mpv_get_property_string(s->h, "ffmpeg-version");
    b_str(&b, "{\"type\":\"identity\",\"mpvVersion\":");
    b_json(&b, mv);
    b_str(&b, ",\"ffmpegVersion\":");
    b_json(&b, fv);
    b_str(&b, ",\"image\":");
    b_json(&b, info.dli_fname);
    /* The FFmpeg libraries libmpv really uses: looked up by symbol in the running process, never linked by this program. */
    static const char *const syms[][2] = {
        {"avcodec", "avcodec_version"},   {"avformat", "avformat_version"}, {"avfilter", "avfilter_version"},
        {"avutil", "avutil_version"},     {"swresample", "swresample_version"}, {"swscale", "swscale_version"},
        {NULL, NULL},
    };
    b_str(&b, ",\"ffmpegImages\":{");
    for (int i = 0; syms[i][0]; i++) {
        void *sym = dlsym(RTLD_DEFAULT, syms[i][1]);
        Dl_info di;
        memset(&di, 0, sizeof di);
        if (i)
            b_str(&b, ",");
        b_json(&b, syms[i][0]);
        b_str(&b, ":");
        b_json(&b, sym && dladdr(sym, &di) && di.dli_fname ? di.dli_fname : "");
    }
    b_str(&b, "}}");
    emit(&b);
    b_free(&b);
    mpv_free(mv);
    mpv_free(fv);
    close_session(s);
}

/* ------------------------------------------------------------------------------------------------------------------------- */
/* phase: tracks                                                                                                             */

static int is_bitmap_codec(const char *codec)
{
    static const char *const bitmap[] = {"dvd_subtitle", "hdmv_pgs_subtitle", "dvb_subtitle", "xsub", "dvb_teletext", NULL};
    for (int i = 0; bitmap[i]; i++)
        if (!strcmp(codec, bitmap[i]))
            return 1;
    return 0;
}

static void collect_subtracks(Session *s)
{
    mpv_node tl;
    g_nsubtracks = 0;
    if (get_node(s, "track-list", &tl) < 0 || tl.format != MPV_FORMAT_NODE_ARRAY)
        return;
    int emb = 0, ext = 0;
    for (int i = 0; i < tl.u.list->num && g_nsubtracks < MAX_LIST; i++) {
        mpv_node *t = &tl.u.list->values[i];
        if (t->format != MPV_FORMAT_NODE_MAP)
            continue;
        const char *type = "", *codec = "";
        int64_t id = 0;
        int external = 0;
        for (int k = 0; k < t->u.list->num; k++) {
            const char *key = t->u.list->keys[k];
            mpv_node *v = &t->u.list->values[k];
            if (!strcmp(key, "type") && v->format == MPV_FORMAT_STRING)
                type = v->u.string;
            else if (!strcmp(key, "codec") && v->format == MPV_FORMAT_STRING)
                codec = v->u.string;
            else if (!strcmp(key, "id") && v->format == MPV_FORMAT_INT64)
                id = v->u.int64;
            else if (!strcmp(key, "external") && v->format == MPV_FORMAT_FLAG)
                external = v->u.flag;
        }
        if (strcmp(type, "sub"))
            continue;
        SubTrack *st = &g_subtracks[g_nsubtracks++];
        memset(st, 0, sizeof *st);
        snprintf(st->codec, sizeof st->codec, "%s", codec);
        st->id = (int)id;
        st->external = -1;
        if (external) {
            snprintf(st->key, sizeof st->key, "ext%d", ++ext);
            st->external = ext - 1;
        } else {
            snprintf(st->key, sizeof st->key, "emb%d", ++emb);
        }
    }
    mpv_free_node_contents(&tl);
}

static void phase_tracks(const Cfg *c)
{
    static const char *const extra[][2] = {{"pause", "yes"}, {NULL, NULL}};
    Session *s = open_session("tracks", extra);
    load(s, "tracks", c->file);
    if (wait_for(s, "tracks", MPV_EVENT_FILE_LOADED) != MPV_EVENT_FILE_LOADED)
        die("tracks", "file ended before it was loaded %s", s->log);
    for (int i = 0; i < c->nsubs; i++) {
        const char *cmd[] = {"sub-add", c->subs[i], "cached", NULL};
        int e = mpv_command(s->h, cmd);
        if (e < 0)
            die("tracks", "sub-add %s failed: %s", base_name(c->subs[i]), mpv_error_string(e));
    }
    if (wait_for(s, "tracks", MPV_EVENT_PLAYBACK_RESTART) != MPV_EVENT_PLAYBACK_RESTART)
        die("tracks", "playback ended before the first frame %s", s->log);

    Buf b = {0};
    b_str(&b, "{\"type\":\"tracks\",");
    put_prop(&b, s, "track-list", "track-list");
    b_str(&b, ",");
    put_prop(&b, s, "duration", "duration");
    b_str(&b, ",");
    put_prop(&b, s, "chapter-list", "chapter-list");
    b_str(&b, ",");
    put_prop(&b, s, "video-params", "video-params");
    b_str(&b, ",");
    put_prop(&b, s, "audio-params", "audio-params");
    b_str(&b, ",");
    put_prop(&b, s, "file-format", "file-format");
    b_str(&b, "}");
    emit(&b);
    b_free(&b);

    double d;
    g_duration = mpv_get_property(s->h, "duration", MPV_FORMAT_DOUBLE, &d) >= 0 ? d : -1;
    collect_subtracks(s);
    close_session(s);
}

/* ------------------------------------------------------------------------------------------------------------------------- */
/* phase: frames (encode mode)                                                                                               */

static char *read_whole(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f)
        return NULL;
    size_t cap = 1 << 16, n = 0;
    char *p = malloc(cap + 1);
    size_t r;
    while (p && (r = fread(p + n, 1, cap - n, f)) > 0) {
        n += r;
        if (n == cap) {
            cap *= 2;
            p = realloc(p, cap + 1);
        }
    }
    fclose(f);
    if (!p)
        return NULL;
    p[n] = 0;
    *len = n;
    return p;
}

/* framemd5 file -> {"headers": [...], "frames": [[stream, dts, pts, duration, size, "md5"], ...]} */
static void framemd5_json(Buf *b, char *text, const char *phase)
{
    Buf hdr = {0}, frm = {0};
    int nh = 0, nf = 0;
    for (char *line = strtok(text, "\n"); line; line = strtok(NULL, "\n")) {
        size_t n = strlen(line);
        while (n && (line[n - 1] == '\r' || line[n - 1] == ' '))
            line[--n] = 0;
        if (!n)
            continue;
        if (line[0] == '#') {
            if (nh++)
                b_str(&hdr, ",");
            b_json(&hdr, line);
            continue;
        }
        long long v[5];
        int used = 0;
        if (sscanf(line, " %lld , %lld , %lld , %lld , %lld ,%n", &v[0], &v[1], &v[2], &v[3], &v[4], &used) != 5 || used <= 0)
            die(phase, "unparsable framemd5 line: %s", line);
        /* Everything after the size is the hash column: the md5, followed by ", S=<n>, <size>, <md5>" per side data (the first
         * Opus frame carries skip-samples side data). It is kept whole so that a side data difference is a difference. */
        const char *hash = line + used;
        while (*hash == ' ')
            hash++;
        if (!*hash)
            die(phase, "framemd5 line without a hash: %s", line);
        if (nf++)
            b_str(&frm, ",");
        b_fmt(&frm, "[%lld,%lld,%lld,%lld,%lld,", v[0], v[1], v[2], v[3], v[4]);
        b_json(&frm, hash);
        b_str(&frm, "]");
    }
    b_str(b, "\"headers\":[");
    if (hdr.p)
        b_put(b, hdr.p, hdr.n);
    b_str(b, "],\"frames\":[");
    if (frm.p)
        b_put(b, frm.p, frm.n);
    b_str(b, "]");
    b_free(&hdr);
    b_free(&frm);
}

/* One encode-mode run: what mpv's own decode (and audio filter chain) delivers, hashed per frame. Subtitles are switched off
 * (sid=no): rendering them into the frames would test libass and fonts, which this layer does not cover. */
static void encode_run(const Cfg *c, const char *name, const char *filter_name, const char *start, const char *graph, int serial)
{
    char out[4096], af[4096], raw_name[64], codec[32];
    const char *audio_format = graph ? "f32le" : c->audio_format;
    snprintf(out, sizeof out, "%s/probe-%ld-%d.framemd5", c->work, (long)getpid(), serial); /* the process id: runs may share a work folder */
    snprintf(raw_name, sizeof raw_name, "raw-%d.pcm", serial);
    snprintf(codec, sizeof codec, "pcm_%s", audio_format);
    if (c->raw_dir)
        snprintf(out, sizeof out, "%s/%s", c->raw_dir, raw_name);
    const char *extra[14][2];
    int n = 0;
    extra[n][0] = "o", extra[n++][1] = out;
    if (c->raw_dir) {
        /* Audio only, the same decoder and filter chain as the framemd5 run, written as bare little-endian samples. */
        extra[n][0] = "of", extra[n++][1] = audio_format;
        extra[n][0] = "vid", extra[n++][1] = "no";
    } else {
        extra[n][0] = "of", extra[n++][1] = "framemd5";
        extra[n][0] = "ovc", extra[n++][1] = "rawvideo";
    }
    extra[n][0] = "oac", extra[n++][1] = codec;
    extra[n][0] = "sid", extra[n++][1] = "no";
    /* Without this, encode mode mixes everything down to stereo (measured), which would hide multichannel differences. */
    extra[n][0] = "audio-channels", extra[n++][1] = "auto";
    if (start)
        extra[n][0] = "start", extra[n++][1] = start;
    if (graph) {
        snprintf(af, sizeof af, "lavfi=[%s]", graph);
        extra[n][0] = "af", extra[n++][1] = af;
    }
    extra[n][0] = NULL, extra[n][1] = NULL;

    Session *s = open_session(name, (const char *const(*)[2])extra);
    load(s, name, c->file);
    int ended = wait_for(s, name, MPV_EVENT_END_FILE);
    if (ended != MPV_EVENT_END_FILE)
        die(name, "encode run did not reach the end of the file %s", s->log);
    char logcopy[LOG_CAP];
    snprintf(logcopy, sizeof logcopy, "%s", s->log);
    close_session(s); /* finishes the muxer: the file is complete only now */
    if (logcopy[0]) {
        unlink(out);
        die(name, "libmpv reported errors during the run: %s", logcopy);
    }

    size_t len = 0;
    char *text = read_whole(out, &len);
    if (!text)
        die(name, "encode mode wrote no output file");
    if (c->raw_dir) {
        free(text);
        Buf r = {0};
        b_str(&r, "{\"type\":\"raw\",\"name\":");
        b_json(&r, graph ? "filter" : start ? "seek" : "plain");
        b_str(&r, ",\"filter\":");
        if (filter_name)
            b_json(&r, filter_name);
        else
            b_str(&r, "null");
        b_str(&r, ",\"start\":");
        if (start)
            b_str(&r, start);
        else
            b_str(&r, "null");
        b_str(&r, ",\"file\":");
        b_json(&r, raw_name);
        b_str(&r, ",\"format\":");
        b_json(&r, audio_format);
        b_fmt(&r, ",\"bytes\":%zu}", len);
        emit(&r);
        b_free(&r);
        return;
    }
    unlink(out);
    Buf b = {0};
    b_str(&b, "{\"type\":\"frames\",\"name\":");
    b_json(&b, graph ? "filter" : start ? "seek" : "plain");
    b_str(&b, ",\"filter\":");
    if (filter_name)
        b_json(&b, filter_name);
    else
        b_str(&b, "null");
    b_str(&b, ",\"start\":");
    if (start)
        b_str(&b, start);
    else
        b_str(&b, "null");
    b_str(&b, ",");
    framemd5_json(&b, text, name);
    b_str(&b, "}");
    free(text);
    emit(&b);
    b_free(&b);
}

static void phase_frames(const Cfg *c)
{
    int serial = 0;
    encode_run(c, "frames-plain", NULL, NULL, NULL, serial++);
    char start[64] = "";
    if (c->start && !strcmp(c->start, "auto")) {
        if (g_duration > 0)
            snprintf(start, sizeof start, "%.3f", floor(g_duration * 500.0) / 1000.0);
        else
            note("seek run skipped: duration unknown");
    } else if (c->start) {
        snprintf(start, sizeof start, "%s", c->start);
    }
    if (start[0])
        encode_run(c, "frames-seek", NULL, start, NULL, serial++);
    for (int i = 0; i < c->nfilters; i++)
        encode_run(c, "frames-filter", c->filters[i].name, NULL, c->filters[i].graph, serial++);
}

/* ------------------------------------------------------------------------------------------------------------------------- */
/* phase: subtitles                                                                                                          */

typedef struct {
    long long start_ms, end_ms;
    char *text, *ass;
} Cue;

/*
 * How a text subtitle track is walked to its end without a window.
 *
 * Measured with this libmpv (see the lane report): playing untimed with vo=null and observing sub-text / sub-start / sub-end
 * loses cues, because property observation delivers only the latest value between two event reads and untimed playback runs far
 * ahead of the reader. sub-seek steps skip cues as well (it jumps to the next start after the displayed state and returned a
 * merged state twice for overlapping cues). What is exact: a paused player, an exact seek (hr-seek) to every point of a fixed
 * grid, and a read of the properties after PLAYBACK_RESTART. That is what the viewer sees at that time, so the timeline is the
 * list of changes of (sub-start, sub-end, sub-text) over the grid. A cue shorter than the grid step that falls between two grid
 * points is not seen; the step is --grid-ms (default 20 ms) and is enlarged, with a note, when the file is so long that the
 * walk would exceed 20000 seeks.
 */
static void walk_subtitle(const Cfg *c, const SubTrack *st)
{
    char sidbuf[16];
    const char *extra[4][2];
    int n = 0;
    extra[n][0] = "pause", extra[n++][1] = "yes";
    if (st->external < 0) {
        snprintf(sidbuf, sizeof sidbuf, "%d", st->id);
        extra[n][0] = "sid", extra[n++][1] = sidbuf;
    } else {
        extra[n][0] = "sid", extra[n++][1] = "no";
    }
    extra[n][0] = NULL, extra[n][1] = NULL;

    Session *s = open_session("subtitles", (const char *const(*)[2])extra);
    load(s, "subtitles", c->file);
    if (wait_for(s, "subtitles", MPV_EVENT_FILE_LOADED) != MPV_EVENT_FILE_LOADED)
        die("subtitles", "file ended before it was loaded %s", s->log);
    if (st->external >= 0) {
        const char *cmd[] = {"sub-add", c->subs[st->external], "select", NULL};
        int e = mpv_command(s->h, cmd);
        if (e < 0)
            die("subtitles", "sub-add failed: %s", mpv_error_string(e));
    }
    if (wait_for(s, "subtitles", MPV_EVENT_PLAYBACK_RESTART) != MPV_EVENT_PLAYBACK_RESTART)
        die("subtitles", "playback ended before the first frame %s", s->log);

    int grid = c->grid_ms > 0 ? c->grid_ms : 20;
    long long total_ms = (long long)floor(g_duration * 1000.0);
    if (total_ms / grid > 20000) {
        long long g2 = total_ms / 20000 + 1;
        note("subtitle track %s: grid enlarged from %d ms to %lld ms (file is long)", st->key, grid, g2);
        grid = (int)g2;
    }

    Cue *cues = NULL;
    size_t ncues = 0, capcues = 0;
    char *prev_text = strdup("");
    long long prev_s = -1, prev_e = -1;
    for (long long t = 0; t < total_ms; t += grid) {
        char ts[32];
        snprintf(ts, sizeof ts, "%.3f", (double)t / 1000.0);
        const char *cmd[] = {"seek", ts, "absolute+exact", NULL};
        int e = mpv_command(s->h, cmd);
        if (e < 0)
            die("subtitles", "seek to %s failed: %s", ts, mpv_error_string(e));
        if (wait_for(s, "subtitles", MPV_EVENT_PLAYBACK_RESTART) != MPV_EVENT_PLAYBACK_RESTART)
            break;
        char *text = mpv_get_property_string(s->h, "sub-text");
        double ds = 0, de = 0;
        int hs = mpv_get_property(s->h, "sub-start", MPV_FORMAT_DOUBLE, &ds);
        int he = mpv_get_property(s->h, "sub-end", MPV_FORMAT_DOUBLE, &de);
        long long ms = hs >= 0 ? llround(ds * 1000.0) : -1, me = he >= 0 ? llround(de * 1000.0) : -1;
        if (text && text[0] && (strcmp(text, prev_text) || ms != prev_s || me != prev_e)) {
            if (ncues == capcues) {
                capcues = capcues ? capcues * 2 : 16;
                cues = realloc(cues, capcues * sizeof *cues);
                if (!cues)
                    die("subtitles", "out of memory");
            }
            char *ass = mpv_get_property_string(s->h, "sub-text-ass");
            cues[ncues].start_ms = ms;
            cues[ncues].end_ms = me;
            cues[ncues].text = strdup(text);
            cues[ncues].ass = ass ? strdup(ass) : NULL;
            ncues++;
            mpv_free(ass);
        }
        free(prev_text);
        prev_text = strdup(text ? text : "");
        prev_s = ms;
        prev_e = me;
        mpv_free(text);
    }
    free(prev_text);

    Buf b = {0};
    b_str(&b, "{\"type\":\"subtitles\",\"key\":");
    b_json(&b, st->key);
    b_str(&b, ",\"codec\":");
    b_json(&b, st->codec);
    b_str(&b, ",\"cues\":[");
    for (size_t i = 0; i < ncues; i++) {
        if (i)
            b_str(&b, ",");
        b_fmt(&b, "[%lld,%lld,", cues[i].start_ms, cues[i].end_ms);
        b_json(&b, cues[i].text);
        b_str(&b, "]");
    }
    b_str(&b, "],\"ass\":[");
    for (size_t i = 0; i < ncues; i++) {
        if (i)
            b_str(&b, ",");
        if (cues[i].ass)
            b_json(&b, cues[i].ass);
        else
            b_str(&b, "null");
        free(cues[i].text);
        free(cues[i].ass);
    }
    b_str(&b, "]}");
    emit(&b);
    b_free(&b);
    free(cues);
    close_session(s);
}

static void phase_subtitles(const Cfg *c)
{
    if (g_duration <= 0) {
        if (g_nsubtracks)
            note("subtitle tracks not walked: duration unknown");
        return;
    }
    for (int i = 0; i < g_nsubtracks; i++) {
        if (is_bitmap_codec(g_subtracks[i].codec)) {
            note("subtitle track %s (%s) is a bitmap format and is not walked", g_subtracks[i].key, g_subtracks[i].codec);
            continue;
        }
        walk_subtitle(c, &g_subtracks[i]);
    }
}

/* ------------------------------------------------------------------------------------------------------------------------- */

static void usage(void)
{
    die("arguments",
        "usage: mpv-probe --file FILE [--sub FILE]... [--af NAME=GRAPH]... [--start SECONDS|auto] --work DIR [--limit SECONDS] "
        "[--grid-ms N] [--phases identity,tracks,frames,subtitles] [--raw-dir DIR] --audio-format s32le|f32le");
}

int main(int argc, char **argv)
{
    Cfg c;
    memset(&c, 0, sizeof c);
    c.limit = 120;
    c.grid_ms = 20;
    c.do_identity = c.do_tracks = c.do_frames = c.do_subtitles = 1;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (i + 1 >= argc)
            usage();
        const char *v = argv[++i];
        if (!strcmp(a, "--file")) {
            c.file = v;
        } else if (!strcmp(a, "--sub")) {
            if (c.nsubs >= MAX_LIST)
                usage();
            c.subs[c.nsubs++] = v;
        } else if (!strcmp(a, "--af")) {
            const char *eq = strchr(v, '=');
            if (!eq || eq == v || c.nfilters >= MAX_LIST)
                usage();
            char *name = strndup(v, (size_t)(eq - v));
            c.filters[c.nfilters].name = name;
            c.filters[c.nfilters++].graph = eq + 1;
        } else if (!strcmp(a, "--start")) {
            c.start = v;
        } else if (!strcmp(a, "--work")) {
            c.work = v;
        } else if (!strcmp(a, "--limit")) {
            c.limit = atoi(v);
        } else if (!strcmp(a, "--raw-dir")) {
            c.raw_dir = v;
        } else if (!strcmp(a, "--audio-format")) {
            if (strcmp(v, "s32le") && strcmp(v, "f32le"))
                usage();
            c.audio_format = v;
        } else if (!strcmp(a, "--grid-ms")) {
            c.grid_ms = atoi(v);
        } else if (!strcmp(a, "--phases")) {
            c.do_identity = c.do_tracks = c.do_frames = c.do_subtitles = 0;
            char *copy = strdup(v);
            for (char *tok = strtok(copy, ","); tok; tok = strtok(NULL, ",")) {
                if (!strcmp(tok, "identity"))
                    c.do_identity = 1;
                else if (!strcmp(tok, "tracks"))
                    c.do_tracks = 1;
                else if (!strcmp(tok, "frames"))
                    c.do_frames = 1;
                else if (!strcmp(tok, "subtitles"))
                    c.do_subtitles = 1;
                else
                    usage();
            }
            free(copy);
        } else {
            usage();
        }
    }
    if (!c.file || !c.work || c.limit < 1 || (c.do_frames && !c.audio_format))
        usage();
    if ((c.do_subtitles || (c.do_frames && c.start && !strcmp(c.start, "auto"))) && !c.do_tracks)
        c.do_tracks = 1; /* the duration and the track list come from the tracks phase */

    signal(SIGALRM, on_alarm);
    alarm((unsigned)c.limit);

    if (c.do_identity)
        phase_identity();
    if (c.do_tracks)
        phase_tracks(&c);
    if (c.do_frames)
        phase_frames(&c);
    if (c.do_subtitles)
        phase_subtitles(&c);

    Buf b = {0};
    b_str(&b, "{\"type\":\"done\"}");
    emit(&b);
    b_free(&b);
    return 0;
}
