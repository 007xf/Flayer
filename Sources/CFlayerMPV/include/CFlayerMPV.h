#ifndef CFLAYER_MPV_H
#define CFLAYER_MPV_H
#include <stdint.h>
#include <stddef.h>
typedef struct flayer_mpv flayer_mpv;
typedef void (*flayer_mpv_callback)(void *context);
typedef struct {
    int event_id, error, end_reason;
    int64_t playlist_entry_id;
    uint64_t reply_id;
    char *property_name;
    uint64_t hook_id;
    /* Borrowed until the next poll on the same client. */
    const void *command_result;
} flayer_mpv_event;
/* Client APIs are serialized by MPVBackend. Render APIs never invoke client APIs.
 * The renderer reference retains the wrapper, so detached layers remain safe after close. */
flayer_mpv *flayer_mpv_open(const char *, char *error, size_t error_size);
void flayer_mpv_retain(flayer_mpv *);
void flayer_mpv_release(flayer_mpv *);
int flayer_mpv_option(flayer_mpv *, const char *, const char *);
int flayer_mpv_initialize(flayer_mpv *, int width, int height);
int flayer_mpv_initialize_gl(flayer_mpv *);
/* flags: FLAYER_MPV_GL_FLOAT asks for a half-float pixel format and RGBA16F frames
 * (EDR output). A refused float format or context falls back to the 8-bit one.
 * FLAYER_MPV_GL_REFUSE_FLOAT_CONTEXT (tests only) treats the float context as refused. */
#define FLAYER_MPV_GL_FLOAT 1
#define FLAYER_MPV_GL_REFUSE_FLOAT_CONTEXT 2
int flayer_mpv_initialize_gl_ex(flayer_mpv *, int flags);
int flayer_mpv_gl_is_float(flayer_mpv *);
void *flayer_mpv_gl_context(flayer_mpv *);
void *flayer_mpv_gl_pixel_format(flayer_mpv *);
/* Caller supplies current CGL context belonging to this renderer; C serializes draw/free.
 * fbo is current CAOpenGLLayer framebuffer; width/height are backing pixels. */
int flayer_mpv_gl_needs_frame(flayer_mpv *);
/* Only a successful display submission clears this signal. Skip/readback consume only the general update. */
int flayer_mpv_gl_needs_display(flayer_mpv *);
/* A peek observes the next frame without consuming it or clearing the display signal.
 * wait_ns is a remaining duration measured with mpv's clock, before any draw lead. */
typedef struct { int needs_display; int64_t wait_ns; } flayer_mpv_display_timing;
int flayer_mpv_gl_peek_display(flayer_mpv *, flayer_mpv_display_timing *out);
int64_t flayer_mpv_target_delay_ns(int64_t raw_target, int64_t now_ns);
int64_t flayer_mpv_time_ns(flayer_mpv *);
/* Rechecks timing on the drawing context. A positive retry_ns means no render
 * or swap; keep the request and retry after that duration, including for resizes. */
int flayer_mpv_gl_submit_due(flayer_mpv *, int fbo, int width, int height, int flip_y, int force,
                             int64_t lead_ns, int *submitted, int64_t *retry_ns);
int flayer_mpv_gl_submit(flayer_mpv *, int fbo, int width, int height, int flip_y, int force, int *submitted);
int flayer_mpv_gl_render(flayer_mpv *, int fbo, int width, int height, int flip_y, int force);
int flayer_mpv_gl_skip(flayer_mpv *);
void flayer_mpv_gl_report_swap(flayer_mpv *);
/* Headless GPU validation: render into a temporary GL texture/FBO and read back RGBA.
 * NULL rgba renders and waits for the GPU without a readback (performance sampling). */
int flayer_mpv_gl_read_frame(flayer_mpv *, int width, int height, uint8_t *rgba, size_t bytes);
/* Harness-only persistent offscreen target (RGBA8): create once, render many times, free before closing. */
int flayer_mpv_gl_shade_target(flayer_mpv *, int width, int height);
int flayer_mpv_gl_shade_render(flayer_mpv *, uint8_t *rgba, size_t bytes);
void flayer_mpv_gl_shade_free(flayer_mpv *);
void flayer_mpv_set_render_callback(flayer_mpv *, flayer_mpv_callback, void *);
void flayer_mpv_set_event_callback(flayer_mpv *, flayer_mpv_callback, void *);
/* Optional test diagnostics retain only expected shader name and two counters. */
int flayer_mpv_shader_diagnostics(flayer_mpv *, const char *expected_pass);
void flayer_mpv_shader_diagnostic_counts(flayer_mpv *, int64_t *passes, int64_t *errors);
int flayer_mpv_observe(flayer_mpv *, uint64_t id, const char *property);
int flayer_mpv_command(flayer_mpv *, uint64_t id, const char *const *arguments);
/* Synchronous; only for commands that must land before a pending hook continues. */
int flayer_mpv_command_now(flayer_mpv *, const char *const *arguments);
int flayer_mpv_hook_add(flayer_mpv *, const char *name, int priority);
int flayer_mpv_hook_continue(flayer_mpv *, uint64_t id);
void flayer_mpv_abort_command(flayer_mpv *, uint64_t id);
int flayer_mpv_set_string(flayer_mpv *, const char *, const char *);
int flayer_mpv_set_double(flayer_mpv *, const char *, double);
int flayer_mpv_set_flag(flayer_mpv *, const char *, int);
int flayer_mpv_set_string_list(flayer_mpv *, const char *, const char *const *, int);
int flayer_mpv_get_double(flayer_mpv *, const char *, double *);
int flayer_mpv_get_flag(flayer_mpv *, const char *, int *);
char *flayer_mpv_get_string(flayer_mpv *, const char *);
char *flayer_mpv_get_json(flayer_mpv *, const char *);
void flayer_mpv_free_string(flayer_mpv *, char *);
void flayer_mpv_free_json(char *);
flayer_mpv_event flayer_mpv_poll(flayer_mpv *);
void flayer_mpv_event_release(flayer_mpv_event *);
int flayer_mpv_poster_frame(const flayer_mpv_event *, int maximum_edge, uint8_t *rgb, size_t bytes, int *width, int *height);
const char *flayer_mpv_error(flayer_mpv *, int code);
int64_t flayer_mpv_copy_frame(flayer_mpv *, uint8_t *, size_t);
int64_t flayer_mpv_frame_revision(flayer_mpv *);
void flayer_mpv_render_metrics(flayer_mpv *, int64_t *rendered, int64_t *skipped, int *width, int *height);
int flayer_mpv_render_error(flayer_mpv *);
void flayer_mpv_close(flayer_mpv *);
#endif
