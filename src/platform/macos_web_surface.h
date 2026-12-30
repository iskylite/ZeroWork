#ifndef ZW_MACOS_WEB_SURFACE_H
#define ZW_MACOS_WEB_SURFACE_H

#include <stddef.h>
#include <stdint.h>

typedef struct ZWWebSurface ZWWebSurface;
typedef int (*ZWWebHostKey)(void *context, uint16_t keycode, uint32_t modifiers);
typedef void (*ZWWebInputCallback)(void *context);
typedef void (*ZWWebSurfaceChanged)(void);

typedef struct {
    float x, y, w, h;
} ZWWebRect;

typedef struct {
    float x, y, w, h, radius;
} ZWWebOcclusion;

typedef struct {
    double progress;
    uint64_t navigation_id;
    uint64_t url_revision;
    int can_go_back;
    int can_go_forward;
    int loading;
    int displayed;
    int failed;
    int ready;
    int committed;
    int committed_get;
    int tls_failed;
} ZWWebSurfaceState;

enum ZWWebRequestKind {
    ZWWebRequestAlert = 1,
    ZWWebRequestConfirm,
    ZWWebRequestPrompt,
    ZWWebRequestHTTPAuth,
    ZWWebRequestNotice,
    ZWWebRequestServerTrust,
};

typedef struct {
    uint64_t token;
    uint64_t navigation_id;
    int kind;
    char *origin;
    char *message;
    char *default_text;
    char *realm;
} ZWWebRequest;

typedef struct { const uint8_t *data; size_t length; } ZWWebCertificate;
// The certificate data and hostname are borrowed until the request is retired.
size_t zw_web_surface_tls_peer(ZWWebSurface *surface, uint64_t token, const char **host,
    uint16_t *port, ZWWebCertificate *certificates, size_t capacity);
int zw_web_surface_set_tls_review(ZWWebSurface *surface, int enabled);

// All calls, including destruction, are confined to the AppKit main thread.
int zw_web_surface_supports_proxy(void);
int zw_web_surface_supports_inspection(void);
int zw_web_surface_set_inspectable(ZWWebSurface *surface, int enabled);
int zw_web_surface_supports_native_console(void);
int zw_web_surface_open_native_console(ZWWebSurface *surface);
ZWWebSurface *zw_web_surface_create(void);
ZWWebSurface *zw_web_surface_create_proxied(uint16_t port, const uint8_t *username,
    size_t username_len, const uint8_t *password, size_t password_len);
void zw_web_surface_destroy(ZWWebSurface *surface);
void zw_web_surface_set_change_callback(ZWWebSurface *surface, ZWWebSurfaceChanged callback);
int zw_web_surface_sync(ZWWebSurface *surface, void *zenit_window, ZWWebRect slot,
    ZWWebRect clip, const ZWWebOcclusion *occlusions, size_t occlusion_count, int visible, ZWWebHostKey host_key,
    ZWWebInputCallback focus_entered, ZWWebInputCallback left_press, void *input_context);
void zw_web_surface_set_input_yielded(ZWWebSurface *surface, int yielded);
void zw_web_surface_detach(ZWWebSurface *surface);
void zw_web_surface_release_focus(ZWWebSurface *surface);
int zw_web_surface_navigate(ZWWebSurface *surface, const uint8_t *url, size_t len);
int zw_web_surface_go_back(ZWWebSurface *surface);
int zw_web_surface_go_forward(ZWWebSurface *surface);
int zw_web_surface_reload(ZWWebSurface *surface);
void zw_web_surface_stop(ZWWebSurface *surface);
// Requests are bounded, expire after two minutes, and are cancelled by a new
// main-frame navigation, stop, or destruction. Tokens never repeat.
// Returns 1 for a copied request, 0 when empty, -1 on allocation failure.
int zw_web_surface_copy_request(ZWWebSurface *surface, ZWWebRequest *request);
void zw_web_request_dispose(ZWWebRequest *request);
int zw_web_surface_request_pending(ZWWebSurface *surface, uint64_t token);
// Accepted prompt with zero value_len is an empty string; rejected is null.
// HTTP auth uses value as username and secret as password, with no persistence.
// Returns 1 only when the still-pending token was consumed exactly once.
int zw_web_surface_reply_request(ZWWebSurface *surface, uint64_t token, int accepted,
    const uint8_t *value, size_t value_len, const uint8_t *secret, size_t secret_len);
void zw_web_surface_cancel_requests(ZWWebSurface *surface);
ZWWebSurfaceState zw_web_surface_state(ZWWebSurface *surface);
// The caller frees these UTF-8 copies with free(). NULL means unavailable.
char *zw_web_surface_copy_url(ZWWebSurface *surface);
char *zw_web_surface_copy_title(ZWWebSurface *surface);

// Native child windows created through WebKit's createWebView callback. The
// parent surface owns them; indices are positional and compact after close.
// All calls are main-thread only. Titles are UTF-8 copies freed with free().
size_t zw_web_surface_popup_count(ZWWebSurface *surface);
int zw_web_surface_focus_popup(ZWWebSurface *surface, size_t index);
char *zw_web_surface_copy_popup_title(ZWWebSurface *surface, size_t index);
// Permanently stop accepting popups on this surface generation and close its
// current children synchronously. A fresh surface restores admission.
void zw_web_surface_close_popups(ZWWebSurface *surface);
// The label is the popup badge text, e.g. "关联自: BMC 控制台 · SSH 代理".
int zw_web_surface_set_popup_context(ZWWebSurface *surface, const uint8_t *label, size_t label_len);

// In-session multi-tab WKWebView pool sharing one non-persistent data store and proxy.
int zw_web_surface_set_tab_mode(ZWWebSurface *surface, int enabled);
size_t zw_web_surface_tab_count(ZWWebSurface *surface);
size_t zw_web_surface_active_tab(ZWWebSurface *surface);
int zw_web_surface_new_tab(ZWWebSurface *surface, const uint8_t *url, size_t len);
int zw_web_surface_select_tab(ZWWebSurface *surface, size_t index);
int zw_web_surface_close_tab(ZWWebSurface *surface, size_t index);
char *zw_web_surface_copy_tab_title(ZWWebSurface *surface, size_t index);
char *zw_web_surface_copy_tab_url(ZWWebSurface *surface, size_t index);
int zw_web_surface_tab_loading(ZWWebSurface *surface, size_t index);
void zw_web_surface_set_hibernation_enabled(ZWWebSurface *surface, int enabled);
void zw_web_surface_maybe_hibernate(ZWWebSurface *surface);

#endif
