#ifndef GL_SILENCE_DEPRECATION
#define GL_SILENCE_DEPRECATION
#endif
#include "CFlayerMPV.h"
#include "mpv/client.h"
#include "mpv/render.h"
#include "mpv/render_gl.h"
#include <OpenGL/OpenGL.h>
#include <OpenGL/gl3.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>

struct flayer_mpv {
    atomic_uint refs;
    void *library, *gl_library;
    mpv_handle *handle;
    mpv_render_context *render;
    CGLContextObj gl_context;
    CGLPixelFormatObj gl_format;
    unsigned long (*client_api_version)(void);
    mpv_handle *(*create)(void);
    int (*initialize)(mpv_handle *);
    void (*terminate_destroy)(mpv_handle *);
    int (*set_option_string)(mpv_handle *, const char *, const char *);
    int (*command_async)(mpv_handle *, uint64_t, const char **);
    int (*command_sync)(mpv_handle *, const char **);
    int (*hook_add)(mpv_handle *, uint64_t, const char *, int);
    int (*hook_continue)(mpv_handle *, uint64_t);
    void (*abort_command)(mpv_handle *, uint64_t);
    int (*set_property)(mpv_handle *, const char *, mpv_format, void *);
    int (*get_property)(mpv_handle *, const char *, mpv_format, void *);
    mpv_event *(*wait_event)(mpv_handle *, double);
    void (*set_wakeup)(mpv_handle *, void (*)(void *), void *);
    int (*observe_property)(mpv_handle *, uint64_t, const char *, mpv_format);
    int (*request_log_messages)(mpv_handle *, const char *);
    const char *(*error_string)(int);
    void (*free)(void *);
    void (*free_node)(mpv_node *);
    int (*render_create)(mpv_render_context **, mpv_handle *, mpv_render_param *);
    void (*render_set_update)(mpv_render_context *, mpv_render_update_fn, void *);
    uint64_t (*render_update)(mpv_render_context *);
    int (*render_info)(mpv_render_context *, mpv_render_param);
    int64_t (*time_ns)(mpv_handle *), (*time_us)(mpv_handle *);
    int (*render_frame)(mpv_render_context *, mpv_render_param *);
    void (*render_swap)(mpv_render_context *);
    void (*render_free)(mpv_render_context *);
    pthread_t render_thread;
    pthread_mutex_t mutex;
    pthread_cond_t condition;
    int thread_started, ready, stopping, wake, render_error, shutdown;
    int callback_active;
    flayer_mpv_callback event_callback, render_callback;
    void *event_context, *render_context;
    int width, height;
    size_t bytes;
    uint8_t *front, *back;
    int64_t frame_generation, skipped_frames;
    int pending_frame, pending_display;
    /* Protected by CGL: first observation of a queued target and the deadline of
     * a frame already consumed by PiP/readback but not submitted by the layer. */
    int64_t queued_target_raw, queued_deadline_ns, readback_deadline_ns;
    /* GL_RGBA8, or GL_RGBA16F when a float pixel format was granted (EDR output). */
    int fbo_format, float_fb;
    /* Persistent offscreen target of the headless shader harness only (not used by the player path). */
    unsigned int shade_texture, shade_fbo; int shade_width, shade_height;
    char diagnostic_pass[160];
    _Atomic int64_t diagnostic_passes, diagnostic_errors;
};
#define LOAD(field, name) do { *(void **)(&p->field) = dlsym(p->library, name); \
    if (!p->field) { snprintf(error, error_size, "Missing libmpv symbol: %s", name); goto failed; } } while(0)

static void notify(flayer_mpv *p, int render) {
    pthread_mutex_lock(&p->mutex);
    flayer_mpv_callback cb = render ? p->render_callback : p->event_callback;
    void *ctx = render ? p->render_context : p->event_context;
    if (p->stopping || !cb) { pthread_mutex_unlock(&p->mutex); return; }
    p->callback_active++;
    pthread_mutex_unlock(&p->mutex);
    cb(ctx); /* Callback only schedules work; it must never call libmpv inline. */
    pthread_mutex_lock(&p->mutex); p->callback_active--;
    pthread_cond_broadcast(&p->condition); pthread_mutex_unlock(&p->mutex);
}
static void wake_event(void *ctx) { notify(ctx, 0); }
static void wake_render(void *ctx) {
    flayer_mpv *p = ctx;
    pthread_mutex_lock(&p->mutex); p->wake = 1;
    pthread_cond_signal(&p->condition); pthread_mutex_unlock(&p->mutex);
    notify(p, 1);
}
flayer_mpv *flayer_mpv_open(const char *path, char *error, size_t error_size) {
    flayer_mpv *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    atomic_init(&p->refs, 1);
    atomic_init(&p->diagnostic_passes, 0); atomic_init(&p->diagnostic_errors, 0);
    pthread_mutex_init(&p->mutex, NULL);
    pthread_cond_init(&p->condition, NULL);
    p->library = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!p->library) { snprintf(error, error_size, "%s", dlerror()); goto failed; }
    LOAD(client_api_version, "mpv_client_api_version");
    if ((p->client_api_version() >> 16) != 2) { snprintf(error, error_size, "Unsupported libmpv API major"); goto failed; }
    LOAD(create, "mpv_create"); LOAD(initialize, "mpv_initialize"); LOAD(terminate_destroy, "mpv_terminate_destroy");
    LOAD(set_option_string, "mpv_set_option_string"); LOAD(command_async, "mpv_command_async");
    LOAD(command_sync, "mpv_command"); LOAD(hook_add, "mpv_hook_add"); LOAD(hook_continue, "mpv_hook_continue");
    LOAD(abort_command, "mpv_abort_async_command"); LOAD(set_property, "mpv_set_property");
    LOAD(get_property, "mpv_get_property"); LOAD(wait_event, "mpv_wait_event");
    LOAD(set_wakeup, "mpv_set_wakeup_callback"); LOAD(observe_property, "mpv_observe_property");
    LOAD(request_log_messages, "mpv_request_log_messages");
    LOAD(error_string, "mpv_error_string"); LOAD(free, "mpv_free"); LOAD(free_node, "mpv_free_node_contents");
    LOAD(render_create, "mpv_render_context_create"); LOAD(render_set_update, "mpv_render_context_set_update_callback");
    LOAD(render_update, "mpv_render_context_update"); LOAD(render_frame, "mpv_render_context_render");
    LOAD(render_info, "mpv_render_context_get_info");
    *(void **)(&p->time_ns) = dlsym(p->library, "mpv_get_time_ns");
    if (!p->time_ns) LOAD(time_us, "mpv_get_time_us");
    LOAD(render_swap, "mpv_render_context_report_swap"); LOAD(render_free, "mpv_render_context_free");
    p->handle = p->create();
    if (!p->handle) { snprintf(error, error_size, "mpv_create failed"); goto failed; }
    return p;
failed: flayer_mpv_close(p); return NULL;
}
void flayer_mpv_retain(flayer_mpv *p) { atomic_fetch_add(&p->refs, 1); }
void flayer_mpv_release(flayer_mpv *p) {
    if (!p || atomic_fetch_sub(&p->refs, 1) != 1) return;
    if (p->gl_context) CGLReleaseContext(p->gl_context);
    if (p->gl_format) CGLReleasePixelFormat(p->gl_format);
    if (p->gl_library) dlclose(p->gl_library);
    if (p->library) dlclose(p->library);
    free(p->front); free(p->back);
    pthread_cond_destroy(&p->condition); pthread_mutex_destroy(&p->mutex); free(p);
}
int flayer_mpv_option(flayer_mpv *p, const char *k, const char *v) { return p->set_option_string(p->handle, k, v); }
static void *render_loop(void *ctx) {
    flayer_mpv *p = ctx;
    char api[] = MPV_RENDER_API_TYPE_SW;
    mpv_render_param setup[] = {{MPV_RENDER_PARAM_API_TYPE, api}, {0, NULL}};
    int result = p->render_create(&p->render, p->handle, setup);
    pthread_mutex_lock(&p->mutex); p->render_error = result; p->ready = 1;
    pthread_cond_broadcast(&p->condition); pthread_mutex_unlock(&p->mutex);
    if (result < 0) return NULL;
    p->render_set_update(p->render, wake_render, p);
    int dimensions[] = {p->width, p->height}; size_t stride = (size_t)p->width * 4;
    char format[] = "rgb0"; int block = 0;
    for (;;) {
        pthread_mutex_lock(&p->mutex);
        while (!p->stopping && !p->wake) pthread_cond_wait(&p->condition, &p->mutex);
        int stop = p->stopping; p->wake = 0; pthread_mutex_unlock(&p->mutex);
        if (stop) break;
        if (!(p->render_update(p->render) & MPV_RENDER_UPDATE_FRAME)) continue;
        mpv_render_param params[] = {{MPV_RENDER_PARAM_SW_SIZE, dimensions}, {MPV_RENDER_PARAM_SW_FORMAT, format},
            {MPV_RENDER_PARAM_SW_STRIDE, &stride}, {MPV_RENDER_PARAM_SW_POINTER, p->back},
            {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block}, {0, NULL}};
        int status = p->render_frame(p->render, params);
        if (status >= 0) for (size_t i = 3; i < p->bytes; i += 4) p->back[i] = 255;
        pthread_mutex_lock(&p->mutex); p->render_error = status;
        if (status >= 0) { uint8_t *tmp = p->front; p->front = p->back; p->back = tmp; p->frame_generation++; }
        pthread_mutex_unlock(&p->mutex);
    }
    p->render_set_update(p->render, NULL, NULL); p->render_free(p->render); p->render = NULL;
    return NULL;
}
int flayer_mpv_initialize(flayer_mpv *p, int width, int height) {
    if (width < 16 || height < 16 || width > 4096 || height > 4096) return MPV_ERROR_INVALID_PARAMETER;
    int result = p->initialize(p->handle); if (result < 0) return result;
    p->width = width; p->height = height; p->bytes = (size_t)width * height * 4;
    if (posix_memalign((void **)&p->front, 64, p->bytes) || posix_memalign((void **)&p->back, 64, p->bytes)) return MPV_ERROR_NOMEM;
    memset(p->front, 0, p->bytes); memset(p->back, 0, p->bytes);
    if (pthread_create(&p->render_thread, NULL, render_loop, p)) return MPV_ERROR_GENERIC;
    p->thread_started = 1;
    pthread_mutex_lock(&p->mutex); while (!p->ready) pthread_cond_wait(&p->condition, &p->mutex);
    result = p->render_error; pthread_mutex_unlock(&p->mutex); return result;
}
static _Thread_local flayer_mpv *active_gl_owner;
static void diagnostic_compile_shader(GLuint shader) {
    glCompileShader(shader);
    if (active_gl_owner && active_gl_owner->diagnostic_pass[0]) {
        GLint success = 0; glGetShaderiv(shader, GL_COMPILE_STATUS, &success);
        active_gl_owner->diagnostic_passes++;
        if (!success) active_gl_owner->diagnostic_errors++;
    }
}
static void *get_gl_proc(void *ctx, const char *name) {
    flayer_mpv *p = ctx;
    if (!strcmp(name, "glCompileShader")) return diagnostic_compile_shader;
    return dlsym(p->gl_library, name);
}
int flayer_mpv_initialize_gl(flayer_mpv *p) { return flayer_mpv_initialize_gl_ex(p, 0); }
/* Chooses a pixel format and creates its context; after any refusal neither is kept. */
static int create_gl_context(flayer_mpv *p, const CGLPixelFormatAttribute *attributes, int refuse_context) {
    GLint count = 0;
    p->gl_format = NULL; p->gl_context = NULL;
    if (CGLChoosePixelFormat(attributes, &p->gl_format, &count) != kCGLNoError || !p->gl_format) { p->gl_format = NULL; return 0; }
    if (!refuse_context && CGLCreateContext(p->gl_format, NULL, &p->gl_context) == kCGLNoError && p->gl_context) return 1;
    CGLReleasePixelFormat(p->gl_format); p->gl_format = NULL; p->gl_context = NULL;
    return 0;
}
int flayer_mpv_initialize_gl_ex(flayer_mpv *p, int flags) {
    int result = p->initialize(p->handle); if (result < 0) return result;
    CGLPixelFormatAttribute attributes[] = {kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated, kCGLPFADoubleBuffer, kCGLPFAAllowOfflineRenderers, (CGLPixelFormatAttribute)0};
    /* Half-float colour, as mpv's cocoa-cb uses for EDR; a refused format or context keeps the 8-bit one. */
    CGLPixelFormatAttribute float_attributes[] = {kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_3_2_Core,
        kCGLPFAAccelerated, kCGLPFADoubleBuffer, kCGLPFAAllowOfflineRenderers,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)64, kCGLPFAColorFloat, (CGLPixelFormatAttribute)0};
    p->fbo_format = GL_RGBA8; p->float_fb = 0;
    if ((flags & FLAYER_MPV_GL_FLOAT) && create_gl_context(p, float_attributes, flags & FLAYER_MPV_GL_REFUSE_FLOAT_CONTEXT)) {
        p->fbo_format = GL_RGBA16F; p->float_fb = 1;
    } else if (!create_gl_context(p, attributes, 0)) return MPV_ERROR_UNSUPPORTED;
    p->gl_library = dlopen("/System/Library/Frameworks/OpenGL.framework/OpenGL", RTLD_NOW | RTLD_LOCAL);
    if (!p->gl_library) return MPV_ERROR_UNSUPPORTED;
    CGLContextObj prev_ctx = CGLGetCurrentContext();
    if (CGLLockContext(p->gl_context) != kCGLNoError) return MPV_ERROR_UNSUPPORTED;
    if (CGLSetCurrentContext(p->gl_context) != kCGLNoError) {
        CGLSetCurrentContext(prev_ctx); CGLUnlockContext(p->gl_context); return MPV_ERROR_UNSUPPORTED;
    }
    active_gl_owner = p;
    char api[] = MPV_RENDER_API_TYPE_OPENGL;
    mpv_opengl_init_params gl = {.get_proc_address = get_gl_proc, .get_proc_address_ctx = p};
    /* The layer performs all rendering independent of client calls. Advanced
     * control remains disabled so an offscreen/non-presented layer can be skipped. */
    int advanced = 0;
    mpv_render_param setup[] = {{MPV_RENDER_PARAM_API_TYPE, api}, {MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, &gl},
        {MPV_RENDER_PARAM_ADVANCED_CONTROL, &advanced}, {0, NULL}};
    result = p->render_create(&p->render, p->handle, setup);
    if (result >= 0) p->render_set_update(p->render, wake_render, p);
    active_gl_owner = NULL;
    // The newly created context remains live. Restore the caller, including NULL.
    CGLSetCurrentContext(prev_ctx);
    CGLUnlockContext(p->gl_context);
    pthread_mutex_lock(&p->mutex); p->render_error = result; pthread_mutex_unlock(&p->mutex);
    return result;
}
void *flayer_mpv_gl_context(flayer_mpv *p) { return p->gl_context; }
void *flayer_mpv_gl_pixel_format(flayer_mpv *p) { return p->gl_format; }
static int gl_begin(flayer_mpv *p, CGLContextObj *prev_out) {
    if (!p->gl_context) return 0;
    CGLLockContext(p->gl_context);
    if (!p->render || p->shutdown) { CGLUnlockContext(p->gl_context); return 0; }
    *prev_out = CGLGetCurrentContext();
    if (*prev_out != p->gl_context && CGLSetCurrentContext(p->gl_context) != kCGLNoError) {
        CGLUnlockContext(p->gl_context); return 0;
    }
    active_gl_owner = p; return 1;
}
static void gl_end(flayer_mpv *p, CGLContextObj prev) {
    active_gl_owner = NULL;
    // Core Animation already owns this context across canDraw, draw and flush.
    if (prev != p->gl_context) CGLSetCurrentContext(prev);
    CGLUnlockContext(p->gl_context);
}
int flayer_mpv_gl_is_float(flayer_mpv *p) { return p->float_fb; }
/* A readback or a hidden layer can consume libmpv's general update without
 * putting the picture on screen. Both flags belong to the same CGL lock. */
static void update_pending_locked(flayer_mpv *p) {
    if (p->render_update(p->render) & MPV_RENDER_UPDATE_FRAME)
        p->pending_frame = p->pending_display = 1;
}
static int gl_pending(flayer_mpv *p, int display) {
    CGLContextObj prev = NULL;
    if (!gl_begin(p, &prev)) return 0;
    update_pending_locked(p);
    int pending = display ? p->pending_display : p->pending_frame;
    gl_end(p, prev); return pending;
}
int flayer_mpv_gl_needs_frame(flayer_mpv *p) { return gl_pending(p, 0); }
int flayer_mpv_gl_needs_display(flayer_mpv *p) { return gl_pending(p, 1); }

/* Both candidates and now are nonnegative, so their absolute difference fits
 * in int64_t. Ignore an unrepresentable microsecond candidate. */
int64_t flayer_mpv_target_delay_ns(int64_t raw_target, int64_t now_ns) {
    if (raw_target <= 0 || now_ns < 0) return 0;
    int64_t target = raw_target;
    if (raw_target <= INT64_MAX / 1000) {
        int64_t from_us = raw_target * 1000;
        if (llabs(from_us - now_ns) < llabs(raw_target - now_ns)) target = from_us;
    }
    if (target <= now_ns) return 0;
    int64_t delay = target - now_ns;
    return delay > 150000000 ? 150000000 : delay;
}

static int64_t render_now_ns(flayer_mpv *p) {
    if (p->time_ns) return p->time_ns(p->handle);
    int64_t us = p->time_us(p->handle);
    return us <= 0 ? 0 : (us > INT64_MAX / 1000 ? INT64_MAX : us * 1000);
}

int64_t flayer_mpv_time_ns(flayer_mpv *p) {
    return p && p->handle ? render_now_ns(p) : -1;
}

/* get_info is a read, including when a general update was already consumed.
 * libmpv 0.41 returns ns, despite the header specifying us. Use mpv's own
 * clock for both. A clamp belongs to a frame, not to each query of that frame. */
static int64_t display_wait_locked(flayer_mpv *p, int capture_for_readback) {
    mpv_render_frame_info next = {0};
    mpv_render_param query = {MPV_RENDER_PARAM_NEXT_FRAME_INFO, &next};
    int status = p->render_info(p->render, query);
    int64_t now = render_now_ns(p);
    int64_t deadline = p->readback_deadline_ns;
    if (status >= 0 && (next.flags & MPV_RENDER_FRAME_INFO_PRESENT)) {
        p->pending_display = p->pending_frame = 1;
        int same_image = (next.flags & (MPV_RENDER_FRAME_INFO_REDRAW | MPV_RENDER_FRAME_INFO_REPEAT)) != 0;
        if (!same_image && !(next.flags & MPV_RENDER_FRAME_INFO_BLOCK_VSYNC) && next.target_time > 0) {
            if (p->queued_target_raw != next.target_time) {
                p->queued_target_raw = next.target_time;
                p->queued_deadline_ns = now + flayer_mpv_target_delay_ns(next.target_time, now);
            }
            deadline = p->queued_deadline_ns;
        } else {
            p->queued_target_raw = p->queued_deadline_ns = 0;
            /* A redraw of a frame captured early must still respect that frame's
             * deadline. Ordinary paused redraws/repeats have no wait. */
            if (!same_image) deadline = 0;
        }
        if (capture_for_readback) p->readback_deadline_ns = deadline;
    } else {
        p->queued_target_raw = p->queued_deadline_ns = 0;
    }
    return now >= 0 && deadline > now ? deadline - now : 0;
}

int flayer_mpv_gl_peek_display(flayer_mpv *p, flayer_mpv_display_timing *out) {
    if (!out) return MPV_ERROR_INVALID_PARAMETER;
    *out = (flayer_mpv_display_timing){0};
    CGLContextObj prev = NULL;
    if (!p || !gl_begin(p, &prev)) return MPV_ERROR_UNINITIALIZED;
    update_pending_locked(p);
    out->wait_ns = display_wait_locked(p, 0);
    out->needs_display = p->pending_display;
    gl_end(p, prev);
    return 0;
}

static int gl_draw_locked(flayer_mpv *p, int fbo, int format, int width, int height, int flip, int force,
                          int display, int *submitted, int64_t lead_ns, int64_t *retry_ns) {
    update_pending_locked(p);
    if (!display) {
        /* render pops the next frame even for readback; remember its deadline
         * before the pop so that a forced layer redraw cannot show it early. */
        display_wait_locked(p, 1);
    } else if (retry_ns) {
        int64_t wait_ns = display_wait_locked(p, 0);
        int64_t lead = lead_ns < 0 ? 0 : (lead_ns > 25000000 ? 25000000 : lead_ns);
        if (wait_ns > lead) {
            *retry_ns = wait_ns - lead;
            return 0; /* Leave the frame, GL state and swap obligation untouched. */
        }
    }
    int had_frame = p->pending_frame;
    int block = 0;
    int pending = display ? p->pending_display : had_frame;
    int skip = (!pending && !force) || width <= 0 || height <= 0;
    // FBO 0 is valid only with a drawable. Consume an otherwise stranded frame
    // as a skip; the layer's normal nonzero FBO needs no drawable query.
    if (!skip && fbo == 0) {
        GLint drawable = 0;
        if (CGLGetParameter(p->gl_context, kCGLCPHasDrawable, &drawable) == kCGLNoError && !drawable) {
            skip = 1;
        }
    }
    mpv_opengl_fbo framebuffer = {.fbo = fbo, .w = width, .h = height, .internal_format = format};
    mpv_render_param params[] = {{MPV_RENDER_PARAM_OPENGL_FBO, &framebuffer}, {MPV_RENDER_PARAM_FLIP_Y, &flip},
        {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block}, {MPV_RENDER_PARAM_SKIP_RENDERING, &skip}, {0, NULL}};
    // libmpv may consume a GL error and still return success. Submit even if
    // one is pending, but don't attribute this draw or poison the next one.
    int check_draw = display && !skip;
    int gl_error = check_draw && glGetError() != GL_NO_ERROR;
    int result = p->render_frame(p->render, params);
    if (check_draw && glGetError() != GL_NO_ERROR) gl_error = 1;
    p->pending_frame = 0;
    p->queued_target_raw = p->queued_deadline_ns = 0;
    if (result >= 0 && skip && had_frame) p->readback_deadline_ns = 0;
    if (result >= 0 && check_draw) {
        p->pending_display = 0;
        p->readback_deadline_ns = 0;
        if (submitted) *submitted = 1;
    }
    pthread_mutex_lock(&p->mutex);
    p->render_error = result;
    if (result >= 0 && skip && had_frame) { p->skipped_frames++; }
    if (result >= 0 && !skip && !gl_error) { p->frame_generation++; p->width = width; p->height = height; }
    pthread_mutex_unlock(&p->mutex);
    return result;
}
static int gl_submit(flayer_mpv *p, int fbo, int w, int h, int flip, int force, int64_t lead_ns,
                     int *submitted, int64_t *retry_ns) {
    if (submitted) *submitted = 0;
    CGLContextObj prev = NULL;
    if (!p || !gl_begin(p, &prev)) return MPV_ERROR_UNINITIALIZED;
    int result = gl_draw_locked(p, fbo, p->fbo_format, w, h, flip, force, 1, submitted, lead_ns, retry_ns);
    gl_end(p, prev); return result;
}
int flayer_mpv_gl_submit_due(flayer_mpv *p, int fbo, int w, int h, int flip, int force,
                             int64_t lead_ns, int *submitted, int64_t *retry_ns) {
    if (!retry_ns) {
        if (submitted) *submitted = 0;
        return MPV_ERROR_INVALID_PARAMETER;
    }
    *retry_ns = 0;
    return gl_submit(p, fbo, w, h, flip, force, lead_ns, submitted, retry_ns);
}
int flayer_mpv_gl_submit(flayer_mpv *p, int fbo, int w, int h, int flip, int force, int *submitted) {
    return gl_submit(p, fbo, w, h, flip, force, 0, submitted, NULL);
}
int flayer_mpv_gl_render(flayer_mpv *p, int fbo, int w, int h, int flip, int force) {
    /* A forced turn with no target applies libmpv's deferred VO teardown.
     * Do not enter gl_draw_locked: this is neither a display nor a readback. */
    if (force && !fbo && !w && !h && !flip) {
        CGLContextObj prev = NULL;
        if (!p || !gl_begin(p, &prev)) return MPV_ERROR_UNINITIALIZED;
        int block = 0, skip = 1;
        mpv_render_param params[] = {{MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &block},
            {MPV_RENDER_PARAM_SKIP_RENDERING, &skip}, {0, NULL}};
        int result = p->render_frame(p->render, params);
        glFlush();
        gl_end(p, prev);
        return result;
    }
    return flayer_mpv_gl_submit(p, fbo, w, h, flip, force, NULL);
}
int flayer_mpv_gl_skip(flayer_mpv *p) { return flayer_mpv_gl_render(p, 0, 0, 0, 0, 0); }
void flayer_mpv_gl_report_swap(flayer_mpv *p) {
    CGLContextObj prev = NULL;
    if (!gl_begin(p, &prev)) return;
    p->render_swap(p->render); gl_end(p, prev);
}
int flayer_mpv_gl_read_frame(flayer_mpv *p, int w, int h, uint8_t *pixels, size_t bytes) {
    CGLContextObj prev = NULL;
    if (w < 1 || h < 1 || w > 8192 || h > 8192 || (pixels && bytes < (size_t)w * h * 4) || !gl_begin(p, &prev)) return MPV_ERROR_INVALID_PARAMETER;
    GLint previous = 0; glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
    GLuint texture = 0, fbo = 0; glGenTextures(1, &texture); glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glGenFramebuffers(1, &fbo); glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    int result = MPV_ERROR_GENERIC;
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE) {
        glViewport(0, 0, w, h); result = gl_draw_locked(p, (int)fbo, GL_RGBA8, w, h, 0, 1, 0, NULL, 0, NULL);
        if (result >= 0 && !pixels) glFinish();
        else if (result >= 0) {
            // libmpv is permitted to change framebuffer bindings. Read from our
            // texture FBO explicitly, never the unattached default framebuffer.
            glBindFramebuffer(GL_READ_FRAMEBUFFER, fbo); glReadBuffer(GL_COLOR_ATTACHMENT0);
            glPixelStorei(GL_PACK_ALIGNMENT, 1);
            while (glGetError() != GL_NO_ERROR) { }
            glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, pixels); glFinish();
            if (glGetError() != GL_NO_ERROR) result = MPV_ERROR_GENERIC;
        }
    }
    glBindFramebuffer(GL_FRAMEBUFFER, previous); glDeleteFramebuffers(1, &fbo); glDeleteTextures(1, &texture);
    gl_end(p, prev); return result;
}
/* Persistent offscreen target for the headless shader harness: created once, reused by every render. */
void flayer_mpv_gl_shade_free(flayer_mpv *p) {
    CGLContextObj prev = NULL;
    if (!gl_begin(p, &prev)) return;
    if (p->shade_fbo) { glDeleteFramebuffers(1, &p->shade_fbo); p->shade_fbo = 0; }
    if (p->shade_texture) { glDeleteTextures(1, &p->shade_texture); p->shade_texture = 0; }
    p->shade_width = p->shade_height = 0; gl_end(p, prev);
}
int flayer_mpv_gl_shade_target(flayer_mpv *p, int w, int h) {
    CGLContextObj prev = NULL;
    if (w < 1 || h < 1 || w > 8192 || h > 8192 || !gl_begin(p, &prev)) return MPV_ERROR_INVALID_PARAMETER;
    GLint previous = 0; glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
    GLuint old_fbo = p->shade_fbo, old_texture = p->shade_texture;
    GLuint texture = 0, fbo = 0; glGenTextures(1, &texture); glBindTexture(GL_TEXTURE_2D, texture);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glGenFramebuffers(1, &fbo); glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
    int ok = glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE;
    glBindFramebuffer(GL_FRAMEBUFFER, previous);
    if (ok) {
        if (old_fbo) glDeleteFramebuffers(1, &old_fbo);
        if (old_texture) glDeleteTextures(1, &old_texture);
        p->shade_texture = texture; p->shade_fbo = fbo; p->shade_width = w; p->shade_height = h;
    } else { glDeleteFramebuffers(1, &fbo); glDeleteTextures(1, &texture); }
    gl_end(p, prev); return ok ? 0 : MPV_ERROR_GENERIC;
}
/* Renders into the persistent target and waits for the GPU. NULL rgba: no readback (timing). */
int flayer_mpv_gl_shade_render(flayer_mpv *p, uint8_t *pixels, size_t bytes) {
    CGLContextObj prev = NULL;
    if (!gl_begin(p, &prev)) return MPV_ERROR_INVALID_PARAMETER;
    if (!p->shade_fbo || (pixels && bytes < (size_t)p->shade_width * p->shade_height * 4)) { gl_end(p, prev); return MPV_ERROR_INVALID_PARAMETER; }
    int w = p->shade_width, h = p->shade_height; GLint previous = 0; glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
    glBindFramebuffer(GL_FRAMEBUFFER, p->shade_fbo); glViewport(0, 0, w, h);
    int result = gl_draw_locked(p, (int)p->shade_fbo, GL_RGBA8, w, h, 0, 1, 0, NULL, 0, NULL);
    if (result >= 0 && !pixels) glFinish();
    else if (result >= 0) {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, p->shade_fbo); glReadBuffer(GL_COLOR_ATTACHMENT0);
        glPixelStorei(GL_PACK_ALIGNMENT, 1);
        while (glGetError() != GL_NO_ERROR) { }
        glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, pixels); glFinish();
        if (glGetError() != GL_NO_ERROR) result = MPV_ERROR_GENERIC;
    }
    glBindFramebuffer(GL_FRAMEBUFFER, previous); gl_end(p, prev); return result;
}
void flayer_mpv_set_render_callback(flayer_mpv *p, flayer_mpv_callback cb, void *ctx) {
    pthread_mutex_lock(&p->mutex); p->render_callback = cb; p->render_context = ctx;
    while (!cb && p->callback_active) pthread_cond_wait(&p->condition, &p->mutex);
    pthread_mutex_unlock(&p->mutex);
}
void flayer_mpv_set_event_callback(flayer_mpv *p, flayer_mpv_callback cb, void *ctx) {
    pthread_mutex_lock(&p->mutex); p->event_callback = cb; p->event_context = ctx;
    while (!cb && p->callback_active) pthread_cond_wait(&p->condition, &p->mutex);
    pthread_mutex_unlock(&p->mutex);
    if (p->handle) p->set_wakeup(p->handle, cb ? wake_event : NULL, cb ? p : NULL);
}
int flayer_mpv_observe(flayer_mpv *p, uint64_t id, const char *key) { return p->observe_property(p->handle, id, key, MPV_FORMAT_NONE); }
int flayer_mpv_command(flayer_mpv *p, uint64_t id, const char *const *args) { return p->command_async(p->handle, id, (const char **)args); }
int flayer_mpv_command_now(flayer_mpv *p, const char *const *args) { return p->command_sync(p->handle, (const char **)args); }
int flayer_mpv_hook_add(flayer_mpv *p, const char *name, int priority) { return p->hook_add(p->handle, 0, name, priority); }
int flayer_mpv_hook_continue(flayer_mpv *p, uint64_t id) { return p->hook_continue(p->handle, id); }
void flayer_mpv_abort_command(flayer_mpv *p, uint64_t id) { p->abort_command(p->handle, id); }
int flayer_mpv_set_string(flayer_mpv *p, const char *k, const char *v) { char *s = (char *)v; return p->set_property(p->handle, k, MPV_FORMAT_STRING, &s); }
int flayer_mpv_set_double(flayer_mpv *p, const char *k, double v) { return p->set_property(p->handle, k, MPV_FORMAT_DOUBLE, &v); }
int flayer_mpv_set_flag(flayer_mpv *p, const char *k, int v) { return p->set_property(p->handle, k, MPV_FORMAT_FLAG, &v); }
int flayer_mpv_set_string_list(flayer_mpv *p, const char *k, const char *const *v, int count) {
    if (count < 0 || count > 1024) return MPV_ERROR_INVALID_PARAMETER;
    mpv_node *items = calloc((size_t)(count ? count : 1), sizeof(mpv_node)); if (!items) return MPV_ERROR_NOMEM;
    for (int i = 0; i < count; i++) { items[i].format = MPV_FORMAT_STRING; items[i].u.string = (char *)v[i]; }
    mpv_node_list list = {.num = count, .values = items}; mpv_node node = {.format = MPV_FORMAT_NODE_ARRAY}; node.u.list = &list;
    int result = p->set_property(p->handle, k, MPV_FORMAT_NODE, &node); free(items); return result;
}
int flayer_mpv_get_double(flayer_mpv *p, const char *k, double *v) { return p->get_property(p->handle, k, MPV_FORMAT_DOUBLE, v); }
int flayer_mpv_get_flag(flayer_mpv *p, const char *k, int *v) { return p->get_property(p->handle, k, MPV_FORMAT_FLAG, v); }
char *flayer_mpv_get_string(flayer_mpv *p, const char *k) { char *v = NULL; p->get_property(p->handle, k, MPV_FORMAT_STRING, &v); return v; }
void flayer_mpv_free_string(flayer_mpv *p, char *v) { p->free(v); }
const char *flayer_mpv_error(flayer_mpv *p, int code) { return p->error_string(code); }
int flayer_mpv_shader_diagnostics(flayer_mpv *p, const char *expected) {
    if (expected && strlen(expected) >= sizeof(p->diagnostic_pass)) return MPV_ERROR_INVALID_PARAMETER;
    if (p->gl_context) CGLLockContext(p->gl_context);
    atomic_store(&p->diagnostic_passes, 0); atomic_store(&p->diagnostic_errors, 0); p->diagnostic_pass[0] = 0;
    if (expected) snprintf(p->diagnostic_pass, sizeof(p->diagnostic_pass), "%s", expected);
    if (p->gl_context) CGLUnlockContext(p->gl_context);
    return p->request_log_messages(p->handle, expected ? "error" : "no");
}
void flayer_mpv_shader_diagnostic_counts(flayer_mpv *p, int64_t *passes, int64_t *errors) {
    *passes = atomic_load(&p->diagnostic_passes); *errors = atomic_load(&p->diagnostic_errors);
}
flayer_mpv_event flayer_mpv_poll(flayer_mpv *p) {
    flayer_mpv_event out = {0}; mpv_event *e = p->wait_event(p->handle, 0); if (!e) return out;
    out.event_id = e->event_id; out.error = e->error; out.reply_id = e->reply_userdata;
    if (p->diagnostic_pass[0] && e->event_id == MPV_EVENT_LOG_MESSAGE && e->data) {
        mpv_event_log_message *log = e->data;
        /* Only aggregate GPU counters. Never copy, return, print or persist raw
         * log text: a native message can contain source URLs or credentials. */
        if (strstr(log->prefix, "libmpv")) {
            if (!strcmp(log->level, "error") || !strcmp(log->level, "fatal")) p->diagnostic_errors++;
        }
    }
    if (e->event_id == MPV_EVENT_HOOK && e->data) out.hook_id = ((mpv_event_hook *)e->data)->id;
    if (e->event_id == MPV_EVENT_START_FILE && e->data) out.playlist_entry_id = ((mpv_event_start_file *)e->data)->playlist_entry_id;
    if (e->event_id == MPV_EVENT_END_FILE && e->data) { mpv_event_end_file *end = e->data; out.end_reason = end->reason; out.error = end->error; out.playlist_entry_id = end->playlist_entry_id; }
    if (e->event_id == MPV_EVENT_PROPERTY_CHANGE && e->data) { const char *name = ((mpv_event_property *)e->data)->name; if (name) out.property_name = strdup(name); }
    if (e->event_id == MPV_EVENT_COMMAND_REPLY && e->data) out.command_result = &((mpv_event_command *)e->data)->result;
    return out;
}
void flayer_mpv_event_release(flayer_mpv_event *event) { free(event->property_name); event->property_name = NULL; }

static const mpv_node *node_field(const mpv_node *node, const char *key, mpv_format format) {
    if (!node || node->format != MPV_FORMAT_NODE_MAP || !node->u.list) return NULL;
    const mpv_node_list *list = node->u.list;
    for (int i = 0; i < list->num; i++) {
        if (list->values[i].format == format && !strcmp(list->keys[i], key)) return &list->values[i];
    }
    return NULL;
}

/* screenshot-raw returns a BGR0 frame. Sample it while the reply owns the
 * bytes, so no full-size copy escapes libmpv and no screenshot touches disk. */
int flayer_mpv_poster_frame(const flayer_mpv_event *event, int maximum_edge, uint8_t *rgb, size_t bytes, int *width, int *height) {
    const mpv_node *result = event->command_result;
    const mpv_node *w = node_field(result, "w", MPV_FORMAT_INT64);
    const mpv_node *h = node_field(result, "h", MPV_FORMAT_INT64);
    const mpv_node *stride = node_field(result, "stride", MPV_FORMAT_INT64);
    const mpv_node *format = node_field(result, "format", MPV_FORMAT_STRING);
    const mpv_node *data = node_field(result, "data", MPV_FORMAT_BYTE_ARRAY);
    if (event->error < 0 || !w || !h || !stride || !format || !data || strcmp(format->u.string, "bgr0") ||
        maximum_edge < 1 || !data->u.ba || !data->u.ba->data) return 0;
    int64_t sw = w->u.int64, sh = h->u.int64, pitch = stride->u.int64;
    if (sw < 1 || sh < 1 || sw > 16384 || sh > 16384 || pitch < sw * 4 || pitch > 1048576 ||
        (uint64_t)((sh - 1) * pitch + sw * 4) > data->u.ba->size) return 0;

    int64_t longest = sw > sh ? sw : sh;
    int64_t edge = longest < maximum_edge ? longest : maximum_edge;
    int dw = (int)(sw * edge / longest), dh = (int)(sh * edge / longest);
    if (dw < 1) dw = 1;
    if (dh < 1) dh = 1;
    if ((size_t)dw * dh * 3 > bytes) return 0;
    const uint8_t *source = data->u.ba->data;
    for (int y = 0; y < dh; y++) {
        const uint8_t *row = source + y * sh / dh * pitch;
        for (int x = 0; x < dw; x++) {
            const uint8_t *pixel = row + x * sw / dw * 4;
            *rgb++ = pixel[2];
            *rgb++ = pixel[1];
            *rgb++ = pixel[0];
        }
    }
    *width = dw;
    *height = dh;
    return 1;
}
/* Local JSON encoder for property nodes. Ownership is ordinary malloc, separate
 * from libmpv's allocator; no subtitle text or network headers are logged. */
typedef struct { char *data; size_t len, cap; int error; } json_buffer;
static void append(json_buffer *b, const char *s, size_t n) {
    if (b->error || n > 16 * 1024 * 1024 || b->len + n > 16 * 1024 * 1024) { b->error = 1; return; }
    if (b->len + n + 1 > b->cap) { size_t cap = (b->len + n + 1) * 2; char *p = realloc(b->data, cap); if (!p) { b->error = 1; return; } b->data = p; b->cap = cap; }
    memcpy(b->data + b->len, s, n); b->len += n; b->data[b->len] = 0;
}
static void json_string(json_buffer *b, const char *s) {
    append(b, "\"", 1); if (s) for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p == '"' || *p == '\\') { char c[] = {'\\', (char)*p}; append(b, c, 2); }
        else if (*p < 32) { char c[7]; snprintf(c, sizeof(c), "\\u%04x", *p); append(b, c, 6); }
        else append(b, (const char *)p, 1);
    } append(b, "\"", 1);
}
static void json_node(json_buffer *b, const mpv_node *node, int depth) {
    if (depth > 32) { b->error = 1; return; }
    char number[64];
    switch (node->format) {
    case MPV_FORMAT_STRING: json_string(b, node->u.string); break;
    case MPV_FORMAT_FLAG: append(b, node->u.flag ? "true" : "false", node->u.flag ? 4 : 5); break;
    case MPV_FORMAT_INT64: snprintf(number, sizeof(number), "%lld", (long long)node->u.int64); append(b, number, strlen(number)); break;
    case MPV_FORMAT_DOUBLE: if (isfinite(node->u.double_)) { snprintf(number, sizeof(number), "%.17g", node->u.double_); append(b, number, strlen(number)); } else append(b, "null", 4); break;
    case MPV_FORMAT_NODE_ARRAY: case MPV_FORMAT_NODE_MAP: {
        int map = node->format == MPV_FORMAT_NODE_MAP; append(b, map ? "{" : "[", 1);
        mpv_node_list *list = node->u.list;
        if (list && list->num <= 100000) for (int i = 0; i < list->num; i++) {
            if (i) append(b, ",", 1); if (map) { json_string(b, list->keys[i]); append(b, ":", 1); }
            json_node(b, &list->values[i], depth + 1);
        } append(b, map ? "}" : "]", 1); break;
    }
    default: append(b, "null", 4); break;
    }
}
char *flayer_mpv_get_json(flayer_mpv *p, const char *key) {
    mpv_node node = {0}; if (p->get_property(p->handle, key, MPV_FORMAT_NODE, &node) < 0) return NULL;
    json_buffer out = {0}; json_node(&out, &node, 0); p->free_node(&node);
    if (out.error) { free(out.data); return NULL; } return out.data;
}
void flayer_mpv_free_json(char *text) { free(text); }
int64_t flayer_mpv_copy_frame(flayer_mpv *p, uint8_t *pixels, size_t size) {
    if (!p || !pixels) return -1;
    pthread_mutex_lock(&p->mutex);
    if (!p->front || size < p->bytes) { pthread_mutex_unlock(&p->mutex); return -1; }
    int64_t revision = p->frame_generation;
    if (revision > 0) memcpy(pixels, p->front, p->bytes);
    pthread_mutex_unlock(&p->mutex);
    return revision;
}
void flayer_mpv_render_metrics(flayer_mpv *p, int64_t *rendered, int64_t *skipped, int *width, int *height) {
    pthread_mutex_lock(&p->mutex);
    if (rendered) *rendered = p->frame_generation;
    if (skipped) *skipped = p->skipped_frames;
    if (width) *width = p->width;
    if (height) *height = p->height;
    pthread_mutex_unlock(&p->mutex);
}
int64_t flayer_mpv_frame_revision(flayer_mpv *p) { pthread_mutex_lock(&p->mutex); int64_t n = p->frame_generation; pthread_mutex_unlock(&p->mutex); return n; }
int flayer_mpv_render_error(flayer_mpv *p) { pthread_mutex_lock(&p->mutex); int n = p->render_error; pthread_mutex_unlock(&p->mutex); return n; }
void flayer_mpv_close(flayer_mpv *p) {
    if (!p) return;
    pthread_mutex_lock(&p->mutex);
    if (p->stopping) { pthread_mutex_unlock(&p->mutex); return; }
    p->stopping = 1; p->event_callback = NULL; p->render_callback = NULL;
    pthread_cond_broadcast(&p->condition);
    while (p->callback_active) pthread_cond_wait(&p->condition, &p->mutex);
    pthread_mutex_unlock(&p->mutex);
    if (p->handle && p->set_wakeup) p->set_wakeup(p->handle, NULL, NULL);
    if (p->thread_started) pthread_join(p->render_thread, NULL);
    if (p->gl_context) {
        CGLContextObj prev_ctx = CGLGetCurrentContext();
        CGLLockContext(p->gl_context); CGLSetCurrentContext(p->gl_context); active_gl_owner = p;
        if (p->shade_fbo) { glDeleteFramebuffers(1, &p->shade_fbo); p->shade_fbo = 0; }
        if (p->shade_texture) { glDeleteTextures(1, &p->shade_texture); p->shade_texture = 0; }
        if (p->render) { p->render_set_update(p->render, NULL, NULL); p->render_free(p->render); p->render = NULL; }
        p->shutdown = 1;
        active_gl_owner = NULL;
        // Only teardown retires this context. Never leave it current after close.
        CGLSetCurrentContext(prev_ctx == p->gl_context ? NULL : prev_ctx);
        CGLUnlockContext(p->gl_context);
    } else { p->shutdown = 1; }
    if (p->handle && p->terminate_destroy) p->terminate_destroy(p->handle);
    p->handle = NULL;
    flayer_mpv_release(p);
}
