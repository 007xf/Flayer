#include "VodPublicHTTP.h"
#include <curl/curl.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// Socket-level checks apply after resolution and immediately before connecting.
// HTTP redirects, .netrc, cookies, environment proxies and connection pools are not used.
struct transfer { uint8_t *body; size_t n, alloc, cap; uint16_t fixture; int denied, large; size_t header_bytes; fv_public_metadata *metadata; fv_cancelled cancel; void *ctx; };
static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode initialized;
static void init_curl(void) { initialized = curl_global_init(CURL_GLOBAL_DEFAULT); }
static int public_v4(const unsigned char *p) {
  unsigned a=p[0], b=p[1], c=p[2];
  return a!=0 && a!=10 && a!=127 && a<224 &&
    !(a==100 && (b&192)==64) && !(a==169 && b==254) && !(a==172 && (b&240)==16) &&
    !(a==192 && ((b==0 && (c==0 || c==2)) || (b==88 && c==99) || b==168)) &&
    !(a==198 && (b==18 || b==19 || (b==51 && c==100))) && !(a==203 && b==0 && c==113);
}
static curl_socket_t open_ip(void *opaque, curlsocktype purpose, struct curl_sockaddr *a) {
  struct transfer *t=opaque; int allow=0;
  if (purpose==CURLSOCKTYPE_IPCXN && a->socktype==SOCK_STREAM) {
    if (a->family==AF_INET && a->addrlen>=sizeof(struct sockaddr_in)) {
      const struct sockaddr_in *s=(const struct sockaddr_in *)&a->addr;
      const unsigned char *p=(const unsigned char *)&s->sin_addr;
      allow = public_v4(p) || (t->fixture && ntohs(s->sin_port)==t->fixture && p[0]==127 && p[1]==0 && p[2]==0 && p[3]==1);
    } else if (a->family==AF_INET6 && a->addrlen>=sizeof(struct sockaddr_in6)) {
      const struct sockaddr_in6 *s=(const struct sockaddr_in6 *)&a->addr; const unsigned char *p=s->sin6_addr.s6_addr;
      // Global unicast only; exclude documentation, networking transition/tunnel and special-use prefixes.
      allow = (p[0]&0xe0)==0x20 && !s->sin6_scope_id && !(p[0]==0x20 && p[1]==0x02) &&
        !(p[0]==0x20 && p[1]==0x01 && (p[2]<2 || (p[2]==0x0d && p[3]==0xb8))) &&
        !(p[0]==0x3f && (p[1]&0xf0)==0xf0);
    }
  }
  if (!allow) { t->denied=1; return CURL_SOCKET_BAD; }
  int fd=socket(a->family,a->socktype,a->protocol);
  if(fd>=0 && fcntl(fd,F_SETFD,FD_CLOEXEC)<0) { close(fd); return CURL_SOCKET_BAD; }
  return fd;
}
static size_t receive_body(char *bytes,size_t size,size_t count,void *opaque) {
  struct transfer *t=opaque;
  if(size && count>SIZE_MAX/size){t->large=1; return 0;}
  size_t n=size*count;
  if(n>t->cap-t->n){t->large=1;return 0;}
  if(t->n+n>t->alloc){ size_t next=t->alloc ? t->alloc*2 : 8192; if(next<t->n+n)next=t->n+n; if(next>t->cap)next=t->cap;
    void *p=realloc(t->body,next);if(!p)return 0;t->body=p;t->alloc=next;}
  if(n)memcpy(t->body+t->n,bytes,n);t->n+=n; return n;
}
// No redirects, authentication or proxies. Accept only the final response block, stop on
// truncated/ambiguous policy metadata rather than partially interpreting it.
static int append_header(char *dst,size_t cap,const char *value,size_t n,int append) {
  size_t used=strlen(dst); if(used && !append)return 0;
  if(used){ if(used+1>=cap)return 0;dst[used++]=','; }
  if(n>=cap-used)return 0;
  for(size_t i=0;i<n;i++)if((unsigned char)value[i]<32 || (unsigned char)value[i]>126)return 0;
  memcpy(dst+used,value,n);dst[used+n]=0;return 1;
}
static size_t receive_header(char *p,size_t size,size_t count,void *opaque) {
  struct transfer *t=opaque;
  if(size && count>SIZE_MAX/size){t->large=1;return 0;}
  size_t n=size*count;if(n>32768-t->header_bytes){t->large=1;return 0;}t->header_bytes+=n;
  fv_public_metadata *m=t->metadata;
  if(n>=5 && !memcmp(p,"HTTP/",5)){memset(m,0,sizeof(*m));return n;}
  if(n && (p[0]==' ' || p[0]=='\t')){t->denied=1;return 0;}
  const char *v=memchr(p,':',n);if(!v)return n;
  size_t k=(size_t)(v-p);v++;const char *end=p+n;
  while(v<end && (*v==' '||*v=='\t'))v++;
  while(end>v && (end[-1]=='\r'||end[-1]=='\n'||end[-1]==' '||end[-1]=='\t'))end--;
  size_t len=(size_t)(end-v);int ok=1;
#define IS(name) (k==sizeof(name)-1 && !strncasecmp(p,name,k))
  if(IS("Content-Type"))ok=append_header(m->mime,sizeof(m->mime),v,len,0);
  else if(IS("X-Robots-Tag"))ok=append_header(m->robots,sizeof(m->robots),v,len,1);
  else if(IS("Retry-After"))ok=append_header(m->retry,sizeof(m->retry),v,len,0);
  else if(IS("WWW-Authenticate")||IS("Proxy-Authenticate"))m->auth_required=1;
#undef IS
  if(!ok){t->denied=1;return 0;}return n;
}
static int progress(void *opaque,curl_off_t a,curl_off_t b,curl_off_t c,curl_off_t d) {
  (void)a;(void)b;(void)c;(void)d; struct transfer *t=opaque; return t->cancel && t->cancel(t->ctx);
}
void fv_body_free(void *p){free(p);}
int fv_public_get_meta(const char *url,const char *ua,long ms,size_t cap,uint16_t fixture,fv_cancelled cb,void *ctx,
                  uint8_t **out,size_t *count,long *status,fv_public_metadata *md) {
  *out=NULL;*count=0;*status=0;if(md)memset(md,0,sizeof(*md));
  if(!url||!ua||ms<=0||ms>600000||!cap||cap>16*1024*1024)return 4;
  if(cb && cb(ctx))return 5;
  pthread_once(&once,init_curl);if(initialized!=CURLE_OK)return 1;
  CURL *h=curl_easy_init();if(!h)return 1;
  struct transfer t={.cap=cap,.fixture=fixture,.cancel=cb,.ctx=ctx,.metadata=md};int rc=1;
#define SET(k,v) do {if(curl_easy_setopt(h,k,v)!=CURLE_OK) goto end;}while(0)
  SET(CURLOPT_URL,url); SET(CURLOPT_USERAGENT,ua); SET(CURLOPT_NOSIGNAL,1L);
  SET(CURLOPT_PROTOCOLS_STR,"http,https"); SET(CURLOPT_FOLLOWLOCATION,0L); SET(CURLOPT_PROXY,"");
  SET(CURLOPT_HTTP_VERSION,(long)CURL_HTTP_VERSION_1_1); SET(CURLOPT_ACCEPT_ENCODING,"");
  SET(CURLOPT_TIMEOUT_MS,ms); SET(CURLOPT_CONNECTTIMEOUT_MS,ms);
  SET(CURLOPT_OPENSOCKETFUNCTION,open_ip); SET(CURLOPT_OPENSOCKETDATA,&t);
  if(md){SET(CURLOPT_HEADERFUNCTION,receive_header);SET(CURLOPT_HEADERDATA,&t);}
  SET(CURLOPT_WRITEFUNCTION,receive_body); SET(CURLOPT_WRITEDATA,&t);
  SET(CURLOPT_NOPROGRESS,0L); SET(CURLOPT_XFERINFOFUNCTION,progress); SET(CURLOPT_XFERINFODATA,&t);
  CURLcode result=curl_easy_perform(h);
  if(result==CURLE_OK && curl_easy_getinfo(h,CURLINFO_RESPONSE_CODE,status)==CURLE_OK){
    *out=t.body;t.body=NULL;*count=t.n;rc=0;
  }else if(t.large)rc=3;else if(result==CURLE_ABORTED_BY_CALLBACK)rc=5;
  else if(result==CURLE_OPERATION_TIMEDOUT)rc=2;else if(t.denied)rc=4;
  else if(md && (result==CURLE_PEER_FAILED_VERIFICATION || result==CURLE_SSL_CONNECT_ERROR ||
          result==CURLE_SSL_CERTPROBLEM || result==CURLE_SSL_CACERT_BADFILE))rc=6;
  else if(md && (result==CURLE_COULDNT_CONNECT || result==CURLE_COULDNT_RESOLVE_HOST))rc=7;
end:
  free(t.body);curl_easy_cleanup(h);return rc;
#undef SET
}
int fv_public_get(const char *url,const char *ua,long ms,size_t cap,uint16_t fixture,fv_cancelled cb,void *ctx,
                  uint8_t **out,size_t *count,long *status) {
  return fv_public_get_meta(url,ua,ms,cap,fixture,cb,ctx,out,count,status,NULL);
}
