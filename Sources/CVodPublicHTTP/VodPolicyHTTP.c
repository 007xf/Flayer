#include "VodPolicyHTTP.h"
#include <arpa/inet.h>
#include <curl/curl.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>
struct policy_transfer {
  int family;
  unsigned char ip[16];
  uint16_t port;
  size_t cap, n, allocated;
  uint8_t *body;
  int denied, large;
  fv_cancelled cancel;
  void *ctx;
};
static pthread_once_t boot = PTHREAD_ONCE_INIT;
static CURLcode boot_code;
static void boot_curl(void) {
  boot_code = curl_global_init(CURL_GLOBAL_DEFAULT);
}
static int parse_ip(const char *s, unsigned char *ip) {
  if (!s)
    return 0;
  if (inet_pton(AF_INET, s, ip) == 1)
    return AF_INET;
  if (inet_pton(AF_INET6, s, ip) == 1)
    return AF_INET6;
  return 0;
}
int fv_policy_public_ip(const char *text) {
  unsigned char p[16] = {0};
  int af = parse_ip(text, p);
  if (af == AF_INET)
    return p[0] != 0 && p[0] != 10 && p[0] != 127 && p[0] < 224 &&
           !(p[0] == 100 && (p[1] & 192) == 64) &&
           !(p[0] == 169 && p[1] == 254) &&
           !(p[0] == 172 && (p[1] & 240) == 16) &&
           !(p[0] == 192 && ((p[1] == 0 && (p[2] == 0 || p[2] == 2)) ||
                             (p[1] == 88 && p[2] == 99) || p[1] == 168)) &&
           !(p[0] == 198 &&
             (p[1] == 18 || p[1] == 19 || (p[1] == 51 && p[2] == 100))) &&
           !(p[0] == 203 && p[1] == 0 && p[2] == 113);
  if (af == AF_INET6)
    return (p[0] & 224) == 32 && !(p[0] == 32 && p[1] == 2) &&
           !(p[0] == 32 && p[1] == 1 &&
             (p[2] < 2 || (p[2] == 13 && p[3] == 184))) &&
           !(p[0] == 63 && (p[1] & 240) == 240);
  return 0;
}
static curl_socket_t pin_socket(void *ctx, curlsocktype why,
                                struct curl_sockaddr *addr) {
  struct policy_transfer *t = ctx;
  int match = 0;
  if (why == CURLSOCKTYPE_IPCXN && addr->socktype == SOCK_STREAM &&
      addr->family == t->family) {
    if (addr->family == AF_INET &&
        addr->addrlen >= sizeof(struct sockaddr_in)) {
      struct sockaddr_in *a = (struct sockaddr_in *)&addr->addr;
      match =
          ntohs(a->sin_port) == t->port && memcmp(&a->sin_addr, t->ip, 4) == 0;
    } else if (addr->family == AF_INET6 &&
               addr->addrlen >= sizeof(struct sockaddr_in6)) {
      struct sockaddr_in6 *a = (struct sockaddr_in6 *)&addr->addr;
      match = !a->sin6_scope_id && ntohs(a->sin6_port) == t->port &&
              memcmp(&a->sin6_addr, t->ip, 16) == 0;
    }
  }
  if (!match) {
    t->denied = 1;
    return CURL_SOCKET_BAD;
  }
  int fd = socket(addr->family, addr->socktype, addr->protocol);
  if (fd >= 0 && fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
    close(fd);
    return CURL_SOCKET_BAD;
  }
  return fd;
}
static size_t collect(char *buf, size_t sz, size_t nm, void *ctx) {
  struct policy_transfer *t = ctx;
  if (sz && nm > SIZE_MAX / sz) {
    t->large = 1;
    return 0;
  }
  size_t add = sz * nm;
  if (add > t->cap - t->n) {
    t->large = 1;
    return 0;
  }
  if (t->n + add > t->allocated) {
    size_t next = t->allocated ? t->allocated * 2 : 4096;
    if (next < t->n + add)
      next = t->n + add;
    if (next > t->cap)
      next = t->cap;
    void *p = realloc(t->body, next);
    if (!p)
      return 0;
    t->body = p;
    t->allocated = next;
  }
  if (add)
    memcpy(t->body + t->n, buf, add);
  t->n += add;
  return add;
}
static int progress(void *ctx, curl_off_t a, curl_off_t b, curl_off_t c,
                    curl_off_t d) {
  (void)a;
  (void)b;
  (void)c;
  (void)d;
  struct policy_transfer *t = ctx;
  return t->cancel && t->cancel(t->ctx);
}
static int dns_name(const char *s) {
  if (!s || !*s || strlen(s) > 253)
    return 0;
  for (const char *p = s; *p; p++)
    if (!((*p >= 'a' && *p <= 'z') || (*p >= '0' && *p <= '9') || *p == '-' ||
          *p == '.'))
      return 0;
  return 1;
}
static int valid_ua(const char *s) {
  if (!s)
    return 0;
  const size_t n = strnlen(s, 257);
  if (!n || n > 256 || s[0] == ' ' || s[n - 1] == ' ')
    return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = (unsigned char)s[i];
    if (c < 32 || c > 126)
      return 0;
  }
  return 1;
}
int fv_policy_fetch(int mode, const char *url, const char *ua,
                    const char *proxy, const char *host, const char *ip,
                    uint16_t port, const uint8_t *post, size_t len, long ms,
                    size_t cap, fv_cancelled cb, void *ctx, uint8_t **out,
                    size_t *size, long *status) {
  *out = NULL;
  *size = 0;
  *status = 0;
  struct policy_transfer t = {
      .port = port, .cap = cap, .cancel = cb, .ctx = ctx};
  t.family = parse_ip(ip, t.ip);
  if (mode < 1 || mode > 3 || !url || !valid_ua(ua) || !host || !t.family ||
      !port || !cap || cap > 16 * 1024 * 1024 || ms < 1 || ms > 600000 ||
      (mode == 1) != !!(proxy && *proxy) ||
      (mode == 2 &&
       (!post || len < 12 || len > 512 || strncmp(url, "https://", 8))) ||
      (mode != 2 && len != 0))
    return 4;
  if (cb && cb(ctx))
    return 5;
  pthread_once(&boot, boot_curl);
  if (boot_code != CURLE_OK)
    return 6;
  CURL *h = curl_easy_init();
  if (!h)
    return 1;
  struct curl_slist *pins = NULL, *headers = NULL;
  int rc = 1;
  char spec[384];
#define CFG(k, v)                                                              \
  do {                                                                         \
    if (curl_easy_setopt(h, k, v) != CURLE_OK) {                               \
      rc = 6;                                                                  \
      goto end;                                                                \
    }                                                                          \
  } while (0)
  CFG(CURLOPT_URL, url);
  CFG(CURLOPT_PROTOCOLS_STR, mode == 2 ? "https" : "http,https");
  CFG(CURLOPT_USERAGENT, ua);
  CFG(CURLOPT_NOSIGNAL, 1L);
  // RFC 8484 prefers HTTP/2. Negotiate on the very same pinned TLS connection;
  // never enable http/3, alt-svc, an alternate host, or a second resolver on
  // failure.
  const curl_version_info_data *v = curl_version_info(CURLVERSION_NOW);
  CFG(CURLOPT_HTTP_VERSION,
      (long)((mode == 2 && v && (v->features & CURL_VERSION_HTTP2))
                 ? CURL_HTTP_VERSION_2TLS
                 : CURL_HTTP_VERSION_1_1));
  CFG(CURLOPT_FOLLOWLOCATION, 0L);
  CFG(CURLOPT_NETRC, (long)CURL_NETRC_IGNORED);
  CFG(CURLOPT_HTTPAUTH, (long)CURLAUTH_NONE);
  CFG(CURLOPT_PROXYAUTH, (long)CURLAUTH_NONE);
  CFG(CURLOPT_SSL_VERIFYPEER, 1L);
  CFG(CURLOPT_SSL_VERIFYHOST, 2L);
  CFG(CURLOPT_PROXY, mode == 1 ? proxy : "");
  CFG(CURLOPT_NOPROXY, mode == 1 ? "" : "*");
  if (mode == 1) {
    CFG(CURLOPT_PROXY_SSL_VERIFYPEER, 1L);
    CFG(CURLOPT_PROXY_SSL_VERIFYHOST, 2L);
  }
  CFG(CURLOPT_TIMEOUT_MS, ms);
  CFG(CURLOPT_CONNECTTIMEOUT_MS, ms);
  CFG(CURLOPT_ACCEPT_ENCODING, "");
  CFG(CURLOPT_OPENSOCKETFUNCTION, pin_socket);
  CFG(CURLOPT_OPENSOCKETDATA, &t);
  CFG(CURLOPT_WRITEFUNCTION, collect);
  CFG(CURLOPT_WRITEDATA, &t);
  CFG(CURLOPT_NOPROGRESS, 0L);
  CFG(CURLOPT_XFERINFOFUNCTION, progress);
  CFG(CURLOPT_XFERINFODATA, &t);
  if (mode != 1) {
    unsigned char literal[16] = {0};
    int af = parse_ip(host, literal);
    if (af) {
      if (af != t.family || memcmp(literal, t.ip, af == AF_INET ? 4 : 16)) {
        rc = 4;
        goto end;
      }
    } else {
      if (!dns_name(host)) {
        rc = 4;
        goto end;
      }
      int n = snprintf(spec, sizeof(spec),
                       t.family == AF_INET6 ? "%s:%u:[%s]" : "%s:%u:%s", host,
                       port, ip);
      if (n < 0 || (size_t)n >= sizeof(spec) ||
          (pins = curl_slist_append(NULL, spec)) == NULL) {
        rc = 4;
        goto end;
      }
      CFG(CURLOPT_RESOLVE, pins);
    }
  }
  if (mode == 2) {
    headers = curl_slist_append(NULL, "Content-Type: application/dns-message");
    if (!headers)
      goto end;
    struct curl_slist *next =
        curl_slist_append(headers, "Accept: application/dns-message");
    if (!next)
      goto end;
    headers = next;
    CFG(CURLOPT_HTTPHEADER, headers);
    CFG(CURLOPT_POSTFIELDS, (const char *)post);
    CFG(CURLOPT_POSTFIELDSIZE, (long)len);
  }
  CURLcode result = curl_easy_perform(h);
  if (result == CURLE_OK &&
      curl_easy_getinfo(h, CURLINFO_RESPONSE_CODE, status) == CURLE_OK) {
    if (mode == 2 && *status >= 200 && *status < 300) {
      char *mime = NULL;
      (void)curl_easy_getinfo(h, CURLINFO_CONTENT_TYPE, &mime);
      size_t m = mime ? strcspn(mime, ";") : 0;
      while (m && (mime[m - 1] == ' ' || mime[m - 1] == '\t'))
        m--;
      if (m != strlen("application/dns-message") ||
          strncasecmp(mime, "application/dns-message", m)) {
        rc = 7;
        goto end;
      }
    }
    *out = t.body;
    t.body = NULL;
    *size = t.n;
    rc = 0;
  } else if (t.large)
    rc = 3;
  else if (result == CURLE_OPERATION_TIMEDOUT)
    rc = 2;
  else if (t.denied)
    rc = 4;
  else if (result == CURLE_ABORTED_BY_CALLBACK)
    rc = 5;
  else if (result == CURLE_NOT_BUILT_IN || result == CURLE_UNSUPPORTED_PROTOCOL)
    rc = 6;
end:
  curl_easy_cleanup(h);
  curl_slist_free_all(headers);
  curl_slist_free_all(pins);
  free(t.body);
  return rc;
#undef CFG
}
