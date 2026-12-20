#pragma once
#include "VodPublicHTTP.h"
/* Private per-transfer handle. mode: 1 explicit HTTP(S) proxy GET; 2 HTTPS
   DNS-message POST; 3 IP-pinned origin GET. The socket callback permits only
   the selected numeric peer & port. No cookies, ambient proxies, credentials,
   redirects, system DNS for named direct peers or shared DNS cache. Error: 1
   transport, 2 timeout, 3 oversize, 4 policy, 5 cancellation, 6 option
   unsupported, 7 wrong DNS MIME. */
int fv_policy_fetch(int mode, const char *url, const char *ua,
                    const char *proxy, const char *peer_host,
                    const char *peer_ip, uint16_t peer_port,
                    const uint8_t *post, size_t post_len, long timeout_ms,
                    size_t cap, fv_cancelled cancel, void *context,
                    uint8_t **out, size_t *count, long *status);
int fv_policy_public_ip(const char *text);
