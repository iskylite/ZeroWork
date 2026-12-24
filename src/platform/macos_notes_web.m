#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <WebKit/WebKit.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "macos_notes_web.h"

static NSString *const zw_notes_handler_name = @"zwNotes";
static NSString *const zw_notes_app_scheme = @"zw-note";
static NSString *const zw_notes_asset_scheme = @"zw-note-asset";

#if defined(ZW_WEB_SURFACE_HEADLESS)
static void *macos_get_metal_view(void *zenit_window) {
    (void)zenit_window;
    return NULL;
}
static int macos_set_embedded_input_view(void *view, int enabled, ZWWebHostKey host_key,
    ZWWebInputCallback focus_entered, ZWWebInputCallback left_press, void *input_context) {
    (void)view;
    (void)enabled;
    (void)host_key;
    (void)focus_entered;
    (void)left_press;
    (void)input_context;
    return 0;
}
#else
extern void *macos_get_metal_view(void *zenit_window);
extern int macos_set_embedded_input_view(void *view, int enabled, ZWWebHostKey host_key,
    ZWWebInputCallback focus_entered, ZWWebInputCallback left_press, void *input_context);
#endif

static BOOL zw_notes_point_in_rounded_rect(NSPoint point, ZWWebOcclusion occ) {
    NSRect rect = NSMakeRect(occ.x, occ.y, occ.w, occ.h);
    if (!NSPointInRect(point, rect)) return NO;
    CGFloat r = MIN((CGFloat)occ.radius, MIN(rect.size.width, rect.size.height) * 0.5);
    if (r <= 0.5) return YES;
    CGFloat dx = 0;
    CGFloat dy = 0;
    if (point.x < NSMinX(rect) + r) dx = (NSMinX(rect) + r) - point.x;
    else if (point.x > NSMaxX(rect) - r) dx = point.x - (NSMaxX(rect) - r);
    if (point.y < NSMinY(rect) + r) dy = (NSMinY(rect) + r) - point.y;
    else if (point.y > NSMaxY(rect) - r) dy = point.y - (NSMaxY(rect) - r);
    if (dx > 0 && dy > 0) return (dx * dx + dy * dy) <= (r * r);
    return YES;
}

@interface ZWNotesClipView : NSView
@property (nonatomic, strong) NSData *occlusionData;
@property (nonatomic) NSRect maskedBounds;
@property (nonatomic) CGFloat maskedRadius;
- (BOOL)applyOcclusionData:(NSData *)occlusionData cornerRadius:(CGFloat)cornerRadius;
@end

@implementation ZWNotesClipView {
    BOOL _hasVisibleArea;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _hasVisibleArea = YES;
    }
    return self;
}

- (BOOL)applyOcclusionData:(NSData *)occlusionData cornerRadius:(CGFloat)cornerRadius {
    NSUInteger count = occlusionData.length / sizeof(ZWWebOcclusion);
    CGFloat clampedRadius = MAX((CGFloat)0.0, MIN(cornerRadius, MIN(self.bounds.size.width, self.bounds.size.height) * 0.5));
    BOOL sameData = (count == 0 && self.occlusionData.length == 0) ||
        (self.occlusionData && [self.occlusionData isEqualToData:occlusionData]);
    if (sameData && NSEqualRects(self.maskedBounds, self.bounds) && fabs(self.maskedRadius - clampedRadius) < 0.05) {
        return _hasVisibleArea;
    }
    self.occlusionData = occlusionData;
    self.maskedBounds = self.bounds;
    self.maskedRadius = clampedRadius;

    if (NSIsEmptyRect(self.bounds)) {
        self.layer.mask = nil;
        _hasVisibleArea = NO;
        return NO;
    }
    if (count == 0 && clampedRadius <= 0.5) {
        self.layer.mask = nil;
        _hasVisibleArea = YES;
        return YES;
    }

    const ZWWebOcclusion *items = (const ZWWebOcclusion *)occlusionData.bytes;
    CGRect baseRect = NSRectToCGRect(self.bounds);
    CGPathRef visible = (clampedRadius > 0.5)
        ? CGPathCreateWithRoundedRect(baseRect, clampedRadius, clampedRadius, NULL)
        : CGPathCreateWithRect(baseRect, NULL);
    if (@available(macOS 13.0, *)) {
        for (NSUInteger i = 0; i < count; ++i) {
            CGRect r = CGRectMake(items[i].x, items[i].y, items[i].w, items[i].h);
            if (CGRectIsEmpty(r)) continue;
            CGFloat rad = MIN((CGFloat)items[i].radius, MIN(r.size.width, r.size.height) * 0.5);
            CGPathRef hole = (rad > 0.5)
                ? CGPathCreateWithRoundedRect(r, rad, rad, NULL)
                : CGPathCreateWithRect(r, NULL);
            CGPathRef next = CGPathCreateCopyBySubtractingPath(visible, hole, false);
            CGPathRelease(hole);
            CGPathRelease(visible);
            visible = next ? next : CGPathCreateMutable();
            if (CGPathIsEmpty(visible)) break;
        }
    }
    CAShapeLayer *mask = [CAShapeLayer layer];
    mask.frame = self.layer.bounds;
    mask.path = visible;
    _hasVisibleArea = !CGPathIsEmpty(visible);
    CGPathRelease(visible);
    self.layer.mask = mask;
    return _hasVisibleArea;
}

- (NSView *)hitTest:(NSPoint)point {
    NSPoint local = [self convertPoint:point fromView:self.superview];
    if (self.maskedRadius > 0.5) {
        ZWWebOcclusion selfBounds = {
            .x = (float)self.bounds.origin.x,
            .y = (float)self.bounds.origin.y,
            .w = (float)self.bounds.size.width,
            .h = (float)self.bounds.size.height,
            .radius = (float)self.maskedRadius,
        };
        if (!zw_notes_point_in_rounded_rect(local, selfBounds)) return nil;
    }
    NSUInteger count = self.occlusionData.length / sizeof(ZWWebOcclusion);
    const ZWWebOcclusion *items = (const ZWWebOcclusion *)self.occlusionData.bytes;
    for (NSUInteger i = 0; i < count; ++i) {
        if (zw_notes_point_in_rounded_rect(local, items[i])) return nil;
    }
    return [super hitTest:point];
}
@end

@class ZWNotesWebOwner;

@interface ZWNotesWKWebView : WKWebView
@property (nonatomic, weak) ZWNotesWebOwner *notesOwner;
@end

@interface ZWNotesScriptProxy : NSObject <WKScriptMessageHandler>
@property (nonatomic, weak) ZWNotesWebOwner *owner;
@end

@interface ZWNotesSchemeHandler : NSObject <WKURLSchemeHandler>
@property (nonatomic, weak) ZWNotesWebOwner *owner;
@property (nonatomic, strong) NSHashTable<id<WKURLSchemeTask>> *activeTasks;
@end

@interface ZWNotesWebOwner : NSObject <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, strong) ZWNotesClipView *clipView;
@property (nonatomic, strong) ZWNotesWKWebView *webView;
@property (nonatomic, strong) ZWNotesSchemeHandler *schemeHandler;
@property (nonatomic, strong) ZWNotesScriptProxy *scriptProxy;
@property (nonatomic, strong) NSData *indexHtml;
@property (nonatomic, strong) NSData *editorCss;
@property (nonatomic, strong) NSData *editorJs;
@property (nonatomic, strong) NSData *documentBodyData;
@property (nonatomic) uint64_t documentRevisionToken;
@property (nonatomic) ZWNotesWebMessageCallback messageCallback;
@property (nonatomic) void *messageContext;
@property (nonatomic) ZWNotesWebAssetReader assetReader;
@property (nonatomic) ZWNotesWebAssetFree assetFree;
@property (nonatomic) void *assetContext;
@property (nonatomic) ZWWebHostKey hostKeyCallback;
@property (nonatomic) void *hostKeyContext;
@property (nonatomic) ZWWebInputCallback focusEnteredCallback;
@property (nonatomic) ZWWebInputCallback focusExitedCallback;
@property (nonatomic) ZWWebInputCallback leftPressCallback;
@property (nonatomic) void *inputCallbackContext;
@property (nonatomic) BOOL hadNativeFocus;
@property (nonatomic) BOOL pageReady;
@property (nonatomic) BOOL closing;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingOutboundMessages;
@property (nonatomic, weak) NSWindow *observedWindow;
- (void)emitJsonDictionary:(NSDictionary *)dict;
- (void)deliverMessageBytes:(const uint8_t *)bytes length:(size_t)len;
- (void)flushPendingOutbound;
- (void)observeWindowNotifications:(NSWindow *)window;
- (void)reconcileFocusState:(BOOL)notify;
@end

@implementation ZWNotesWKWebView
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)willOpenMenu:(NSMenu *)menu withEvent:(NSEvent *)event {
    [super willOpenMenu:menu withEvent:event];
    for (NSInteger i = menu.numberOfItems - 1; i >= 0; --i) {
        NSMenuItem *item = [menu itemAtIndex:i];
        NSString *ident = item.identifier ?: @"";
        if ([ident containsString:@"Reload"] ||
            [ident containsString:@"GoBack"] ||
            [ident containsString:@"GoForward"] ||
            [ident containsString:@"OpenLinkInNewWindow"] ||
            [ident containsString:@"DownloadLinkedFile"]) {
            [menu removeItemAtIndex:i];
        }
    }
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSResponder *fr = self.window.firstResponder;
    BOOL focusedHere = [fr isKindOfClass:NSView.class] && [(NSView *)fr isDescendantOf:self];
    if (!focusedHere) return [super performKeyEquivalent:event];
    if ([super performKeyEquivalent:event]) return YES;

    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    BOOL cmdOnly = (mods == NSEventModifierFlagCommand);
    if (cmdOnly) {
        NSString *ch = event.charactersIgnoringModifiers.lowercaseString ?: @"";
        if ([ch isEqualToString:@"c"]) return [NSApp sendAction:@selector(copy:) to:nil from:self];
        if ([ch isEqualToString:@"v"]) return [NSApp sendAction:@selector(paste:) to:nil from:self];
        if ([ch isEqualToString:@"x"]) return [NSApp sendAction:@selector(cut:) to:nil from:self];
        if ([ch isEqualToString:@"a"]) return [NSApp sendAction:@selector(selectAll:) to:nil from:self];
    }
    return NO;
}
@end

@implementation ZWNotesScriptProxy
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    (void)userContentController;
    ZWNotesWebOwner *owner = self.owner;
    if (!owner || owner.closing) return;
    if (![message.name isEqualToString:zw_notes_handler_name]) return;

    id body = message.body;
    if ([body isKindOfClass:NSString.class]) {
        NSData *utf8 = [(NSString *)body dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length) {
            if ([body containsString:@"\"type\":\"ready\""]) {
                owner.pageReady = YES;
                [owner flushPendingOutbound];
            }
            [owner deliverMessageBytes:(const uint8_t *)utf8.bytes length:utf8.length];
        }
        return;
    }
    if ([body isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)body;
        if ([dict[@"type"] isKindOfClass:NSString.class] &&
            [(NSString *)dict[@"type"] isEqualToString:@"ready"]) {
            owner.pageReady = YES;
            [owner flushPendingOutbound];
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
        if (json.length) {
            [owner deliverMessageBytes:(const uint8_t *)json.bytes length:json.length];
        }
    }
}
@end

static void zw_notes_finish_response(ZWNotesSchemeHandler *handler, id<WKURLSchemeTask> task,
    NSInteger statusCode, NSString *contentType, NSDictionary<NSString *, NSString *> *extraHeaders, NSData *body) {
    if (![handler.activeTasks containsObject:task]) return;
    [handler.activeTasks removeObject:task];
    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionaryWithDictionary:@{
        @"Content-Type": contentType ?: @"application/octet-stream",
        @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)body.length],
        @"X-Content-Type-Options": @"nosniff",
    }];
    if (extraHeaders) [headers addEntriesFromDictionary:extraHeaders];
    NSURL *url = task.request.URL ?: [NSURL URLWithString:@"zw-note://app/"];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url
        statusCode:statusCode HTTPVersion:@"HTTP/1.1" headerFields:headers];
    [task didReceiveResponse:response];
    if (body.length) [task didReceiveData:body];
    [task didFinish];
}

@implementation ZWNotesSchemeHandler
- (instancetype)init {
    self = [super init];
    if (self) {
        _activeTasks = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    }
    return self;
}

- (void)webView:(WKWebView *)webView startURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    (void)webView;
    [self.activeTasks addObject:urlSchemeTask];
    ZWNotesWebOwner *owner = self.owner;
    NSURL *url = urlSchemeTask.request.URL;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if (!owner || owner.closing || !url) {
        zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
            @{@"Cache-Control": @"no-store"}, [NSData data]);
        return;
    }

    if ([scheme isEqualToString:zw_notes_app_scheme]) {
        NSString *host = url.host.lowercaseString ?: @"";
        NSString *path = url.path ?: @"";
        if (![host isEqualToString:@"app"]) {
            zw_notes_finish_response(self, urlSchemeTask, 403, @"text/plain; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, [NSData data]);
            return;
        }
        if ([path isEqualToString:@"/"] || [path isEqualToString:@"/index.html"]) {
            NSDictionary *csp = @{
                @"Cache-Control": @"no-store",
                @"Content-Security-Policy":
                    @"default-src 'none'; "
                    "script-src 'self'; "
                    "style-src 'self' 'unsafe-inline'; "
                    "img-src 'self' zw-note-asset: data: blob:; "
                    "font-src 'self' data:; "
                    "connect-src 'self'; "
                    "base-uri 'none'; "
                    "form-action 'none'",
            };
            zw_notes_finish_response(self, urlSchemeTask, 200, @"text/html; charset=utf-8",
                csp, owner.indexHtml ?: [NSData data]);
            return;
        }
        if ([path isEqualToString:@"/editor.css"]) {
            zw_notes_finish_response(self, urlSchemeTask, 200, @"text/css; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, owner.editorCss ?: [NSData data]);
            return;
        }
        if ([path isEqualToString:@"/editor.js"]) {
            zw_notes_finish_response(self, urlSchemeTask, 200, @"text/javascript; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, owner.editorJs ?: [NSData data]);
            return;
        }
        if ([path isEqualToString:@"/session/body.md"]) {
            zw_notes_finish_response(self, urlSchemeTask, 200, @"text/markdown; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, owner.documentBodyData ?: [NSData data]);
            return;
        }
        zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
            @{@"Cache-Control": @"no-store"}, [NSData data]);
        return;
    }

    if ([scheme isEqualToString:zw_notes_asset_scheme]) {
        NSString *libraryId = url.host ?: @"";
        NSString *rawPath = url.path ?: @"";
        while ([rawPath hasPrefix:@"/"]) rawPath = [rawPath substringFromIndex:1];
        if (!libraryId.length || !rawPath.length || !owner.assetReader) {
            zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, [NSData data]);
            return;
        }
        NSData *libUtf8 = [libraryId dataUsingEncoding:NSUTF8StringEncoding];
        NSData *pathUtf8 = [rawPath dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t *bytes = NULL;
        size_t len = 0;
        const char *mime = NULL;
        int ok = owner.assetReader(
            owner.assetContext,
            (const uint8_t *)libUtf8.bytes,
            libUtf8.length,
            (const uint8_t *)pathUtf8.bytes,
            pathUtf8.length,
            &bytes,
            &len,
            &mime
        );
        if (!ok || !bytes || !len) {
            if (bytes && owner.assetFree) owner.assetFree(owner.assetContext, bytes, len);
            zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, [NSData data]);
            return;
        }
        NSData *payload = [NSData dataWithBytes:bytes length:len];
        if (owner.assetFree) owner.assetFree(owner.assetContext, bytes, len);
        NSString *mimeStr = mime ? [NSString stringWithUTF8String:mime] : @"application/octet-stream";
        zw_notes_finish_response(self, urlSchemeTask, 200, mimeStr,
            @{@"Cache-Control": @"private, max-age=31536000, immutable"}, payload);
        return;
    }

    zw_notes_finish_response(self, urlSchemeTask, 403, @"text/plain; charset=utf-8",
        @{@"Cache-Control": @"no-store"}, [NSData data]);
}

- (void)webView:(WKWebView *)webView stopURLSchemeTask:(id<WKURLSchemeTask>)urlSchemeTask {
    (void)webView;
    [self.activeTasks removeObject:urlSchemeTask];
}
@end

@implementation ZWNotesWebOwner
- (void)dealloc {
    if (_observedWindow) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidResignKeyNotification object:_observedWindow];
    }
}

- (void)deliverMessageBytes:(const uint8_t *)bytes length:(size_t)len {
    if (self.closing || !self.messageCallback || !bytes || !len) return;
    self.messageCallback(self.messageContext, bytes, len);
}

- (void)emitJsonDictionary:(NSDictionary *)dict {
    if (self.closing || !self.messageCallback || !dict) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
    if (json.length) {
        self.messageCallback(self.messageContext, (const uint8_t *)json.bytes, json.length);
    }
}

- (void)dispatchJsonToPage:(NSString *)jsonString {
    if (self.closing || !self.webView || !jsonString.length) return;
    [self.webView callAsyncJavaScript:@"if (window.__zwNotesDispatch) window.__zwNotesDispatch(payload);"
                            arguments:@{@"payload": jsonString}
                              inFrame:nil
                       inContentWorld:WKContentWorld.pageWorld
                    completionHandler:nil];
}

- (void)flushPendingOutbound {
    if (!self.pageReady || !self.pendingOutboundMessages.count) return;
    NSArray<NSString *> *queued = [self.pendingOutboundMessages copy];
    [self.pendingOutboundMessages removeAllObjects];
    for (NSString *msg in queued) {
        [self dispatchJsonToPage:msg];
    }
}

- (void)observeWindowNotifications:(NSWindow *)window {
    if (self.observedWindow == window) return;
    if (self.observedWindow) {
        [NSNotificationCenter.defaultCenter removeObserver:self
            name:NSWindowDidResignKeyNotification object:self.observedWindow];
    }
    self.observedWindow = window;
    if (window) {
        [NSNotificationCenter.defaultCenter addObserver:self
            selector:@selector(windowDidResignKey:)
            name:NSWindowDidResignKeyNotification object:window];
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (self.closing) return;
    if (self.hadNativeFocus) {
        self.hadNativeFocus = NO;
        if (self.focusExitedCallback) {
            self.focusExitedCallback(self.inputCallbackContext);
        }
    }
}

- (void)reconcileFocusState:(BOOL)notify {
    NSWindow *window = self.clipView.window;
    NSResponder *fr = window.firstResponder;
    BOOL focusedNow = window && !self.clipView.hidden &&
        [fr isKindOfClass:NSView.class] &&
        [(NSView *)fr isDescendantOf:self.clipView];
    if (focusedNow == self.hadNativeFocus) return;
    self.hadNativeFocus = focusedNow;
    if (!notify || self.closing) return;
    if (focusedNow) {
        if (self.focusEnteredCallback) self.focusEnteredCallback(self.inputCallbackContext);
    } else {
        if (self.focusExitedCallback) self.focusExitedCallback(self.inputCallbackContext);
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSURL *url = navigationAction.request.URL;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if ([scheme isEqualToString:zw_notes_app_scheme]) {
        BOOL allowed = [url.host.lowercaseString isEqualToString:@"app"] &&
            ([url.path isEqualToString:@"/index.html"] || [url.path isEqualToString:@"/"]);
        decisionHandler(allowed ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
        return;
    }
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"mailto"]) {
        NSString *abs = url.absoluteString;
        if (abs.length) {
            [self emitJsonDictionary:@{@"type": @"open_external_url", @"url": abs}];
        }
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
    forNavigationAction:(WKNavigationAction *)navigationAction windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)webView;
    (void)configuration;
    (void)windowFeatures;
    NSURL *url = navigationAction.request.URL;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"mailto"]) {
        NSString *abs = url.absoluteString;
        if (abs.length) {
            [self emitJsonDictionary:@{@"type": @"open_external_url", @"url": abs}];
        }
    }
    return nil;
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (self.closing) return;
    self.pageReady = NO;
    NSURL *boot = [NSURL URLWithString:@"zw-note://app/index.html"];
    if (boot) [webView loadRequest:[NSURLRequest requestWithURL:boot]];
}

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completionHandler {
    (void)webView; (void)message; (void)frame;
    completionHandler();
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))completionHandler {
    (void)webView; (void)message; (void)frame;
    completionHandler(NO);
}

- (void)webView:(WKWebView *)webView runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
    defaultText:(NSString *)defaultText initiatedByFrame:(WKFrameInfo *)frame
    completionHandler:(void (^)(NSString *))completionHandler {
    (void)webView; (void)prompt; (void)defaultText; (void)frame;
    completionHandler(nil);
}

- (void)webView:(WKWebView *)webView runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))completionHandler {
    (void)webView; (void)parameters; (void)frame;
    completionHandler(nil);
}
@end

static NSRect zw_notes_view_rect(NSView *view, ZWWebRect logical) {
    NSRect bounds = view.bounds;
    return NSMakeRect(
        NSMinX(bounds) + logical.x,
        NSMaxY(bounds) - logical.y - logical.h,
        logical.w,
        logical.h
    );
}

ZWNotesWebSurface *zw_notes_web_create(
    const ZWNotesWebBundle *bundle,
    ZWNotesWebMessageCallback on_message,
    void *message_context,
    ZWNotesWebAssetReader asset_reader,
    ZWNotesWebAssetFree asset_free,
    void *asset_context
) {
    if (!NSThread.isMainThread || !bundle || !bundle->index_html || !bundle->index_html_len) return NULL;
    @autoreleasepool {
        ZWNotesWebOwner *owner = [[ZWNotesWebOwner alloc] init];
        owner.indexHtml = [NSData dataWithBytes:bundle->index_html length:bundle->index_html_len];
        owner.editorCss = (bundle->editor_css && bundle->editor_css_len)
            ? [NSData dataWithBytes:bundle->editor_css length:bundle->editor_css_len]
            : [NSData data];
        owner.editorJs = (bundle->editor_js && bundle->editor_js_len)
            ? [NSData dataWithBytes:bundle->editor_js length:bundle->editor_js_len]
            : [NSData data];
        owner.documentBodyData = [NSData data];
        owner.messageCallback = on_message;
        owner.messageContext = message_context;
        owner.assetReader = asset_reader;
        owner.assetFree = asset_free;
        owner.assetContext = asset_context;
        owner.pendingOutboundMessages = [NSMutableArray array];

        owner.clipView = [[ZWNotesClipView alloc] initWithFrame:NSMakeRect(0, 0, 640, 480)];
        owner.clipView.wantsLayer = YES;
        owner.clipView.layer.masksToBounds = YES;
        owner.clipView.hidden = YES;

        WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
        config.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
        if ([config.preferences respondsToSelector:@selector(setTabFocusesLinks:)]) {
            config.preferences.tabFocusesLinks = NO;
        }

        ZWNotesSchemeHandler *schemeHandler = [[ZWNotesSchemeHandler alloc] init];
        schemeHandler.owner = owner;
        owner.schemeHandler = schemeHandler;
        [config setURLSchemeHandler:schemeHandler forURLScheme:zw_notes_app_scheme];
        [config setURLSchemeHandler:schemeHandler forURLScheme:zw_notes_asset_scheme];

        WKUserContentController *ucc = [[WKUserContentController alloc] init];
        ZWNotesScriptProxy *scriptProxy = [[ZWNotesScriptProxy alloc] init];
        scriptProxy.owner = owner;
        owner.scriptProxy = scriptProxy;
        [ucc addScriptMessageHandler:scriptProxy name:zw_notes_handler_name];
        config.userContentController = ucc;

        ZWNotesWKWebView *webView = [[ZWNotesWKWebView alloc] initWithFrame:owner.clipView.bounds configuration:config];
        webView.notesOwner = owner;
        webView.navigationDelegate = owner;
        webView.UIDelegate = owner;
        webView.allowsMagnification = NO;
        webView.allowsBackForwardNavigationGestures = NO;
        @try {
            [webView setValue:@NO forKey:@"drawsBackground"];
        } @catch (NSException *exception) {
            (void)exception;
        }
        if (@available(macOS 12.0, *)) {
            webView.underPageBackgroundColor = NSColor.clearColor;
        }
        owner.webView = webView;
        [owner.clipView addSubview:webView];

        NSURL *boot = [NSURL URLWithString:@"zw-note://app/index.html"];
        if (boot) [webView loadRequest:[NSURLRequest requestWithURL:boot]];

        return (__bridge_retained ZWNotesWebSurface *)owner;
    }
}

void zw_notes_web_destroy(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge_transfer ZWNotesWebOwner *)surface;
        owner.closing = YES;
        owner.messageCallback = NULL;
        owner.hostKeyCallback = NULL;
        owner.hostKeyContext = NULL;
        owner.focusEnteredCallback = NULL;
        owner.focusExitedCallback = NULL;
        owner.leftPressCallback = NULL;
        owner.inputCallbackContext = NULL;
        [owner observeWindowNotifications:nil];
        zw_notes_web_detach(surface);
        [owner.schemeHandler.activeTasks removeAllObjects];
        [owner.webView.configuration.userContentController removeScriptMessageHandlerForName:zw_notes_handler_name];
        owner.webView.navigationDelegate = nil;
        owner.webView.UIDelegate = nil;
        [owner.webView stopLoading];
        [owner.webView removeFromSuperview];
        owner.webView = nil;
        owner.clipView = nil;
    }
}

int zw_notes_web_set_inspectable(ZWNotesWebSurface *surface, int enabled) {
    if (!NSThread.isMainThread || !surface) return 0;
    if (@available(macOS 13.3, *)) {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        if (!owner.webView) return 0;
        owner.webView.inspectable = (enabled != 0);
        return 1;
    }
    return 0;
}

int zw_notes_web_set_document_body(
    ZWNotesWebSurface *surface,
    const uint8_t *bytes,
    size_t len,
    uint64_t revision_token
) {
    if (!NSThread.isMainThread || !surface || (!bytes && len > 0)) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        owner.documentBodyData = (bytes && len)
            ? [NSData dataWithBytes:bytes length:len]
            : [NSData data];
        owner.documentRevisionToken = revision_token;
        return 1;
    }
}

int zw_notes_web_post_json(
    ZWNotesWebSurface *surface,
    const uint8_t *json_bytes,
    size_t json_len
) {
    if (!NSThread.isMainThread || !surface || !json_bytes || !json_len) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        if (owner.closing || !owner.webView) return 0;
        NSString *jsonString = [[NSString alloc] initWithBytes:json_bytes length:json_len encoding:NSUTF8StringEncoding];
        if (!jsonString.length) return 0;
        if (!owner.pageReady) {
            if (owner.pendingOutboundMessages.count >= 64) {
                [owner.pendingOutboundMessages removeObjectAtIndex:0];
            }
            [owner.pendingOutboundMessages addObject:jsonString];
            return 1;
        }
        [owner dispatchJsonToPage:jsonString];
        return 1;
    }
}

static int zw_notes_embedded_host_key(void *context, uint16_t keycode, uint32_t modifiers) {
    if (!context) return 0;
    ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)context;
    if (owner.closing || !owner.hostKeyCallback) return 0;
    return owner.hostKeyCallback(owner.hostKeyContext, keycode, modifiers);
}

static void zw_notes_embedded_focus_entered(void *context) {
    if (!context) return;
    ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)context;
    if (owner.closing) return;
    owner.hadNativeFocus = YES;
    if (owner.focusEnteredCallback) {
        owner.focusEnteredCallback(owner.inputCallbackContext);
    }
}

static void zw_notes_embedded_left_press(void *context) {
    if (!context) return;
    ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)context;
    if (owner.closing) return;
    if (owner.leftPressCallback) {
        owner.leftPressCallback(owner.inputCallbackContext);
    }
}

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
    ZWWebHostKey host_key,
    void *host_key_context,
    ZWWebInputCallback focus_entered,
    ZWWebInputCallback focus_exited,
    ZWWebInputCallback left_press,
    void *input_context
) {
    if (!NSThread.isMainThread || !surface || !zenit_window) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        ZWNotesClipView *container = owner.clipView;
        NSView *parent = (__bridge NSView *)macos_get_metal_view(zenit_window);
        if (!parent.window || (container.superview && container.superview != parent)) return 0;

        owner.hostKeyCallback = host_key;
        owner.hostKeyContext = host_key_context;
        owner.focusEnteredCallback = focus_entered;
        owner.focusExitedCallback = focus_exited;
        owner.leftPressCallback = left_press;
        owner.inputCallbackContext = input_context;
        [owner observeWindowNotifications:parent.window];

        NSRect document = zw_notes_view_rect(parent, slot);
        NSRect clipped = NSIntersectionRect(NSIntersectionRect(document, zw_notes_view_rect(parent, clip)), parent.bounds);
        if (!owner.webView || !visible || NSIsEmptyRect(clipped)) {
            if (container.superview) {
                macos_set_embedded_input_view((__bridge void *)container, 0, NULL, NULL, NULL, NULL);
            }
            container.hidden = YES;
            [owner reconcileFocusState:YES];
            return 1;
        }

        [CATransaction begin];
        [CATransaction setDisableActions:YES];

        if (!container.superview) {
            [parent addSubview:container positioned:NSWindowAbove relativeTo:nil];
        } else if (parent.subviews.lastObject != container) {
            [container removeFromSuperview];
            [parent addSubview:container positioned:NSWindowAbove relativeTo:nil];
        }
        if (!NSEqualRects(container.frame, clipped)) container.frame = clipped;
        NSRect webFrame = [container convertRect:document fromView:parent];
        if (!NSEqualRects(owner.webView.frame, webFrame)) owner.webView.frame = webFrame;

        NSMutableData *coverData = [NSMutableData dataWithCapacity:occlusion_count * sizeof(ZWWebOcclusion)];
        for (size_t i = 0; i < occlusion_count; ++i) {
            NSRect rawCover = zw_notes_view_rect(parent, (ZWWebRect){
                occlusions[i].x, occlusions[i].y, occlusions[i].w, occlusions[i].h
            });
            NSRect cover = NSIntersectionRect(clipped, rawCover);
            if (NSIsEmptyRect(cover)) continue;
            NSRect local = [container convertRect:cover fromView:parent];
            ZWWebOcclusion item = {
                .x = (float)local.origin.x,
                .y = (float)local.origin.y,
                .w = (float)local.size.width,
                .h = (float)local.size.height,
                .radius = occlusions[i].radius,
            };
            [coverData appendBytes:&item length:sizeof(item)];
        }
        BOOL exposed = [container applyOcclusionData:coverData cornerRadius:(CGFloat)motion.corner_radius];

        if (motion.active) {
            CGFloat s = MAX((CGFloat)0.01, (CGFloat)motion.scale);
            CGFloat ax = NSMinX(parent.bounds) + (CGFloat)motion.anchor_center_x;
            CGFloat ay = NSMaxY(parent.bounds) - (CGFloat)motion.anchor_center_y;
            CGFloat rcx = NSMidX(clipped);
            CGFloat rcy = NSMidY(clipped);
            CGFloat dx = (CGFloat)motion.translate_x + (rcx - ax) * (s - 1.0);
            CGFloat dy = (rcy - ay) * (s - 1.0);
            CATransform3D transform = CATransform3DConcat(
                CATransform3DMakeScale(s, s, 1.0),
                CATransform3DMakeTranslation(dx, dy, 0.0)
            );
            container.layer.transform = transform;
            container.layer.opacity = MAX(0.0f, MIN(1.0f, motion.opacity));
        } else {
            if (!CATransform3DIsIdentity(container.layer.transform)) {
                container.layer.transform = CATransform3DIdentity;
            }
            if (container.layer.opacity != 1.0f) {
                container.layer.opacity = 1.0f;
            }
        }
        container.hidden = !exposed;
        [CATransaction commit];

        int wantInput = (exposed && input_enabled != 0) ? 1 : 0;
        if (!macos_set_embedded_input_view(
            (__bridge void *)container,
            wantInput,
            zw_notes_embedded_host_key,
            zw_notes_embedded_focus_entered,
            zw_notes_embedded_left_press,
            (__bridge void *)owner
        )) {
            [owner reconcileFocusState:YES];
            return 0;
        }
        [owner reconcileFocusState:YES];
        return 1;
    }
}

int zw_notes_web_attach_to_view(
    ZWNotesWebSurface *surface,
    void *parent_nsview,
    ZWWebRect slot,
    const ZWWebOcclusion *occlusions,
    size_t occlusion_count
) {
    if (!NSThread.isMainThread || !surface || !parent_nsview) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        NSView *parent = (__bridge NSView *)parent_nsview;
        ZWNotesClipView *container = owner.clipView;
        if (!owner.webView) return 0;
        NSRect document = zw_notes_view_rect(parent, slot);
        if (container.superview != parent) {
            [container removeFromSuperview];
            [parent addSubview:container];
        }
        container.frame = document;
        owner.webView.frame = container.bounds;
        NSMutableData *coverData = [NSMutableData dataWithCapacity:occlusion_count * sizeof(ZWWebOcclusion)];
        for (size_t i = 0; i < occlusion_count; ++i) {
            NSRect rawCover = zw_notes_view_rect(parent, (ZWWebRect){
                occlusions[i].x, occlusions[i].y, occlusions[i].w, occlusions[i].h
            });
            NSRect cover = NSIntersectionRect(document, rawCover);
            if (NSIsEmptyRect(cover)) continue;
            NSRect local = [container convertRect:cover fromView:parent];
            ZWWebOcclusion item = {
                .x = (float)local.origin.x,
                .y = (float)local.origin.y,
                .w = (float)local.size.width,
                .h = (float)local.size.height,
                .radius = occlusions[i].radius,
            };
            [coverData appendBytes:&item length:sizeof(item)];
        }
        BOOL exposed = [container applyOcclusionData:coverData cornerRadius:0.0];
        container.hidden = !exposed;
        return 1;
    }
}

void zw_notes_web_detach(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        if (owner.clipView.superview) {
            macos_set_embedded_input_view((__bridge void *)owner.clipView, 0, NULL, NULL, NULL, NULL);
        }
        owner.clipView.hidden = YES;
        [owner reconcileFocusState:YES];
        [owner observeWindowNotifications:nil];
        [owner.clipView removeFromSuperview];
    }
}

int zw_notes_web_focus(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        NSWindow *window = owner.clipView.window;
        if (owner.closing || !window || owner.clipView.hidden || !owner.webView) return 0;
        BOOL ok = [window makeFirstResponder:owner.webView];
        [owner reconcileFocusState:NO];
        [owner.webView callAsyncJavaScript:@"if (window.__zwNotesFocusEditor) window.__zwNotesFocusEditor();"
                                 arguments:@{}
                                   inFrame:nil
                            inContentWorld:WKContentWorld.pageWorld
                         completionHandler:nil];
        return ok ? 1 : 0;
    }
}

void zw_notes_web_release_focus(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        NSView *container = owner.clipView;
        NSWindow *window = container.window;
        NSResponder *responder = window.firstResponder;
        if ([responder isKindOfClass:NSView.class] && [(NSView *)responder isDescendantOf:container]) {
            [window makeFirstResponder:container.superview];
        }
        [owner reconcileFocusState:YES];
    }
}

int zw_notes_web_has_focus(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        NSView *container = owner.clipView;
        NSWindow *window = container.window;
        NSResponder *responder = window.firstResponder;
        return (window && !container.hidden &&
            [responder isKindOfClass:NSView.class] &&
            [(NSView *)responder isDescendantOf:container]) ? 1 : 0;
    }
}

void *zw_notes_web_clip_view(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return NULL;
    ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
    return (__bridge void *)owner.clipView;
}

int zw_notes_web_open_external_url(const uint8_t *url_bytes, size_t url_len) {
#if defined(ZW_WEB_SURFACE_HEADLESS)
    (void)url_bytes;
    (void)url_len;
    return 0;
#else
    if (!NSThread.isMainThread || !url_bytes || !url_len || url_len > 8192) return 0;
    @autoreleasepool {
        NSString *raw = [[NSString alloc] initWithBytes:url_bytes length:url_len encoding:NSUTF8StringEncoding];
        if (!raw.length) return 0;
        NSURL *url = [NSURL URLWithString:raw];
        NSString *scheme = url.scheme.lowercaseString ?: @"";
        if (![scheme isEqualToString:@"http"] &&
            ![scheme isEqualToString:@"https"] &&
            ![scheme isEqualToString:@"mailto"]) {
            return 0;
        }
        return [NSWorkspace.sharedWorkspace openURL:url] ? 1 : 0;
    }
#endif
}
