#define _DARWIN_C_SOURCE
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/wait.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdatomic.h>
#include <errno.h>
#include <time.h>
#include <curl/curl.h>
#include <pthread.h>
#include <netdb.h>
#include <arpa/inet.h>
static pthread_once_t curl_once=PTHREAD_ONCE_INIT;
static void init_curl(void){curl_global_init(CURL_GLOBAL_DEFAULT);}
#define ZW_MCP_CURL_POOL_CAP 4
static pthread_mutex_t curl_pool_lock=PTHREAD_MUTEX_INITIALIZER;
static CURL *curl_pool[ZW_MCP_CURL_POOL_CAP];
static size_t curl_pool_len=0;
static CURL *acquire_curl(void){
 pthread_once(&curl_once,init_curl);
 pthread_mutex_lock(&curl_pool_lock);
 CURL *h=curl_pool_len?curl_pool[--curl_pool_len]:NULL;
 pthread_mutex_unlock(&curl_pool_lock);
 if(h){curl_easy_reset(h);return h;}
 return curl_easy_init();
}
static void release_curl(CURL *h){
 if(!h)return;
 pthread_mutex_lock(&curl_pool_lock);
 if(curl_pool_len<ZW_MCP_CURL_POOL_CAP){curl_pool[curl_pool_len++]=h;h=NULL;}
 pthread_mutex_unlock(&curl_pool_lock);
 if(h)curl_easy_cleanup(h);
}
static int check_ipv4(const unsigned char a[4],int allow_private,int allow_loopback){
 if(a[0]==0)return 0;
 if(a[0]==127)return allow_loopback;
 if(a[0]==169&&a[1]==254)return 0;
 if(a[0]==100&&a[1]>=64&&a[1]<=127)return 0;
 if(a[0]>=224)return 0;
 if(a[0]==10||(a[0]==172&&a[1]>=16&&a[1]<=31)||(a[0]==192&&a[1]==168))return allow_private;
 return 1;
}
static int check_ipv6(const unsigned char a[16],int allow_private,int allow_loopback){
 int zero=1;for(int i=0;i<16;i++)if(a[i]){zero=0;break;}if(zero)return 0;
 int loop=1;for(int i=0;i<15;i++)if(a[i]){loop=0;break;}if(loop&&a[15]==1)return allow_loopback;
 int mapped=(a[10]==0xff&&a[11]==0xff);if(mapped){for(int i=0;i<10;i++)if(a[i]){mapped=0;break;}if(mapped)return check_ipv4(a+12,allow_private,allow_loopback);}
 if(a[0]==0xff)return 0;
 if(a[0]==0xfe&&(a[1]&0xc0)==0x80)return 0;
 if((a[0]&0xfe)==0xfc)return allow_private;
 return 1;
}
static int is_loopback_name(const char *host){
 return !strcasecmp(host,"localhost")||!strcmp(host,"127.0.0.1")||!strcmp(host,"::1");
}
static int is_authority_end(char c){return c=='\0'||c=='/'||c=='?'||c=='#';}
static int resolve_and_check_endpoint(const char *url,int allow_private,char *resolve_entry,size_t resolve_cap){
 if(resolve_entry&&resolve_cap)resolve_entry[0]=0;
 const char *p=strstr(url,"://");if(!p)return 0;
 int is_https=(p-url==5&&!strncasecmp(url,"https",5));
 int is_http=(p-url==4&&!strncasecmp(url,"http",4));
 if(!is_https&&!is_http)return 0;
 const char *start=p+3;const char *end=start;
 int bracketed=(*start=='[');
 char host[512];
 if(bracketed){start++;end=strchr(start,']');if(!end)return 0;}
 else{while(*end&&*end!='/'&&*end!='?'&&*end!='#'&&*end!=':'){if(*end=='@')return 0;end++;}}
 size_t len=(size_t)(end-start);if(!len||len>=sizeof host)return 0;
 memcpy(host,start,len);host[len]=0;
 if(strchr(host,'@'))return 0;
 unsigned port=is_https?443:80;
 const char *after_host=bracketed?(end+1):end;
 if(*after_host==':'){
  char *port_end=NULL;
  unsigned long parsed=strtoul(after_host+1,&port_end,10);
  if(port_end==after_host+1||parsed==0||parsed>65535||!is_authority_end(*port_end))return 0;
  port=(unsigned)parsed;
 }else if(!is_authority_end(*after_host)){
  return 0;
 }
 int allow_loopback=is_loopback_name(host);
 if(is_http&&!allow_loopback)return 0;
 unsigned char v4buf[4],v6buf[16];
 if(inet_pton(AF_INET,host,v4buf)==1){
  return check_ipv4(v4buf,allow_private,allow_loopback);
 }
 if(inet_pton(AF_INET6,host,v6buf)==1){
  return check_ipv6(v6buf,allow_private,allow_loopback);
 }
 if(bracketed)return 0;
 struct addrinfo hints={0},*res=NULL;hints.ai_family=AF_UNSPEC;hints.ai_socktype=SOCK_STREAM;
 if(getaddrinfo(host,NULL,&hints,&res)!=0||!res)return 0;
 int ok=1;
 char ips[512]={0};
 size_t ips_used=0;
 int ip_count=0;
 for(struct addrinfo *it=res;it;it=it->ai_next){
  char one[INET6_ADDRSTRLEN+4]={0};
  if(it->ai_family==AF_INET){
   const struct sockaddr_in *s=(const struct sockaddr_in*)it->ai_addr;
   if(!check_ipv4((const unsigned char*)&s->sin_addr,allow_private,allow_loopback)){ok=0;break;}
   if(ip_count<8&&inet_ntop(AF_INET,&s->sin_addr,one,sizeof one)){
    size_t olen=strlen(one);
    if(ips_used+(ips_used?1:0)+olen<sizeof ips){
     if(ips_used)ips[ips_used++]=',';
     memcpy(ips+ips_used,one,olen);ips_used+=olen;ips[ips_used]=0;ip_count++;
    }
   }
  }else if(it->ai_family==AF_INET6){
   const struct sockaddr_in6 *s=(const struct sockaddr_in6*)it->ai_addr;
   if(!check_ipv6((const unsigned char*)&s->sin6_addr,allow_private,allow_loopback)){ok=0;break;}
   char raw6[INET6_ADDRSTRLEN]={0};
   if(ip_count<8&&inet_ntop(AF_INET6,&s->sin6_addr,raw6,sizeof raw6)){
    int wn=snprintf(one,sizeof one,"[%s]",raw6);
    if(wn>0&&(size_t)wn<sizeof one&&ips_used+(ips_used?1:0)+(size_t)wn<sizeof ips){
     if(ips_used)ips[ips_used++]=',';
     memcpy(ips+ips_used,one,(size_t)wn);ips_used+=(size_t)wn;ips[ips_used]=0;ip_count++;
    }
   }
  }
 }
 freeaddrinfo(res);
 if(!ok||!ips_used)return 0;
 if(resolve_entry&&resolve_cap){
  // Permanent CURLOPT_RESOLVE entry (no '+' prefix) prevents CURLOPT_DNS_CACHE_TIMEOUT=0
  // from expiring the pinned IP and triggering an unpinned DNS rebinding lookup.
  // Callers remove `-host:port` before returning pooled handles.
  int n=snprintf(resolve_entry,resolve_cap,"%s:%u:%s",host,port,ips);
  if(n<0||(size_t)n>=resolve_cap)return 0;
 }
 return 1;
}
static void make_resolve_remove(const char *resolve_entry,char *out,size_t cap){
 if(!out||cap==0)return;
 out[0]=0;
 if(!resolve_entry||!resolve_entry[0])return;
 const char *c1=strchr(resolve_entry,':');
 const char *c2=c1?strchr(c1+1,':'):NULL;
 if(!c2)return;
 size_t prefix_len=(size_t)(c2-resolve_entry);
 if(prefix_len+2>cap)return;
 out[0]='-';
 memcpy(out+1,resolve_entry,prefix_len);
 out[prefix_len+1]=0;
}
static void disable_ambient_proxy(CURL *h){
 curl_easy_setopt(h,CURLOPT_PROXY,"");
 curl_easy_setopt(h,CURLOPT_NOPROXY,"*");
}
static void set_http_protocols(CURL *h){
#ifdef CURLOPT_PROTOCOLS_STR
 if(curl_easy_setopt(h,CURLOPT_PROTOCOLS_STR,"http,https")==CURLE_OK)return;
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
 curl_easy_setopt(h,CURLOPT_PROTOCOLS,CURLPROTO_HTTP|CURLPROTO_HTTPS);
#pragma clang diagnostic pop
}
typedef int (*zw_cancel)(void *);
typedef int (*zw_sink)(void *, const unsigned char *, size_t);
typedef struct { pid_t pid; int input,output,error; } zw_mcp;
static long long now_ms(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return (long long)t.tv_sec*1000+t.tv_nsec/1000000;}
void *zw_mcp_start(const char *program,char *const argv[],char *const env[],const char *cwd){
 int in[2]={-1,-1},out[2]={-1,-1},err[2]={-1,-1};zw_mcp *p=NULL;
 if(pipe(in)||pipe(out)||pipe(err))goto fail;
 posix_spawn_file_actions_t f;posix_spawnattr_t a;posix_spawn_file_actions_init(&f);posix_spawnattr_init(&a);
 posix_spawn_file_actions_adddup2(&f,in[0],0);posix_spawn_file_actions_adddup2(&f,out[1],1);posix_spawn_file_actions_adddup2(&f,err[1],2);
 if(cwd&&*cwd)posix_spawn_file_actions_addchdir_np(&f,cwd);
 posix_spawnattr_setflags(&a,POSIX_SPAWN_SETPGROUP|POSIX_SPAWN_CLOEXEC_DEFAULT);posix_spawnattr_setpgroup(&a,0);
 pid_t pid;int rc=posix_spawn(&pid,program,&f,&a,argv,env);posix_spawn_file_actions_destroy(&f);posix_spawnattr_destroy(&a);if(rc)goto fail;
 p=calloc(1,sizeof(*p));if(!p){kill(-pid,SIGKILL);waitpid(pid,NULL,0);goto fail;}
 close(in[0]);close(out[1]);close(err[1]);p->pid=pid;p->input=in[1];p->output=out[0];p->error=err[0];
 fcntl(p->input,F_SETFL,O_NONBLOCK);fcntl(p->output,F_SETFL,O_NONBLOCK);fcntl(p->error,F_SETFL,O_NONBLOCK);
 fcntl(p->input,F_SETFD,FD_CLOEXEC);fcntl(p->output,F_SETFD,FD_CLOEXEC);fcntl(p->error,F_SETFD,FD_CLOEXEC);
 int one=1;fcntl(p->input,F_SETNOSIGPIPE,one);return p;
 fail:for(int i=0;i<2;i++){if(in[i]>=0)close(in[i]);if(out[i]>=0)close(out[i]);if(err[i]>=0)close(err[i]);}return NULL;
}
static void drain(zw_mcp *p){char b[4096];for(int i=0;i<16;i++)if(read(p->error,b,sizeof b)<=0)break;}
int zw_mcp_write(void *raw,const unsigned char *b,size_t n,unsigned timeout,zw_cancel cancel,void *ctx){zw_mcp *p=raw;long long end=now_ms()+timeout;while(n){if(cancel&&cancel(ctx))return -3;if(now_ms()>=end)return -2;drain(p);ssize_t k=write(p->input,b,n);if(k>0){b+=k;n-=k;continue;}if(k<0&&errno!=EAGAIN&&errno!=EINTR)return -1;struct pollfd f={p->input,POLLOUT,0};poll(&f,1,10);}return 0;}
int zw_mcp_read(void *raw,unsigned char *b,size_t n,unsigned timeout,zw_cancel cancel,void *ctx){zw_mcp *p=raw;long long end=now_ms()+timeout;for(;;){if(cancel&&cancel(ctx))return -3;drain(p);ssize_t k=read(p->output,b,n);if(k>0)return (int)k;if(k==0)return -1;if(errno!=EAGAIN&&errno!=EINTR)return -1;if(now_ms()>=end)return -2;struct pollfd f={p->output,POLLIN,0};poll(&f,1,10);}}
void zw_mcp_close(void *raw){if(!raw)return;zw_mcp *p=raw;close(p->input);long long end=now_ms()+100;int status;int reaped=0;for(;;){pid_t w=waitpid(p->pid,&status,WNOHANG);if(w==p->pid||(w<0&&errno==ECHILD)){reaped=1;break;}if(now_ms()>=end)break;usleep(5000);}if(!reaped){kill(-p->pid,SIGTERM);end=now_ms()+200;for(;;){pid_t w=waitpid(p->pid,&status,WNOHANG);if(w==p->pid||(w<0&&errno==ECHILD)){reaped=1;break;}if(now_ms()>=end)break;usleep(5000);}}if(!reaped){kill(-p->pid,SIGKILL);while(waitpid(p->pid,&status,0)<0&&errno==EINTR){}}close(p->output);close(p->error);free(p);}
typedef struct {zw_sink sink;void *ctx;zw_cancel cancel;void *cancel_ctx;char *session;char *type;char *challenge;int stopped;size_t total;long long *deadline;int timedout;int acknowledged;} web_ctx;
static size_t body_cb(char *b,size_t s,size_t n,void *raw){web_ctx *c=raw;size_t len=s*n;c->total+=len;if(c->total>32U*1024U*1024U)return 0;long long before=now_ms();int r=c->sink(c->ctx,(unsigned char*)b,len);*c->deadline+=now_ms()-before;if(r==2){c->acknowledged=1;return len;}if(r){c->stopped=r;return 0;}return len;}
static size_t header_cb(char *b,size_t s,size_t n,void *raw){web_ctx *c=raw;size_t len=s*n;char *dest=NULL;size_t cap=0,offset=0;if(len>15&&!strncasecmp(b,"Mcp-Session-Id:",15)){dest=c->session;cap=512;offset=15;}if(len>13&&!strncasecmp(b,"Content-Type:",13)){dest=c->type;cap=128;offset=13;}if(len>17&&!strncasecmp(b,"WWW-Authenticate:",17)){dest=c->challenge;cap=8192;offset=17;}if(dest){while(offset<len&&(b[offset]==' '||b[offset]=='\t'))offset++;size_t end=len;while(end>offset&&(b[end-1]=='\r'||b[end-1]=='\n'||b[end-1]==' '))end--;if(end-offset>=cap)return 0;for(size_t i=offset;i<end;i++)if((unsigned char)b[i]<32||b[i]==127)return 0;memcpy(dest,b+offset,end-offset);dest[end-offset]=0;}return len;}
static int progress_cb(void *raw,curl_off_t a,curl_off_t b,curl_off_t c,curl_off_t d){(void)a;(void)b;(void)c;(void)d;web_ctx *x=raw;if(now_ms()>=*x->deadline){x->timedout=1;return 1;}return x->cancel&&x->cancel(x->cancel_ctx);}
int zw_mcp_http(const char *url,int allow_private,const char *method,const char *const *headers,size_t count,const unsigned char *body,size_t size,unsigned timeout,zw_sink sink,void *ctx,zw_cancel cancel,void *cancel_ctx,char *session,char *type,char *challenge,unsigned *status,zw_sink listener,void *listener_ctx,char *listener_type,const unsigned char *listener_body,size_t listener_size){
 char resolve_entry[1024]={0};
 char resolve_remove[640]={0};
 if(!resolve_and_check_endpoint(url,allow_private,resolve_entry,sizeof resolve_entry))return -4;
 make_resolve_remove(resolve_entry,resolve_remove,sizeof resolve_remove);
 CURL *h=acquire_curl();if(!h)return -1;long long deadline=now_ms()+timeout;web_ctx c={sink,ctx,cancel,cancel_ctx,session,type,challenge,0,0,&deadline,0};struct curl_slist *list=NULL;struct curl_slist *resolve_list=NULL;struct curl_slist *remove_list=NULL;
 if(resolve_entry[0]){resolve_list=curl_slist_append(NULL,resolve_entry);if(!resolve_list){release_curl(h);return -1;}}
 if(resolve_remove[0]){remove_list=curl_slist_append(NULL,resolve_remove);if(!remove_list){curl_slist_free_all(resolve_list);release_curl(h);return -1;}}
 for(size_t i=0;i<count;i++){struct curl_slist *next=curl_slist_append(list,headers[i]);if(!next){curl_slist_free_all(remove_list);curl_slist_free_all(resolve_list);curl_slist_free_all(list);release_curl(h);return -1;}list=next;}
 int has_body=(size>0||!strcasecmp(method,"POST")||!strcasecmp(method,"PUT")||!strcasecmp(method,"PATCH"));
 curl_easy_setopt(h,CURLOPT_URL,url);if(resolve_list)curl_easy_setopt(h,CURLOPT_RESOLVE,resolve_list);curl_easy_setopt(h,CURLOPT_DNS_CACHE_TIMEOUT,0L);curl_easy_setopt(h,CURLOPT_FORBID_REUSE,1L);curl_easy_setopt(h,CURLOPT_CUSTOMREQUEST,method);curl_easy_setopt(h,CURLOPT_HTTPHEADER,list);if(has_body){curl_easy_setopt(h,CURLOPT_POSTFIELDS,body);curl_easy_setopt(h,CURLOPT_POSTFIELDSIZE_LARGE,(curl_off_t)size);}
 disable_ambient_proxy(h);
 set_http_protocols(h);curl_easy_setopt(h,CURLOPT_FOLLOWLOCATION,0L);curl_easy_setopt(h,CURLOPT_TIMEOUT_MS,0L);curl_easy_setopt(h,CURLOPT_CONNECTTIMEOUT_MS,(long)timeout);curl_easy_setopt(h,CURLOPT_NOSIGNAL,1L);
 curl_easy_setopt(h,CURLOPT_WRITEFUNCTION,body_cb);curl_easy_setopt(h,CURLOPT_WRITEDATA,&c);curl_easy_setopt(h,CURLOPT_HEADERFUNCTION,header_cb);curl_easy_setopt(h,CURLOPT_HEADERDATA,&c);curl_easy_setopt(h,CURLOPT_NOPROGRESS,0L);curl_easy_setopt(h,CURLOPT_XFERINFOFUNCTION,progress_cb);curl_easy_setopt(h,CURLOPT_XFERINFODATA,&c);
 CURLcode r=CURLE_OK;
 if(listener){
  CURL *get=acquire_curl();CURLM *multi=curl_multi_init();
  if(!get||!multi){if(get)release_curl(get);if(multi)curl_multi_cleanup(multi);curl_slist_free_all(remove_list);curl_slist_free_all(resolve_list);curl_slist_free_all(list);release_curl(h);return -1;}
  char get_session[512]={0},get_challenge[8192]={0};web_ctx g={listener,listener_ctx,cancel,cancel_ctx,get_session,listener_type,get_challenge,0,0,&deadline,0};
  struct curl_slist *listen_headers=NULL;
  if(listener_body){
   for(size_t i=0;i<count;i++){if(!strncasecmp(headers[i],"Mcp-Method:",11)||!strncasecmp(headers[i],"Mcp-Name:",9)||!strncasecmp(headers[i],"Mcp-Param-",10))continue;struct curl_slist *next=curl_slist_append(listen_headers,headers[i]);if(!next){curl_slist_free_all(listen_headers);release_curl(get);curl_multi_cleanup(multi);curl_slist_free_all(remove_list);curl_slist_free_all(resolve_list);curl_slist_free_all(list);release_curl(h);return -1;}listen_headers=next;}
   struct curl_slist *next=curl_slist_append(listen_headers,"Mcp-Method: subscriptions/listen");if(!next){curl_slist_free_all(listen_headers);release_curl(get);curl_multi_cleanup(multi);curl_slist_free_all(remove_list);curl_slist_free_all(resolve_list);curl_slist_free_all(list);release_curl(h);return -1;}listen_headers=next;
   curl_easy_setopt(get,CURLOPT_HTTPHEADER,listen_headers);curl_easy_setopt(get,CURLOPT_POSTFIELDS,listener_body);curl_easy_setopt(get,CURLOPT_POSTFIELDSIZE_LARGE,(curl_off_t)listener_size);
  }else {curl_easy_setopt(get,CURLOPT_HTTPHEADER,list);curl_easy_setopt(get,CURLOPT_HTTPGET,1L);}
  curl_easy_setopt(get,CURLOPT_URL,url);if(resolve_list)curl_easy_setopt(get,CURLOPT_RESOLVE,resolve_list);curl_easy_setopt(get,CURLOPT_DNS_CACHE_TIMEOUT,0L);curl_easy_setopt(get,CURLOPT_FORBID_REUSE,1L);
  disable_ambient_proxy(get);
  set_http_protocols(get);curl_easy_setopt(get,CURLOPT_FOLLOWLOCATION,0L);curl_easy_setopt(get,CURLOPT_NOSIGNAL,1L);curl_easy_setopt(get,CURLOPT_CONNECTTIMEOUT_MS,(long)timeout);
  curl_easy_setopt(get,CURLOPT_WRITEFUNCTION,body_cb);curl_easy_setopt(get,CURLOPT_WRITEDATA,&g);curl_easy_setopt(get,CURLOPT_HEADERFUNCTION,header_cb);curl_easy_setopt(get,CURLOPT_HEADERDATA,&g);curl_easy_setopt(get,CURLOPT_NOPROGRESS,0L);curl_easy_setopt(get,CURLOPT_XFERINFOFUNCTION,progress_cb);curl_easy_setopt(get,CURLOPT_XFERINFODATA,&g);
  curl_multi_add_handle(multi,get);int main_added=listener_body?0:1;if(main_added)curl_multi_add_handle(multi,h);int running=0,done=0;
  while(!done){
   CURLMcode mr=curl_multi_perform(multi,&running);if(mr!=CURLM_OK){r=CURLE_RECV_ERROR;break;}
   int pending;CURLMsg *message;while((message=curl_multi_info_read(multi,&pending))){if(message->msg==CURLMSG_DONE&&message->easy_handle==h){r=message->data.result;done=1;}else if(message->msg==CURLMSG_DONE&&message->easy_handle==get&&listener_body&&!g.acknowledged){r=CURLE_RECV_ERROR;done=1;}}
   if(!main_added&&g.acknowledged){curl_multi_add_handle(multi,h);main_added=1;}
   if(done)break;if(g.stopped<0){r=CURLE_WRITE_ERROR;break;}if(cancel&&cancel(cancel_ctx)){r=CURLE_ABORTED_BY_CALLBACK;break;}
   if(now_ms()>=deadline){c.timedout=1;r=CURLE_OPERATION_TIMEDOUT;break;}
   curl_multi_poll(multi,NULL,0,20,NULL);
  }
  if(main_added)curl_multi_remove_handle(multi,h);curl_multi_remove_handle(multi,get);if(remove_list){curl_easy_setopt(get,CURLOPT_RESOLVE,remove_list);curl_easy_setopt(get,CURLOPT_RESOLVE,NULL);}curl_easy_cleanup(get);curl_slist_free_all(listen_headers);curl_multi_cleanup(multi);
 }else r=curl_easy_perform(h);
 long code=0;curl_easy_getinfo(h,CURLINFO_RESPONSE_CODE,&code);*status=(unsigned)code;if(remove_list){curl_easy_setopt(h,CURLOPT_RESOLVE,remove_list);curl_easy_setopt(h,CURLOPT_RESOLVE,NULL);}curl_slist_free_all(remove_list);curl_slist_free_all(resolve_list);curl_slist_free_all(list);curl_easy_cleanup(h);
 if(cancel&&cancel(cancel_ctx))return -3;if(c.stopped==1)return 0;if(r==CURLE_OPERATION_TIMEDOUT||c.timedout)return -2;return r==CURLE_OK?0:-1;
}

/* JSON Schema validation is provided by pinned Ajv in an isolated system
 * JavaScriptCore context. No Node runtime, host objects or network APIs. */
#include <JavaScriptCore/JavaScript.h>
#include <dlfcn.h>
static bool zw_schema_timeout(JSContextRef ctx,void *data){(void)ctx;(void)data;return true;}
typedef void (*zw_js_limit)(JSContextGroupRef,double,bool (*)(JSContextRef,void *),void *);
static pthread_once_t js_limit_once=PTHREAD_ONCE_INIT;
static zw_js_limit cached_js_limit=NULL;
static void init_js_limit(void){
    cached_js_limit=(zw_js_limit)dlsym(RTLD_DEFAULT,"JSContextGroupSetExecutionTimeLimit");
    if(!cached_js_limit)fprintf(stderr,"ZeroWork: JSContextGroupSetExecutionTimeLimit unavailable; JSON Schema validation timeout disabled\n");
}
void *zw_mcp_schema_create(const char *bundle) {
    JSGlobalContextRef ctx=JSGlobalContextCreate(NULL);
    if(!ctx)return NULL;
    JSStringRef script=JSStringCreateWithUTF8CString(bundle);
    JSValueRef exception=NULL;
    JSEvaluateScript(ctx,script,NULL,NULL,0,&exception);
    JSStringRelease(script);
    if(exception){JSGlobalContextRelease(ctx);return NULL;}
    return (void *)ctx;
}
void zw_mcp_schema_close(void *raw){if(raw)JSGlobalContextRelease((JSGlobalContextRef)raw);}
int zw_mcp_schema_validate(void *raw,const char *schema,const char *instance) {
    JSContextRef ctx=(JSContextRef)raw;
    JSStringRef key=JSStringCreateWithUTF8CString("zwMcpSchema");
    JSValueRef exception=NULL;
    JSValueRef fn=JSObjectGetProperty(ctx,JSContextGetGlobalObject(ctx),key,&exception);
    JSStringRelease(key);
    if(exception||!JSValueIsObject(ctx,fn))return -1;
    JSStringRef s=JSStringCreateWithUTF8CString(schema);
    JSStringRef v=instance?JSStringCreateWithUTF8CString(instance):NULL;
    JSValueRef args[2]={JSValueMakeString(ctx,s),v?JSValueMakeString(ctx,v):JSValueMakeNull(ctx)};
    pthread_once(&js_limit_once,init_js_limit);
    if(cached_js_limit){cached_js_limit(JSContextGetGroup(ctx),1.0,zw_schema_timeout,NULL);}
    JSValueRef result=JSObjectCallAsFunction(ctx,JSValueToObject(ctx,fn,NULL),NULL,2,args,&exception);
    JSStringRelease(s);if(v)JSStringRelease(v);
    if(exception||!result||!JSValueIsNumber(ctx,result))return -1;
    return (int)JSValueToNumber(ctx,result,NULL);
}

/* OAuth redirects are accepted only on an ephemeral IPv4 loopback socket. */
#include <sys/socket.h>
#include <netinet/in.h>
int zw_mcp_callback_start(unsigned *port) {
 int fd=socket(AF_INET,SOCK_STREAM,0);if(fd<0)return -1;
 fcntl(fd,F_SETFD,FD_CLOEXEC);fcntl(fd,F_SETFL,O_NONBLOCK);
 struct sockaddr_in a={0};a.sin_family=AF_INET;a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);a.sin_port=0;
 socklen_t n=sizeof a;if(bind(fd,(struct sockaddr*)&a,n)||listen(fd,4)||getsockname(fd,(struct sockaddr*)&a,&n)){close(fd);return -1;}
 *port=ntohs(a.sin_port);return fd;
}
void zw_mcp_callback_close(int fd){if(fd>=0)close(fd);}
int zw_mcp_callback_wait(int fd,char *target,size_t capacity,unsigned timeout,zw_cancel cancel,void *ctx){
 long long end=now_ms()+timeout;
 for(;;){if(cancel&&cancel(ctx))return -3;if(now_ms()>end)return -2;
  struct pollfd p={fd,POLLIN,0};if(poll(&p,1,20)<=0)continue;
  int c=accept(fd,NULL,NULL);if(c<0)continue;
  fcntl(c,F_SETNOSIGPIPE,1);fcntl(c,F_SETFL,O_NONBLOCK);
  char b[16384];size_t used=0;long long header_end=now_ms()+2000;
  while(used<sizeof b-1&&now_ms()<header_end){ssize_t k=read(c,b+used,sizeof b-1-used);if(k>0){used+=(size_t)k;b[used]=0;if(strstr(b,"\r\n\r\n"))break;}else if(k==0)break;else {struct pollfd q={c,POLLIN,0};poll(&q,1,20);}if(cancel&&cancel(ctx)){close(c);return -3;}}
  b[used]=0;char *space=used>4?strchr(b+4,' '):NULL;
  int ok=space&&!strncmp(b,"GET /callback?",14)&&(size_t)(space-b-4)<capacity;
  const char *reply=ok?"HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\nCache-Control: no-store\r\n\r\nAuthorization response received. Return to ZeroWork.":"HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\nInvalid callback";
  (void)write(c,reply,strlen(reply));close(c);
  if(ok){size_t len=(size_t)(space-b-4);memcpy(target,b+4,len);target[len]=0;return 0;}
 }
}

/* Modern subscriptions carry notifications only. A dedicated reader queues
 * bytes; Zig consumes them on the task worker, never from this thread. */
typedef struct {
 pthread_t thread;pthread_mutex_t lock;pthread_cond_t cond;_Atomic int stop;
 char *url,*body;char **headers;size_t count,size;unsigned timeout;int allow_private;
 unsigned char *bytes;size_t used,read_pos,capacity;int done;
 char content_type[128];
} zw_mcp_subscription;
static int subscription_cancel(void *raw,curl_off_t a,curl_off_t b,curl_off_t c,curl_off_t d){
 (void)a;(void)b;(void)c;(void)d;return atomic_load(&((zw_mcp_subscription*)raw)->stop);
}
static size_t subscription_body(char *b,size_t size,size_t count,void *raw){
 zw_mcp_subscription *s=raw;size_t n=size*count;
 if(strncasecmp(s->content_type,"text/event-stream",17))return 0;
 pthread_mutex_lock(&s->lock);
 size_t unread=s->used-s->read_pos;
 if(n>32U*1024U*1024U-unread){pthread_mutex_unlock(&s->lock);return 0;}
 if(s->read_pos>0&&s->used+n>s->capacity){memmove(s->bytes,s->bytes+s->read_pos,unread);s->used=unread;s->read_pos=0;}
 if(s->used+n>s->capacity){size_t cap=s->capacity?s->capacity:4096;while(cap<s->used+n)cap*=2;unsigned char *next=realloc(s->bytes,cap);if(!next){pthread_mutex_unlock(&s->lock);return 0;}s->bytes=next;s->capacity=cap;}
 memcpy(s->bytes+s->used,b,n);s->used+=n;pthread_cond_broadcast(&s->cond);pthread_mutex_unlock(&s->lock);return n;
}
static void *subscription_worker(void *raw){
 zw_mcp_subscription *s=raw;
 char resolve_entry[1024]={0};
 if(!resolve_and_check_endpoint(s->url,s->allow_private,resolve_entry,sizeof resolve_entry))goto done;
 pthread_once(&curl_once,init_curl);CURL *h=curl_easy_init();struct curl_slist *headers=NULL;struct curl_slist *resolve_list=NULL;
 if(resolve_entry[0]){resolve_list=curl_slist_append(NULL,resolve_entry);if(!resolve_list){if(h)curl_easy_cleanup(h);goto done;}}
 if(!h){if(resolve_list)curl_slist_free_all(resolve_list);goto done;}
 for(size_t i=0;i<s->count;i++){struct curl_slist *next=curl_slist_append(headers,s->headers[i]);if(!next)goto cleanup;headers=next;}
 {struct curl_slist *next=curl_slist_append(headers,"Mcp-Method: subscriptions/listen");if(!next)goto cleanup;headers=next;}
 char session[512]={0},challenge[8192]={0};long long deadline=now_ms()+86400000;web_ctx web={0};web.session=session;web.type=s->content_type;web.challenge=challenge;web.deadline=&deadline;
 curl_easy_setopt(h,CURLOPT_URL,s->url);if(resolve_list)curl_easy_setopt(h,CURLOPT_RESOLVE,resolve_list);curl_easy_setopt(h,CURLOPT_DNS_CACHE_TIMEOUT,0L);curl_easy_setopt(h,CURLOPT_HTTPHEADER,headers);curl_easy_setopt(h,CURLOPT_POSTFIELDS,s->body);curl_easy_setopt(h,CURLOPT_POSTFIELDSIZE_LARGE,(curl_off_t)s->size);
 disable_ambient_proxy(h);
 set_http_protocols(h);curl_easy_setopt(h,CURLOPT_FOLLOWLOCATION,0L);curl_easy_setopt(h,CURLOPT_NOSIGNAL,1L);curl_easy_setopt(h,CURLOPT_CONNECTTIMEOUT_MS,(long)s->timeout);
 curl_easy_setopt(h,CURLOPT_WRITEFUNCTION,subscription_body);curl_easy_setopt(h,CURLOPT_WRITEDATA,s);curl_easy_setopt(h,CURLOPT_HEADERFUNCTION,header_cb);curl_easy_setopt(h,CURLOPT_HEADERDATA,&web);
 curl_easy_setopt(h,CURLOPT_NOPROGRESS,0L);curl_easy_setopt(h,CURLOPT_XFERINFOFUNCTION,subscription_cancel);curl_easy_setopt(h,CURLOPT_XFERINFODATA,s);
 (void)curl_easy_perform(h);
 cleanup:curl_slist_free_all(resolve_list);curl_slist_free_all(headers);curl_easy_cleanup(h);
 done:pthread_mutex_lock(&s->lock);s->done=1;pthread_cond_broadcast(&s->cond);pthread_mutex_unlock(&s->lock);return NULL;
}
static void subscription_free(zw_mcp_subscription *s){
 if(!s)return;for(size_t i=0;i<s->count;i++){if(s->headers[i]){memset(s->headers[i],0,strlen(s->headers[i]));free(s->headers[i]);}}free(s->headers);free(s->url);if(s->body){memset(s->body,0,s->size);free(s->body);}if(s->bytes){memset(s->bytes,0,s->capacity);free(s->bytes);}pthread_cond_destroy(&s->cond);pthread_mutex_destroy(&s->lock);free(s);
}
void *zw_mcp_subscription_start(const char *url,int allow_private,const char *const *headers,size_t count,const unsigned char *body,size_t size,unsigned timeout){
 zw_mcp_subscription *s=calloc(1,sizeof(*s));if(!s)return NULL;pthread_mutex_init(&s->lock,NULL);pthread_cond_init(&s->cond,NULL);atomic_init(&s->stop,0);s->url=strdup(url);s->body=malloc(size+1);s->headers=count?calloc(count,sizeof(char*)):NULL;s->size=size;s->timeout=timeout;s->allow_private=allow_private;
 if(!s->url||!s->body||(count&&!s->headers)){subscription_free(s);return NULL;}memcpy(s->body,body,size);s->body[size]=0;
 for(size_t i=0;i<count;i++){if(!strncasecmp(headers[i],"Mcp-Method:",11)||!strncasecmp(headers[i],"Mcp-Name:",9)||!strncasecmp(headers[i],"Mcp-Param-",10))continue;char *value=strdup(headers[i]);if(!value){subscription_free(s);return NULL;}s->headers[s->count++]=value;}
 if(pthread_create(&s->thread,NULL,subscription_worker,s)){subscription_free(s);return NULL;}return s;
}
int zw_mcp_subscription_read(void *raw,unsigned char *out,size_t capacity,unsigned timeout,zw_cancel cancel,void *ctx){
 zw_mcp_subscription *s=raw;long long until=now_ms()+timeout;
 pthread_mutex_lock(&s->lock);
 for(;;){
  if(cancel&&cancel(ctx)){pthread_mutex_unlock(&s->lock);return -3;}
  size_t unread=s->used-s->read_pos;
  if(unread){size_t n=unread<capacity?unread:capacity;memcpy(out,s->bytes+s->read_pos,n);s->read_pos+=n;if(s->read_pos==s->used){s->read_pos=0;s->used=0;}pthread_mutex_unlock(&s->lock);return (int)n;}
  if(s->done){pthread_mutex_unlock(&s->lock);return -1;}
  long long rem=until-now_ms();
  if(rem<=0){pthread_mutex_unlock(&s->lock);return -2;}
  long long slice=rem<50?rem:50;
  struct timespec ts;clock_gettime(CLOCK_REALTIME,&ts);
  long long ns=(long long)ts.tv_nsec+slice*1000000LL;
  ts.tv_sec+=(time_t)(ns/1000000000LL);ts.tv_nsec=(long)(ns%1000000000LL);
  (void)pthread_cond_timedwait(&s->cond,&s->lock,&ts);
 }
}
void zw_mcp_subscription_close(void *raw){if(!raw)return;zw_mcp_subscription *s=raw;atomic_store(&s->stop,1);pthread_mutex_lock(&s->lock);pthread_cond_broadcast(&s->cond);pthread_mutex_unlock(&s->lock);pthread_join(s->thread,NULL);subscription_free(s);}
