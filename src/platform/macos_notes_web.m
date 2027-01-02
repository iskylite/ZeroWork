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
@property (nonatomic) int zwZRank;
@property (nonatomic) BOOL zwInputEnabled;
- (BOOL)applyOcclusionData:(NSData *)occlusionData cornerRadius:(CGFloat)cornerRadius;
@end

@interface ZWNotesScrimView : NSView
@end

@implementation ZWNotesScrimView
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
@end

@implementation ZWNotesClipView {
    BOOL _hasVisibleArea;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _hasVisibleArea = YES;
        _zwInputEnabled = YES;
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
        self.layer.cornerRadius = 0.0;
        self.layer.masksToBounds = NO;
        _hasVisibleArea = NO;
        return NO;
    }
    if (count == 0) {
        self.layer.mask = nil;
        self.layer.cornerRadius = clampedRadius;
        self.layer.masksToBounds = YES;
        _hasVisibleArea = YES;
        return YES;
    }

    self.layer.cornerRadius = 0.0;
    self.layer.masksToBounds = NO;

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
    CAShapeLayer *mask = [self.layer.mask isKindOfClass:CAShapeLayer.class]
        ? (CAShapeLayer *)self.layer.mask
        : [CAShapeLayer layer];
    mask.frame = self.layer.bounds;
    mask.path = visible;
    _hasVisibleArea = !CGPathIsEmpty(visible);
    CGPathRelease(visible);
    if (self.layer.mask != mask) {
        self.layer.mask = mask;
    }
    return _hasVisibleArea;
}

- (NSView *)hitTest:(NSPoint)point {
    if (!self.zwInputEnabled) return nil;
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
@property (nonatomic, strong) ZWNotesScrimView *scrimView;
@property (nonatomic) BOOL hasLastScrim;
@property (nonatomic) float lastScrimR;
@property (nonatomic) float lastScrimG;
@property (nonatomic) float lastScrimB;
@property (nonatomic) float lastScrimA;
@property (nonatomic, strong) ZWNotesSchemeHandler *schemeHandler;
@property (nonatomic, strong) ZWNotesScriptProxy *scriptProxy;
@property (nonatomic, strong) NSData *indexHtml;
@property (nonatomic, strong) NSData *editorCss;
@property (nonatomic, strong) NSData *editorJs;
@property (nonatomic, strong) NSData *documentBodyData;
@property (nonatomic) uint64_t documentRevisionToken;
@property (nonatomic, strong) NSSavePanel *activeSavePanel;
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
@property (nonatomic) BOOL firstPaintReady;
@property (nonatomic) BOOL flushingSync;
@property (atomic) BOOL closing;
@property (nonatomic, strong) dispatch_queue_t assetQueue;
@property (nonatomic, strong) NSMutableArray<NSString *> *pendingOutboundMessages;
@property (nonatomic, weak) NSWindow *observedWindow;
@property (nonatomic) BOOL hasLastSync;
@property (nonatomic) BOOL lastSyncVisible;
@property (nonatomic) int lastSyncInputEnabled;
@property (nonatomic) int lastSyncBringToFront;
@property (nonatomic) BOOL lastSyncFirstPaint;
@property (nonatomic) ZWWebRect lastSyncSlot;
@property (nonatomic) ZWWebRect lastSyncClip;
@property (nonatomic) ZWNotesWebMotion lastSyncMotion;
@property (nonatomic) size_t lastSyncOccCount;
@property (nonatomic) uint64_t lastSyncOccHash;
@property (nonatomic, weak) NSView *lastSyncParent;
@property (nonatomic) NSRect lastSyncParentBounds;
- (void)emitJsonDictionary:(NSDictionary *)dict;
- (void)deliverMessageBytes:(const uint8_t *)bytes length:(size_t)len;
- (void)dispatchJsonToPage:(NSString *)jsonString;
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

- (void)zwDispatchNotesHistoryAction:(NSString *)action nativeSelector:(SEL)nativeSel sender:(id)sender {
    ZWNotesWebOwner *owner = self.notesOwner;
    if (!owner || owner.closing) return;
    if (!owner.pageReady) {
        NSResponder *fr = self.window.firstResponder;
        if ([fr isKindOfClass:NSView.class] && [(NSView *)fr isDescendantOf:self]) {
            [fr tryToPerform:nativeSel with:sender];
        }
        return;
    }
    __weak ZWNotesWKWebView *weakSelf = self;
    [self callAsyncJavaScript:@"return window.__zwNotesHandleHistory ? window.__zwNotesHandleHistory(action) : 'native';"
                    arguments:@{@"action": action}
                      inFrame:nil
               inContentWorld:WKContentWorld.pageWorld
            completionHandler:^(id result, NSError *error) {
        (void)error;
        if ([result isKindOfClass:NSString.class] && [(NSString *)result isEqualToString:@"native"]) {
            ZWNotesWKWebView *strongSelf = weakSelf;
            if (!strongSelf) return;
            NSResponder *fr = strongSelf.window.firstResponder;
            if ([fr isKindOfClass:NSView.class] && [(NSView *)fr isDescendantOf:strongSelf]) {
                [fr tryToPerform:nativeSel with:sender];
            }
        }
    }];
}

- (void)zwDispatchNotesSelectAll:(id)sender {
    ZWNotesWebOwner *owner = self.notesOwner;
    if (!owner || owner.closing) return;
    if (!owner.pageReady) {
        NSResponder *fr = self.window.firstResponder;
        if ([fr isKindOfClass:NSView.class] && [(NSView *)fr isDescendantOf:self]) {
            [fr tryToPerform:@selector(selectAll:) with:sender];
        }
        return;
    }
    __weak ZWNotesWKWebView *weakSelf = self;
    [self callAsyncJavaScript:@"return window.__zwNotesHandleSelectAll ? window.__zwNotesHandleSelectAll() : 'native';"
                    arguments:@{}
                      inFrame:nil
               inContentWorld:WKContentWorld.pageWorld
            completionHandler:^(id result, NSError *error) {
        (void)error;
        if ([result isKindOfClass:NSString.class] && [(NSString *)result isEqualToString:@"native"]) {
            ZWNotesWKWebView *strongSelf = weakSelf;
            if (!strongSelf) return;
            NSResponder *fr = strongSelf.window.firstResponder;
            if ([fr isKindOfClass:NSView.class] && [(NSView *)fr isDescendantOf:strongSelf]) {
                [fr tryToPerform:@selector(selectAll:) with:sender];
            }
        }
    }];
}

- (void)zenitUndo:(id)sender {
    [self zwDispatchNotesHistoryAction:@"undo" nativeSelector:@selector(undo:) sender:sender];
}

- (void)zenitRedo:(id)sender {
    [self zwDispatchNotesHistoryAction:@"redo" nativeSelector:@selector(redo:) sender:sender];
}

- (void)zenitSelectAll:(id)sender {
    [self zwDispatchNotesSelectAll:sender];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSResponder *fr = self.window.firstResponder;
    BOOL focusedHere = [fr isKindOfClass:NSView.class] && [(NSView *)fr isDescendantOf:self];
    if (!focusedHere) return [super performKeyEquivalent:event];

    NSEventModifierFlags mods = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift | NSEventModifierFlagOption | NSEventModifierFlagControl);
    BOOL cmdOnly = (mods == NSEventModifierFlagCommand);
    NSString *ch = event.charactersIgnoringModifiers.lowercaseString ?: @"";
    if (cmdOnly && [ch isEqualToString:@"a"]) {
        [self zwDispatchNotesSelectAll:self];
        return YES;
    }

    if ([super performKeyEquivalent:event]) return YES;

    if (cmdOnly) {
        if ([ch isEqualToString:@"c"]) return [NSApp sendAction:@selector(copy:) to:nil from:self];
        if ([ch isEqualToString:@"v"]) return [NSApp sendAction:@selector(paste:) to:nil from:self];
        if ([ch isEqualToString:@"x"]) return [NSApp sendAction:@selector(cut:) to:nil from:self];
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
        NSString *str = (NSString *)body;
        // Reject oversized payloads before UTF-8 conversion and Zig JSON parsing.
        if (str.length > 24 * 1024 * 1024) return;
        NSData *utf8 = [str dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length > 24 * 1024 * 1024) return;
        if (utf8.length) {
            // Only parse small control messages; skip full JSON parse on large draft_changed payloads.
            if (utf8.length <= 512) {
                id parsed = [NSJSONSerialization JSONObjectWithData:utf8 options:0 error:nil];
                if ([parsed isKindOfClass:NSDictionary.class]) {
                    id typeObj = ((NSDictionary *)parsed)[@"type"];
                    if ([typeObj isKindOfClass:NSString.class]) {
                        NSString *typeStr = (NSString *)typeObj;
                        if ([typeStr isEqualToString:@"first_paint"]) {
                            owner.firstPaintReady = YES;
                            if (owner.webView) owner.webView.alphaValue = 1.0;
                            return;
                        }
                        if ([typeStr isEqualToString:@"ready"]) {
                            owner.pageReady = YES;
                            [owner flushPendingOutbound];
                        }
                    }
                }
            }
            [owner deliverMessageBytes:(const uint8_t *)utf8.bytes length:utf8.length];
        }
        return;
    }
    if ([body isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)body;
        if ([dict[@"type"] isKindOfClass:NSString.class]) {
            NSString *typeStr = (NSString *)dict[@"type"];
            if ([typeStr isEqualToString:@"first_paint"]) {
                owner.firstPaintReady = YES;
                if (owner.webView) owner.webView.alphaValue = 1.0;
                return;
            }
            if ([typeStr isEqualToString:@"ready"]) {
                owner.pageReady = YES;
                [owner flushPendingOutbound];
            }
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
            NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
            BOOL revMismatch = NO;
            for (NSURLQueryItem *item in comps.queryItems) {
                if ([item.name isEqualToString:@"rev"] && item.value.length > 0) {
                    const char *raw = item.value.UTF8String;
                    char *end = NULL;
                    unsigned long long reqRev = raw ? strtoull(raw, &end, 10) : 0;
                    if (!raw || !end || *end != '\0' || (uint64_t)reqRev != owner.documentRevisionToken) {
                        revMismatch = YES;
                    }
                    break;
                }
            }
            if (revMismatch) {
                zw_notes_finish_response(self, urlSchemeTask, 409, @"text/plain; charset=utf-8",
                    @{@"Cache-Control": @"no-store"}, [NSData data]);
                return;
            }
            zw_notes_finish_response(self, urlSchemeTask, 200, @"text/markdown; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, owner.documentBodyData ?: [NSData data]);
            return;
        }
        zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
            @{@"Cache-Control": @"no-store"}, [NSData data]);
        return;
    }

    if ([scheme isEqualToString:zw_notes_asset_scheme]) {
        NSURLComponents *assetComps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        NSString *libraryId = assetComps.host ?: url.host ?: @"";
        // Pass percent-encoded path so Zig decodes exactly once (preserving %, #, ? filenames).
        NSString *rawPath = assetComps.percentEncodedPath ?: url.path ?: @"";
        while ([rawPath hasPrefix:@"/"]) rawPath = [rawPath substringFromIndex:1];
        if (!libraryId.length || !rawPath.length || !owner.assetReader || !owner.assetQueue) {
            zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
                @{@"Cache-Control": @"no-store"}, [NSData data]);
            return;
        }
        BOOL isImmutableLibraryAsset = NO;
        if (libraryId.length == 32 && [rawPath hasPrefix:@"assets/"]) {
            NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet];
            isImmutableLibraryAsset = ([libraryId rangeOfCharacterFromSet:nonHex].location == NSNotFound);
        }
        NSData *libUtf8 = [libraryId dataUsingEncoding:NSUTF8StringEncoding];
        NSData *pathUtf8 = [rawPath dataUsingEncoding:NSUTF8StringEncoding];
        ZWNotesWebAssetReader reader = owner.assetReader;
        ZWNotesWebAssetFree freer = owner.assetFree;
        void *assetCtx = owner.assetContext;
        dispatch_async(owner.assetQueue, ^{
            if (owner.closing || !reader) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
                        @{@"Cache-Control": @"no-store"}, [NSData data]);
                });
                return;
            }
            uint8_t *bytes = NULL;
            size_t len = 0;
            const char *mime = NULL;
            int ok = reader(
                assetCtx,
                (const uint8_t *)libUtf8.bytes,
                libUtf8.length,
                (const uint8_t *)pathUtf8.bytes,
                pathUtf8.length,
                &bytes,
                &len,
                &mime
            );
            NSData *payload = nil;
            NSString *mimeStr = nil;
            if (ok && bytes && len) {
                payload = [NSData dataWithBytes:bytes length:len];
                mimeStr = mime ? [NSString stringWithUTF8String:mime] : @"application/octet-stream";
            }
            if (bytes && freer) freer(assetCtx, bytes, len);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (owner.closing || !payload) {
                    zw_notes_finish_response(self, urlSchemeTask, 404, @"text/plain; charset=utf-8",
                        @{@"Cache-Control": @"no-store"}, [NSData data]);
                    return;
                }
                NSMutableDictionary *headers = [NSMutableDictionary dictionary];
                headers[@"Cache-Control"] = isImmutableLibraryAsset
                    ? @"private, max-age=31536000, immutable"
                    : @"no-store";
                if ([mimeStr isEqualToString:@"image/svg+xml"]) {
                    headers[@"Content-Security-Policy"] = @"sandbox; default-src 'none'; style-src 'unsafe-inline'";
                }
                zw_notes_finish_response(self, urlSchemeTask, 200, mimeStr, headers, payload);
            });
        });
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
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidBecomeKeyNotification object:_observedWindow];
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
        [NSNotificationCenter.defaultCenter removeObserver:self
            name:NSWindowDidBecomeKeyNotification object:self.observedWindow];
    }
    self.observedWindow = window;
    if (window) {
        [NSNotificationCenter.defaultCenter addObserver:self
            selector:@selector(windowDidResignKey:)
            name:NSWindowDidResignKeyNotification object:window];
        [NSNotificationCenter.defaultCenter addObserver:self
            selector:@selector(windowDidBecomeKey:)
            name:NSWindowDidBecomeKeyNotification object:window];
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

- (void)windowDidBecomeKey:(NSNotification *)notification {
    (void)notification;
    if (self.closing) return;
    [self reconcileFocusState:YES];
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
        if (navigationAction.navigationType == WKNavigationTypeLinkActivated) {
            NSString *abs = url.absoluteString;
            if (abs.length) {
                [self emitJsonDictionary:@{@"type": @"open_external_url", @"url": abs}];
            }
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
    if (navigationAction.navigationType == WKNavigationTypeLinkActivated &&
        ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"mailto"])) {
        NSString *abs = url.absoluteString;
        if (abs.length) {
            [self emitJsonDictionary:@{@"type": @"open_external_url", @"url": abs}];
        }
    }
    return nil;
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    __weak ZWNotesWebOwner *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        ZWNotesWebOwner *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.closing || strongSelf.firstPaintReady) return;
        strongSelf.firstPaintReady = YES;
        if (strongSelf.webView) strongSelf.webView.alphaValue = 1.0;
    });
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (self.closing) return;
    self.pageReady = NO;
    self.firstPaintReady = NO;
    webView.alphaValue = 0.0;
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
        owner.assetQueue = dispatch_queue_create("com.zerowork.notes.asset", DISPATCH_QUEUE_CONCURRENT);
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
        webView.wantsLayer = YES;
        if (webView.layer) {
            webView.layer.opaque = NO;
            webView.layer.backgroundColor = nil;
        }
        @try {
            [webView setValue:@NO forKey:@"drawsBackground"];
        } @catch (NSException *ignored) {
            (void)ignored;
        }
        if (@available(macOS 12.0, *)) {
            webView.underPageBackgroundColor = NSColor.clearColor;
        }
        owner.clipView.layer.opaque = NO;
        owner.clipView.layer.backgroundColor = nil;
        webView.hidden = NO;
        webView.alphaValue = 0.0;
        owner.firstPaintReady = NO;
        owner.webView = webView;
        [owner.clipView addSubview:webView];

        ZWNotesScrimView *scrimView = [[ZWNotesScrimView alloc] initWithFrame:owner.clipView.bounds];
        scrimView.wantsLayer = YES;
        scrimView.hidden = YES;
        scrimView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        owner.scrimView = scrimView;
        [owner.clipView addSubview:scrimView positioned:NSWindowAbove relativeTo:webView];

        NSURL *boot = [NSURL URLWithString:@"zw-note://app/index.html"];
        if (boot) [webView loadRequest:[NSURLRequest requestWithURL:boot]];

        return (__bridge_retained ZWNotesWebSurface *)owner;
    }
}

static void zw_notes_end_nested_sheets(NSWindow *window) {
    if (!window) return;
    NSWindow *child = window.attachedSheet;
    if (child) {
        zw_notes_end_nested_sheets(child);
        [window endSheet:child returnCode:NSModalResponseCancel];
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
        if (owner.assetQueue) {
            dispatch_barrier_sync(owner.assetQueue, ^{});
            owner.assetQueue = nil;
        }
        owner.assetReader = NULL;
        owner.assetFree = NULL;
        owner.assetContext = NULL;
        owner.schemeHandler.owner = nil;
        owner.scriptProxy.owner = nil;
        owner.webView.notesOwner = nil;
        if (owner.activeSavePanel) {
            NSSavePanel *panel = owner.activeSavePanel;
            owner.activeSavePanel = nil;
            zw_notes_end_nested_sheets(panel);
            if (panel.sheetParent) [panel.sheetParent endSheet:panel returnCode:NSModalResponseCancel];
            else [panel cancel:nil];
        }
        [owner.pendingOutboundMessages removeAllObjects];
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

void zw_notes_web_set_background(ZWNotesWebSurface *surface, float r, float g, float b, float a) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        NSColor *color = (a <= 0.001f)
            ? NSColor.clearColor
            : [NSColor colorWithSRGBRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a];
        if (owner.clipView.layer) {
            owner.clipView.layer.opaque = NO;
            owner.clipView.layer.backgroundColor = nil;
        }
        if (owner.webView.layer) {
            owner.webView.layer.opaque = NO;
            owner.webView.layer.backgroundColor = nil;
        }
        if (@available(macOS 12.0, *)) {
            if (owner.webView) {
                owner.webView.underPageBackgroundColor = color;
            }
        }
    }
}

void zw_notes_web_set_scrim(ZWNotesWebSurface *surface, float r, float g, float b, float a) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        if (!owner.scrimView) return;
        float cr = fmaxf(0.0f, fminf(1.0f, r));
        float cg = fmaxf(0.0f, fminf(1.0f, g));
        float cb = fmaxf(0.0f, fminf(1.0f, b));
        float ca = fmaxf(0.0f, fminf(1.0f, a));
        if (owner.hasLastScrim &&
            fabsf(owner.lastScrimR - cr) < 0.0005f &&
            fabsf(owner.lastScrimG - cg) < 0.0005f &&
            fabsf(owner.lastScrimB - cb) < 0.0005f &&
            fabsf(owner.lastScrimA - ca) < 0.0005f)
        {
            return;
        }
        owner.hasLastScrim = YES;
        owner.lastScrimR = cr;
        owner.lastScrimG = cg;
        owner.lastScrimB = cb;
        owner.lastScrimA = ca;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        if (ca <= 0.001f) {
            owner.scrimView.hidden = YES;
            if (owner.scrimView.layer) owner.scrimView.layer.backgroundColor = nil;
        } else {
            if (owner.scrimView.layer) {
                owner.scrimView.layer.backgroundColor = [NSColor colorWithSRGBRed:(CGFloat)cr green:(CGFloat)cg blue:(CGFloat)cb alpha:(CGFloat)ca].CGColor;
            }
            owner.scrimView.hidden = NO;
        }
        [CATransaction commit];
    }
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

static int zw_notes_view_z_rank(NSView *v) {
    if ([v isKindOfClass:ZWNotesClipView.class]) {
        return ((ZWNotesClipView *)v).zwZRank;
    }
    return 0;
}

static BOOL zw_notes_subview_order_valid(NSView *parent, ZWNotesClipView *target) {
    NSArray<NSView *> *subs = parent.subviews;
    NSUInteger idx = [subs indexOfObjectIdenticalTo:target];
    if (idx == NSNotFound) return NO;
    int targetRank = target.zwZRank;
    if (targetRank <= 0) return YES;
    for (NSUInteger i = 0; i < subs.count; ++i) {
        if (i == idx) continue;
        int otherRank = zw_notes_view_z_rank(subs[i]);
        if (otherRank < targetRank && i > idx) return NO;
        if (otherRank > targetRank && i < idx) return NO;
    }
    return YES;
}

static NSComparisonResult zw_notes_rank_sort_cmp(NSView *a, NSView *b, void *context) {
    (void)context;
    int ra = zw_notes_view_z_rank(a);
    int rb = zw_notes_view_z_rank(b);
    if (ra < rb) return NSOrderedAscending;
    if (ra > rb) return NSOrderedDescending;
    return NSOrderedSame;
}

static uint64_t zw_notes_hash_occlusions(const ZWWebOcclusion *occlusions, size_t count) {
    uint64_t h = 14695981039346656037ULL;
    const uint8_t *p = (const uint8_t *)occlusions;
    size_t n = count * sizeof(ZWWebOcclusion);
    for (size_t i = 0; i < n; ++i) {
        h ^= p[i];
        h *= 1099511628211ULL;
    }
    return h;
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
    int bring_to_front,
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

        const size_t safeOccCount = (occlusions != NULL) ? occlusion_count : 0;
        uint64_t occHash = safeOccCount ? zw_notes_hash_occlusions(occlusions, safeOccCount) : 0;
        ZWWebRect lastSlot = owner.lastSyncSlot;
        ZWWebRect lastClip = owner.lastSyncClip;
        ZWNotesWebMotion lastMotion = owner.lastSyncMotion;
        container.zwZRank = bring_to_front;
        if (owner.hasLastSync &&
            owner.lastSyncParent == parent &&
            NSEqualRects(owner.lastSyncParentBounds, parent.bounds) &&
            owner.lastSyncVisible == (visible != 0) &&
            owner.lastSyncInputEnabled == input_enabled &&
            owner.lastSyncBringToFront == bring_to_front &&
            owner.lastSyncFirstPaint == owner.firstPaintReady &&
            owner.lastSyncOccCount == safeOccCount &&
            owner.lastSyncOccHash == occHash &&
            memcmp(&lastSlot, &slot, sizeof(slot)) == 0 &&
            memcmp(&lastClip, &clip, sizeof(clip)) == 0 &&
            memcmp(&lastMotion, &motion, sizeof(motion)) == 0 &&
            (!visible || (container.superview == parent && zw_notes_subview_order_valid(parent, container))))
        {
            [owner reconcileFocusState:YES];
            return 1;
        }
        owner.hasLastSync = YES;
        owner.lastSyncParent = parent;
        owner.lastSyncParentBounds = parent.bounds;
        owner.lastSyncVisible = (visible != 0);
        owner.lastSyncInputEnabled = input_enabled;
        owner.lastSyncBringToFront = bring_to_front;
        owner.lastSyncFirstPaint = owner.firstPaintReady;
        owner.lastSyncSlot = slot;
        owner.lastSyncClip = clip;
        owner.lastSyncMotion = motion;
        owner.lastSyncOccCount = safeOccCount;
        owner.lastSyncOccHash = occHash;

        NSRect document = zw_notes_view_rect(parent, slot);
        NSRect clipped = NSIntersectionRect(NSIntersectionRect(document, zw_notes_view_rect(parent, clip)), parent.bounds);
        if (!owner.webView || !visible || NSIsEmptyRect(clipped)) {
            container.zwInputEnabled = NO;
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
            [parent addSubview:container
                    positioned:(bring_to_front > 0 ? NSWindowAbove : NSWindowBelow)
                    relativeTo:nil];
            if (bring_to_front > 0 && !zw_notes_subview_order_valid(parent, container)) {
                [parent sortSubviewsUsingFunction:zw_notes_rank_sort_cmp context:NULL];
            }
        } else if (bring_to_front > 0 && !zw_notes_subview_order_valid(parent, container)) {
            [parent sortSubviewsUsingFunction:zw_notes_rank_sort_cmp context:NULL];
        }
        if (!NSEqualRects(container.frame, clipped)) container.frame = clipped;
        NSRect webFrame = [container convertRect:document fromView:parent];
        if (!NSEqualRects(owner.webView.frame, webFrame)) owner.webView.frame = webFrame;
        if (owner.scrimView && !NSEqualRects(owner.scrimView.frame, container.bounds)) {
            owner.scrimView.frame = container.bounds;
        }

        NSMutableData *coverData = [NSMutableData dataWithCapacity:safeOccCount * sizeof(ZWWebOcclusion)];
        for (size_t i = 0; i < safeOccCount; ++i) {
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
        CGFloat targetAlpha = owner.firstPaintReady ? 1.0 : 0.0;
        if (fabs(owner.webView.alphaValue - targetAlpha) > 0.001) {
            owner.webView.alphaValue = targetAlpha;
        }
        BOOL targetHidden = !exposed;
        if (container.hidden != targetHidden) {
            container.hidden = targetHidden;
        }
        [CATransaction commit];

        int wantInput = (exposed && input_enabled != 0) ? 1 : 0;
        container.zwInputEnabled = wantInput ? YES : NO;
        if (!macos_set_embedded_input_view(
            (__bridge void *)container,
            wantInput,
            zw_notes_embedded_host_key,
            zw_notes_embedded_focus_entered,
            zw_notes_embedded_left_press,
            (__bridge void *)owner
        )) {
            owner.hasLastSync = NO;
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
        const size_t safeOccCount = (occlusions != NULL) ? occlusion_count : 0;
        NSMutableData *coverData = [NSMutableData dataWithCapacity:safeOccCount * sizeof(ZWWebOcclusion)];
        for (size_t i = 0; i < safeOccCount; ++i) {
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

int zw_notes_web_attach_to_panel(
    ZWNotesWebSurface *surface,
    void *parent_nsview,
    ZWWebRect slot
) {
    if (!NSThread.isMainThread || !surface || !parent_nsview) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        NSView *parent = (__bridge NSView *)parent_nsview;
        ZWNotesClipView *container = owner.clipView;
        if (!owner.webView) return 0;
        NSRect document = (slot.w <= 0.0f || slot.h <= 0.0f)
            ? parent.bounds
            : zw_notes_view_rect(parent, slot);
        owner.hasLastSync = NO;
        if (container.superview != parent) {
            [container removeFromSuperview];
            [parent addSubview:container];
        }
        container.frame = document;
        container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        owner.webView.frame = container.bounds;
        owner.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        owner.webView.alphaValue = owner.firstPaintReady ? 1.0 : 0.0;
        [container applyOcclusionData:[NSData data] cornerRadius:0.0];
        container.hidden = NO;
        if (parent.window) [owner observeWindowNotifications:parent.window];
        return 1;
    }
}

static void zw_notes_deliver_flush_payload(ZWNotesWebOwner *owner, NSString *payload) {
    if (!owner || owner.closing || payload.length == 0) return;
    NSData *utf8 = [payload dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0) return;
    if (((const uint8_t *)utf8.bytes)[0] == '[') {
        id parsed = [NSJSONSerialization JSONObjectWithData:utf8 options:0 error:nil];
        if ([parsed isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)parsed) {
                if (owner.closing) break;
                if ([item isKindOfClass:NSString.class]) {
                    NSData *part = [(NSString *)item dataUsingEncoding:NSUTF8StringEncoding];
                    if (part.length > 0) [owner deliverMessageBytes:(const uint8_t *)part.bytes length:part.length];
                } else if ([item isKindOfClass:NSDictionary.class]) {
                    NSData *part = [NSJSONSerialization dataWithJSONObject:item options:0 error:nil];
                    if (part.length > 0) [owner deliverMessageBytes:(const uint8_t *)part.bytes length:part.length];
                }
            }
            return;
        }
    }
    [owner deliverMessageBytes:(const uint8_t *)utf8.bytes length:utf8.length];
}

int zw_notes_web_flush_sync(ZWNotesWebSurface *surface, uint32_t timeout_ms) {
    if (!NSThread.isMainThread || !surface) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        if (owner.flushingSync) return 0;
        if (owner.closing || !owner.webView || !owner.pageReady) return 1;

        uint32_t clamped_ms = timeout_ms == 0 ? 150 : timeout_ms;
        if (clamped_ms < 20) clamped_ms = 20;
        if (clamped_ms > 500) clamped_ms = 500;

        owner.flushingSync = YES;
        __block BOOL done = NO;
        __block BOOL timedOut = NO;
        __block NSString *payload = nil;
        __weak ZWNotesWebOwner *weakOwner = owner;
        [owner.webView callAsyncJavaScript:@"return window.__zwNotesFlushSync ? window.__zwNotesFlushSync() : null;"
                                 arguments:@{}
                                   inFrame:nil
                            inContentWorld:WKContentWorld.pageWorld
                         completionHandler:^(id result, NSError *error) {
            (void)error;
            if ([result isKindOfClass:NSString.class]) {
                if (timedOut) {
                    zw_notes_deliver_flush_payload(weakOwner, (NSString *)result);
                } else {
                    payload = (NSString *)result;
                }
            }
            done = YES;
        }];

        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:((NSTimeInterval)clamped_ms) / 1000.0];
        NSRunLoop *runLoop = [NSRunLoop currentRunLoop];
        while (!done && [deadline timeIntervalSinceNow] > 0) {
            [runLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.002]];
        }
        if (!done) timedOut = YES;
        owner.flushingSync = NO;

        if (done && !owner.closing && payload.length > 0) {
            zw_notes_deliver_flush_payload(owner, payload);
        }
        return done ? 1 : 0;
    }
}

void zw_notes_web_hide(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        owner.hasLastSync = NO;
        if (owner.clipView.superview) {
            macos_set_embedded_input_view((__bridge void *)owner.clipView, 0, NULL, NULL, NULL, NULL);
        }
        if (!owner.clipView.hidden) {
            owner.clipView.hidden = YES;
        }
        [owner reconcileFocusState:YES];
    }
}

void zw_notes_web_detach(ZWNotesWebSurface *surface) {
    if (!NSThread.isMainThread || !surface) return;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        owner.hasLastSync = NO;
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

static NSString *zw_notes_sanitize_txt_filename(const uint8_t *bytes, size_t len) {
    NSString *raw = (bytes && len > 0)
        ? [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding]
        : nil;
    NSMutableString *clean = [NSMutableString string];
    if (raw.length) {
        NSString *base = raw.lastPathComponent;
        NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\r\n\t"];
        for (NSUInteger i = 0; i < base.length; ++i) {
            unichar ch = [base characterAtIndex:i];
            if (ch < 32 || ch == 127 || [bad characterIsMember:ch]) {
                [clean appendString:@"_"];
            } else {
                [clean appendFormat:@"%C", ch];
            }
        }
    }
    NSString *trimmed = [clean stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    while ([trimmed hasPrefix:@"."] || [trimmed hasPrefix:@"~"]) {
        trimmed = [trimmed substringFromIndex:1];
    }
    if (trimmed.length == 0) {
        return @"code.txt";
    }
    if ([trimmed.lowercaseString hasSuffix:@".txt"]) {
        if (trimmed.length <= 4) return @"code.txt";
        return trimmed;
    }
    return [trimmed stringByAppendingString:@".txt"];
}

int zw_notes_web_save_text_file(
    ZWNotesWebSurface *surface,
    const uint8_t *content_bytes,
    size_t content_len,
    const uint8_t *suggested_name_bytes,
    size_t suggested_name_len
) {
#if defined(ZW_WEB_SURFACE_HEADLESS)
    (void)surface;
    (void)content_bytes;
    (void)content_len;
    (void)suggested_name_bytes;
    (void)suggested_name_len;
    return 0;
#else
    if (!NSThread.isMainThread || !surface || (!content_bytes && content_len > 0)) return 0;
    if (content_len > 24 * 1024 * 1024) return 0;
    @autoreleasepool {
        ZWNotesWebOwner *owner = (__bridge ZWNotesWebOwner *)surface;
        if (owner.closing || owner.activeSavePanel) return 0;
        NSString *filename = zw_notes_sanitize_txt_filename(suggested_name_bytes, suggested_name_len);
        NSData *payload = (content_bytes && content_len > 0)
            ? [NSData dataWithBytes:content_bytes length:content_len]
            : [NSData data];

        NSSavePanel *panel = [NSSavePanel savePanel];
        panel.canCreateDirectories = YES;
        panel.title = @"保存代码为文本文件";
        panel.prompt = @"保存";
        panel.nameFieldStringValue = filename;
        panel.allowsOtherFileTypes = NO;
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        panel.allowedFileTypes = @[@"txt"];
        #pragma clang diagnostic pop

        owner.activeSavePanel = panel;
        __weak ZWNotesWebOwner *weakOwner = owner;
        __weak NSSavePanel *weakPanel = panel;
        void (^completion)(NSModalResponse) = ^(NSModalResponse response) {
            ZWNotesWebOwner *strongOwner = weakOwner;
            NSSavePanel *strongPanel = weakPanel;
            if (strongOwner) strongOwner.activeSavePanel = nil;
            if (!strongOwner || strongOwner.closing || response != NSModalResponseOK || !strongPanel.URL) return;
            NSURL *targetUrl = strongPanel.URL;
            NSString *savedName = targetUrl.lastPathComponent ?: filename;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *writeErr = nil;
                BOOL ok = [payload writeToURL:targetUrl options:NSDataWritingAtomic error:&writeErr];
                dispatch_async(dispatch_get_main_queue(), ^{
                    ZWNotesWebOwner *mainOwner = weakOwner;
                    if (!mainOwner || mainOwner.closing || !mainOwner.webView) return;
                    NSDictionary *toast = ok
                        ? @{@"type": @"toast", @"message": [NSString stringWithFormat:@"已保存：%@", savedName], @"is_error": @NO}
                        : @{@"type": @"toast", @"message": [NSString stringWithFormat:@"保存失败：%@", writeErr.localizedDescription ?: @"无法写入文件"], @"is_error": @YES};
                    NSData *json = [NSJSONSerialization dataWithJSONObject:toast options:0 error:nil];
                    if (json.length) {
                        NSString *jsonStr = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                        if (jsonStr.length) [mainOwner dispatchJsonToPage:jsonStr];
                    }
                });
            });
        };

        NSWindow *host = owner.clipView.window ?: NSApp.keyWindow;
        if (host && !host.attachedSheet) {
            [panel beginSheetModalForWindow:host completionHandler:completion];
        } else {
            [panel beginWithCompletionHandler:completion];
        }
        return 1;
    }
#endif
}
