#pragma once
#include <stddef.h>
#include <stdint.h>
// Result codes: 0 success, 1 transport, 2 timeout, 3 body too large, 4 policy, 5 cancelled.
typedef int (*fv_cancelled)(void *);
int fv_public_get(const char *url, const char *ua, long timeout_ms, size_t cap,
                  uint16_t fixture_port, fv_cancelled cancel, void *context,
                  uint8_t **out, size_t *count, long *status);
void fv_body_free(void *p);
// Optional bounded public response metadata. No arbitrary header, cookies or status text are returned.
typedef struct { char mime[128], robots[512], retry[128]; int auth_required; } fv_public_metadata;
int fv_public_get_meta(const char *url, const char *ua, long timeout_ms, size_t cap,
                       uint16_t fixture_port, fv_cancelled cancel, void *context,
                       uint8_t **out, size_t *count, long *status, fv_public_metadata *metadata);
