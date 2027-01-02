#ifndef ZW_MACOS_NOTES_WEB_H
#define ZW_MACOS_NOTES_WEB_H

#include <stddef.h>
#include <stdint.h>
#include "macos_web_surface.h"

typedef struct ZWNotesWebSurface ZWNotesWebSurface;

typedef struct {
    const uint8_t *index_html;
    size_t index_html_len;
    const uint8_t *editor_css;
    size_t editor_css_len;
    const uint8_t *editor_js;
    size_t editor_js_len;
} ZWNotesWebBundle;

typedef struct {
    float opacity;
    float translate_x;
    float scale;
    float anchor_center_x;
    float anchor_center_y;
    float corner_radius;
    int active;
} ZWNotesWebMotion;

typedef void (*ZWNotesWebMessageCallback)(
    void *context,
    const uint8_t *json_bytes,
    size_t json_len
);

// Returns 1 on success and populates *out_bytes, *out_len, and *out_mime
// ("image/png" or "image/jpeg"). Returns 0 if the asset is missing or rejected.
typedef int (*ZWNotesWebAssetReader)(
    void *context,
    const uint8_t *library_id,
    size_t library_id_len,
    const uint8_t *relative_path,
    size_t relative_path_len,
    uint8_t **out_bytes,
    size_t *out_len,
    const char **out_mime
);

typedef void (*ZWNotesWebAssetFree)(
    void *context,
    uint8_t *bytes,
    size_t len
);

// Main-thread only lifecycle & bridge controls.
ZWNotesWebSurface *zw_notes_web_create(
    const ZWNotesWebBundle *bundle,
    ZWNotesWebMessageCallback on_message,
    void *message_context,
    ZWNotesWebAssetReader asset_reader,
    ZWNotesWebAssetFree asset_free,
    void *asset_context
);

void zw_notes_web_destroy(ZWNotesWebSurface *surface);

int zw_notes_web_set_inspectable(ZWNotesWebSurface *surface, int enabled);
void zw_notes_web_set_background(ZWNotesWebSurface *surface, float r, float g, float b, float a);
void zw_notes_web_set_scrim(ZWNotesWebSurface *surface, float r, float g, float b, float a);

// Updates the raw UTF-8 Markdown payload served at
// `zw-note://app/session/body.md?rev=<revision_token>`.
int zw_notes_web_set_document_body(
    ZWNotesWebSurface *surface,
    const uint8_t *bytes,
    size_t len,
    uint64_t revision_token
);

// Dispatches a UTF-8 JSON command object to `window.__zwNotesDispatch(payload)`.
int zw_notes_web_post_json(
    ZWNotesWebSurface *surface,
    const uint8_t *json_bytes,
    size_t json_len
);

int zw_notes_web_sync(
    ZWNotesWebSurface *surface,
    void *zenit_window,
    ZWWebRect slot,
    ZWWebRect clip,
    const ZWWebOcclusion *occlusions,
    size_t occlusion_count,
    ZWNotesWebMotion motion,
    int visible,
    int input_enabled,
    int bring_to_front,
    ZWWebHostKey host_key,
    void *host_key_context,
    ZWWebInputCallback focus_entered,
    ZWWebInputCallback focus_exited,
    ZWWebInputCallback left_press,
    void *input_context
);

// Synchronously asks the page for any pending unsent draft mutation before
// tab switch, window close, lock, export, or image import.
int zw_notes_web_flush_sync(ZWNotesWebSurface *surface, uint32_t timeout_ms);

// Standalone NSView host mount helper used by native WebKit integration tests.
int zw_notes_web_attach_to_view(
    ZWNotesWebSurface *surface,
    void *parent_nsview,
    ZWWebRect slot,
    const ZWWebOcclusion *occlusions,
    size_t occlusion_count
);

// Standalone NSPanel host mount helper for the Global Quick Scratchpad.
// Uses AppKit autoresizing and skips Zenit's embedded Metal input bridge.
int zw_notes_web_attach_to_panel(
    ZWNotesWebSurface *surface,
    void *parent_nsview,
    ZWWebRect slot
);

void zw_notes_web_hide(ZWNotesWebSurface *surface);
void zw_notes_web_detach(ZWNotesWebSurface *surface);
int zw_notes_web_focus(ZWNotesWebSurface *surface);
void zw_notes_web_release_focus(ZWNotesWebSurface *surface);
int zw_notes_web_has_focus(ZWNotesWebSurface *surface);
void *zw_notes_web_clip_view(ZWNotesWebSurface *surface);
int zw_notes_web_open_external_url(const uint8_t *url_bytes, size_t url_len);
int zw_notes_web_save_text_file(
    ZWNotesWebSurface *surface,
    const uint8_t *content_bytes,
    size_t content_len,
    const uint8_t *suggested_name_bytes,
    size_t suggested_name_len
);

#endif
