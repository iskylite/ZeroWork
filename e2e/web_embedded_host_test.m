// In-process native input/AX regression. No global key events, clipboard
// changes, application data, or user input-source changes.
#import "../vendor/zenit/native/macos/window_bridge.m"
#import "../src/platform/macos_web_surface.m"
#import "../src/platform/macos_file_sheet.m"
#import "../src/platform/macos_app_menu.m"
#include "../vendor/zenit/native/macos/tests/no_render_copy.inc"
#define zenit_a11y_root_count empty_root_count
#define zenit_a11y_root_at empty_root_at
#define zenit_a11y_exists empty_exists
#define zenit_a11y_hit_test empty_hit_test
#include "../vendor/zenit/native/macos/tests/empty_a11y.inc"
#undef zenit_a11y_root_count
#undef zenit_a11y_root_at
#undef zenit_a11y_exists
#undef zenit_a11y_hit_test
#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "FAIL: %s (%s:%d)\n", #condition, __FILE__, __LINE__); exit(1); } } while (0)
static BOOL virtualTree = YES;
int zenit_a11y_root_count(uint32_t window) { return virtualTree ? 1 : 0; }
uint64_t zenit_a11y_root_at(uint32_t window, int index) { return 1; }
int zenit_a11y_exists(uint32_t window, uint64_t handle) { return virtualTree && handle == 1; }
uint64_t zenit_a11y_hit_test(uint32_t window, float x, float y) { return virtualTree ? 1 : UINT32_MAX; }
uint64_t zenit_text_input_length(uint32_t w) { return 0; }
int zenit_text_input_copy(uint32_t w, uint64_t s, char *b, int n) { return 0; }
int zenit_text_input_selection(uint32_t w, uint32_t *s, uint32_t *e, uint32_t *c) { return 0; }
int zenit_text_input_frame(uint32_t w, uint32_t s, uint32_t e, float *x, float *y, float *a, float *b) { return 0; }
int zenit_text_input_range_at_point(uint32_t w, float x, float y, uint32_t *s, uint32_t *e) { return 0; }
uint64_t zenit_text_input_utf16_for_utf8(uint32_t w, uint64_t n) { return n; }
uint64_t zenit_text_input_utf8_for_utf16(uint32_t w, uint64_t n) { return n; }

@interface EmbeddedProbe : NSView
@property NSUInteger nativeKeys;
@property NSUInteger nativeFlags;
@property NSUInteger nativeEdits;
@property BOOL askParent;
@end
@implementation EmbeddedProbe
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityGroupRole; }
- (NSString *)accessibilityLabel { return @"Native page"; }
- (id)accessibilityFocusedUIElement {
    return self.askParent ? [self.superview.superview accessibilityFocusedUIElement] : self;
}
- (id)accessibilityHitTest:(NSPoint)point {
    return self.askParent ? [self.superview.superview accessibilityHitTest:point] : self;
}
- (void)keyDown:(NSEvent *)event { self.nativeKeys++; }
- (void)keyUp:(NSEvent *)event { self.nativeKeys++; }
- (BOOL)performKeyEquivalent:(NSEvent *)event { self.nativeKeys++; return YES; }
- (void)flagsChanged:(NSEvent *)event { self.nativeFlags++; }
- (void)undo:(id)sender { self.nativeEdits++; }
- (void)redo:(id)sender { self.nativeEdits++; }
- (void)cut:(id)sender { self.nativeEdits++; }
- (void)copy:(id)sender { self.nativeEdits++; }
- (void)paste:(id)sender { self.nativeEdits++; }
- (void)selectAll:(id)sender { self.nativeEdits++; }
@end

typedef struct { uint16_t key; NSUInteger calls; NSUInteger leftPresses; } HostInput;
static int hostKey(void *context, uint16_t key, uint32_t modifiers) {
    HostInput *host = context;
    CHECK(host);
    host->calls++;
    return key == host->key && modifiers == NSEventModifierFlagCommand;
}
static void hostLeftPress(void *context) {
    HostInput *host = context;
    host->leftPresses++;
}
static void dispatch(WindowWrapper *window, NSEventType type, uint16_t code, NSString *text, NSEventModifierFlags modifiers) {
    NSEvent *event = [NSEvent keyEventWithType:type location:NSZeroPoint
        modifierFlags:modifiers timestamp:0 windowNumber:window.window.windowNumber context:nil
        characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:code];
    [NSApp postEvent:event atStart:YES];
    pumpAppEventsWithTimeout(0);
}
void zw_update_open(void) {}
const char *zw_update_current_version(void) { return "0.0.0-test"; }
bool zw_sys_install_cli(uint8_t *out_path, size_t cap, size_t *out_len) {
    (void)out_path; (void)cap;
    if (out_len) *out_len = 0;
    return false;
}
static BOOL menuTreeHasLegacyAction(NSMenu *menu) {
    for (NSMenuItem *item in menu.itemArray) {
        if (isLegacyZenitMenuAction(item.action)) return YES;
        if (item.submenu && menuTreeHasLegacyAction(item.submenu)) return YES;
    }
    return NO;
}
static BOOL menuHasTopLevelTitle(NSMenu *menu, NSString *title) {
    for (NSMenuItem *item in menu.itemArray) {
        if ([item.submenu.title isEqualToString:title]) return YES;
    }
    return NO;
}
static void dispatchCGKey(WindowWrapper *window, CGKeyCode code, CGEventFlags flags) {
    (void)window;
    CGEventRef cg = CGEventCreateKeyboardEvent(NULL, code, true);
    CHECK(cg);
    CGEventSetFlags(cg, flags);
    NSEvent *ev = [NSEvent eventWithCGEvent:cg];
    CFRelease(cg);
    CHECK(ev);
    [NSApp postEvent:ev atStart:YES];
    pumpAppEventsWithTimeout(0);
}

int main(void) {
    @autoreleasepool {
        macos_init_app_with_delegate();
        void *ptr = macos_create_window(400, 260, "embedded host regression");
        CHECK(ptr);
        WindowWrapper *window = (__bridge WindowWrapper *)ptr;
        ZWWebClipView *clip = [[ZWWebClipView alloc] initWithFrame:NSMakeRect(40, 40, 240, 160)];
        clip.wantsLayer = YES;
        EmbeddedProbe *page = [[EmbeddedProbe alloc] initWithFrame:clip.bounds];
        [clip addSubview:page];
        [window.metalView addSubview:clip];
        HostInput first = { .key = 17 }, second = { .key = 14 };
        CHECK(macos_set_embedded_input_view((__bridge void *)clip, 1, hostKey, NULL, hostLeftPress, &first));
        for (int i = 0; i < 16; i++) pumpAppEventsWithTimeout(0);
        NSMenu *defaultMenu = NSApp.mainMenu;
        NSApp.mainMenu = [[NSMenu alloc] initWithTitle:@"Test"];
        [NSApp.mainMenu addItemWithTitle:@"Host test" action:nil keyEquivalent:@""];
        CHECK([window.window makeFirstResponder:page]);
        [window.keyEventQueue removeAllObjects];
        page.nativeKeys = page.nativeFlags = 0;

        dispatch(window, NSEventTypeKeyDown, 17, @"t", NSEventModifierFlagCommand);
        CHECK(first.calls == 1 && window.keyEventQueue.count == 1 && page.nativeKeys == 0);
        [window.keyEventQueue removeAllObjects];
        dispatch(window, NSEventTypeKeyDown, 0, @"a", 0);
        CHECK(first.calls == 2 && window.keyEventQueue.count == 0 && page.nativeKeys == 1);
        dispatch(window, NSEventTypeKeyDown, 8, @"c", NSEventModifierFlagCommand);
        CHECK(first.calls == 3 && window.keyEventQueue.count == 0 && page.nativeKeys == 2);
        dispatch(window, NSEventTypeFlagsChanged, 59, @"", 0);
        CHECK(page.nativeFlags == 1 && window.keyEventQueue.count == 1);
        KeyEventPacket flags;
        [window.keyEventQueue.firstObject getValue:&flags];
        CHECK(flags.keycode == 59 && !flags.pressed && flags.modifiers == 0);
        [window.keyEventQueue removeAllObjects];
        CHECK(macos_set_embedded_input_view((__bridge void *)clip, 1, hostKey, NULL, hostLeftPress, &second));
        dispatch(window, NSEventTypeKeyDown, 14, @"e", NSEventModifierFlagCommand);
        CHECK(second.calls == 1 && first.calls == 3 && window.keyEventQueue.count == 1);
        [window.keyEventQueue removeAllObjects];
        NSApp.mainMenu = defaultMenu;
        [defaultMenu update];
        dispatch(window, NSEventTypeKeyDown, 8, @"c", NSEventModifierFlagCommand);
        dispatch(window, NSEventTypeKeyDown, 9, @"v", NSEventModifierFlagCommand);
        dispatch(window, NSEventTypeKeyDown, 0, @"a", NSEventModifierFlagCommand);
        dispatch(window, NSEventTypeKeyDown, 7, @"x", NSEventModifierFlagCommand);
        dispatch(window, NSEventTypeKeyDown, 6, @"z", NSEventModifierFlagCommand);
        dispatch(window, NSEventTypeKeyDown, 6, @"z", NSEventModifierFlagCommand | NSEventModifierFlagShift);
        if (page.nativeEdits != 6 || window.keyEventQueue.count || second.calls != 1)
            fprintf(stderr, "Edit menu: native=%lu queued=%lu classified=%lu page keys=%lu\n", page.nativeEdits, window.keyEventQueue.count, second.calls, page.nativeKeys);
        CHECK(page.nativeEdits == 6 && window.keyEventQueue.count == 0 && second.calls == 1);

        // Reactivating the window (e.g. after a clipboard manager panel closes)
        // must preserve firstResponder on the visible embedded view so Cmd+V
        // routes back to it rather than falling through to MetalView.
        CHECK(window.window.firstResponder == page);
        [window windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:window.window]];
        [window windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:window.window]];
        CHECK(window.window.firstResponder == page);
        dispatch(window, NSEventTypeKeyDown, 9, @"v", NSEventModifierFlagCommand);
        CHECK(page.nativeEdits == 7 && window.keyEventQueue.count == 0);
        zw_app_menu_apply_branding("test@0000000");
        CHECK(!menuHasTopLevelTitle(NSApp.mainMenu, @"File"));
        CHECK(!menuTreeHasLegacyAction(NSApp.mainMenu));
        dispatch(window, NSEventTypeKeyDown, 8, @"c", NSEventModifierFlagCommand);
        CHECK(page.nativeEdits == 8 && window.keyEventQueue.count == 0);
        [g_app_delegate setupMenuBar];
        CHECK(!menuHasTopLevelTitle(NSApp.mainMenu, @"File"));
        CHECK(!menuTreeHasLegacyAction(NSApp.mainMenu));
        [window.window makeKeyAndOrderFront:nil];
        CHECK([window.window makeFirstResponder:window.metalView]);
        for (int i = 0; i < 8; i++) pumpAppEventsWithTimeout(5);
        [window.keyEventQueue removeAllObjects];
        g_menu_actions = [NSMutableArray array];
        dispatchCGKey(window, 45, kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
        dispatchCGKey(window, 45, kCGEventFlagMaskCommand | kCGEventFlagMaskControl | kCGEventFlagMaskAlternate);
        dispatchCGKey(window, 31, kCGEventFlagMaskCommand);
        dispatchCGKey(window, 1, kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
        dispatchCGKey(window, 45, kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate);
        CHECK(g_menu_actions.count == 0 && !zenitHasPendingSystemMenuCommands());
        CHECK(window.keyEventQueue.count >= 1);
        KeyEventPacket lastPacket;
        [window.keyEventQueue.lastObject getValue:&lastPacket];
        const uint32_t cmdOpt = NSEventModifierFlagCommand | NSEventModifierFlagOption;
        if (!(lastPacket.keycode == 45 && (lastPacket.modifiers & cmdOpt) == cmdOpt)) {
            fprintf(stderr, "CGKey queue count=%lu last keycode=%u mods=0x%x pressed=%d\n",
                    (unsigned long)window.keyEventQueue.count, lastPacket.keycode, lastPacket.modifiers, lastPacket.pressed);
        }
        CHECK(lastPacket.keycode == 45 && (lastPacket.modifiers & cmdOpt) == cmdOpt);
        CHECK([window.window makeFirstResponder:page]);
        [window.keyEventQueue removeAllObjects];
        clip.hidden = YES;
        [window windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:window.window]];
        CHECK(window.window.firstResponder == window.metalView);
        clip.hidden = NO;
        CHECK([window.window makeFirstResponder:page]);

        NSArray *children = window.metalView.accessibilityChildren;
        CHECK(children.count == 2 && [children containsObject:page]);
        CHECK(window.metalView.accessibilityChildrenInNavigationOrder.count == 2);
        CHECK(window.metalView.accessibilityVisibleChildren.count == 2);
        CHECK(window.metalView.accessibilityFocusedUIElement == page);
        NSPoint point = [window.window convertPointToScreen:[page convertPoint:NSMakePoint(20, 20) toView:nil]];
        CHECK([window.metalView accessibilityHitTest:point] == page);
        const ZWWebOcclusion coverItems[2] = {
            { .x = 10, .y = 10, .w = 40, .h = 60, .radius = 0 },
            { .x = 15, .y = 15, .w = 100, .h = 40, .radius = 0 },
        };
        NSData *covers = [NSData dataWithBytes:coverItems length:sizeof(coverItems)];
        const ZWWebOcclusion fullItem = {
            .x = (float)clip.bounds.origin.x,
            .y = (float)clip.bounds.origin.y,
            .w = (float)clip.bounds.size.width,
            .h = (float)clip.bounds.size.height,
            .radius = 0,
        };
        NSData *fullCover = [NSData dataWithBytes:&fullItem length:sizeof(fullItem)];
        NSData *noCovers = [NSData data];
        CHECK([clip applyOcclusionData:covers]);
        CAShapeLayer *mask = (CAShapeLayer *)clip.layer.mask;
        CHECK(!CGPathContainsPoint(mask.path, NULL, CGPointMake(20, 20), false));
        CHECK(CGPathContainsPoint(mask.path, NULL, CGPointMake(200, 20), false));
        CHECK([window.metalView accessibilityHitTest:point] != page);
        CHECK([clip hitTest:[clip convertPoint:NSMakePoint(200, 20) toView:clip.superview]] == page);
        CHECK(![clip applyOcclusionData:fullCover]);
        CHECK([clip hitTest:[clip convertPoint:NSMakePoint(200, 20) toView:clip.superview]] == nil);
        CHECK([clip applyOcclusionData:noCovers] && clip.layer.mask == nil);
        CHECK([window.metalView accessibilityHitTest:point] == page);
        NSPoint click = [page convertPoint:NSMakePoint(20, 20) toView:nil];
        NSEvent *down = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:click
            modifierFlags:0 timestamp:0 windowNumber:window.window.windowNumber
            context:nil eventNumber:1 clickCount:1 pressure:1];
        NSEvent *up = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp location:click
            modifierFlags:0 timestamp:0 windowNumber:window.window.windowNumber
            context:nil eventNumber:1 clickCount:1 pressure:0];
        CHECK([clip applyOcclusionData:covers]);
        CHECK(!zenitDispatchEmbeddedPointer(window, down) && second.leftPresses == 0);
        CHECK([clip applyOcclusionData:noCovers]);
        CHECK([window.window makeFirstResponder:page]);
        CHECK(zenitDispatchEmbeddedPointer(window, down) && second.leftPresses == 1 && first.leftPresses == 0);
        CHECK(zenitDispatchEmbeddedPointer(window, up) && second.leftPresses == 1);
        NSView *overlay = [[NSView alloc] initWithFrame:clip.frame];
        [window.metalView addSubview:overlay positioned:NSWindowAbove relativeTo:clip];
        CHECK([window.metalView accessibilityHitTest:point] != page);
        [overlay removeFromSuperview];
        page.askParent = YES;
        CHECK(window.metalView.accessibilityFocusedUIElement != page);
        CHECK([window.metalView accessibilityHitTest:point] != page);
        page.askParent = NO;
        clip.hidden = YES;
        CHECK(window.metalView.accessibilityChildren.count == 1);
        CHECK(window.metalView.accessibilityFocusedUIElement != page);
        CHECK([window.metalView accessibilityHitTest:point] != page);
        clip.hidden = NO;
        virtualTree = NO;
        CHECK([window.metalView.accessibilityChildren isEqualToArray:@[page]]);
        CHECK([window.window makeFirstResponder:page]);
        CHECK(macos_set_embedded_input_view((__bridge void *)clip, 0, NULL, NULL, NULL, NULL));
        CHECK(window.window.firstResponder == window.metalView);
        CHECK(window.metalView.accessibilityChildren.count == 0);
        [clip removeFromSuperview];
        CHECK(window.metalView.accessibilityChildren.count == 0);
        void *other = macos_create_window(400, 260, "file sheet owner regression");
        CHECK(other);
        WindowWrapper *sibling = (__bridge WindowWrapper *)other;
        void *sheet = zw_file_sheet_begin((uint32_t)window.window.windowNumber, 0, "Select fixture", NULL, NULL, NULL);
        CHECK(sheet && zw_file_sheet_count(sheet) == -1);
        CHECK(window.window.attachedSheet && !sibling.window.attachedSheet);
        CHECK(!zw_file_sheet_begin((uint32_t)window.window.windowNumber, 0, NULL, NULL, NULL, NULL));
        void *siblingSheet = zw_file_sheet_begin((uint32_t)sibling.window.windowNumber, 1, "Select directory", NULL, NULL, NULL);
        CHECK(siblingSheet && sibling.window.attachedSheet && window.window.attachedSheet != sibling.window.attachedSheet);
        zw_file_sheet_destroy(sheet);
        CHECK(sibling.window.attachedSheet);
        zw_file_sheet_destroy(siblingSheet);
        macos_destroy_window(other);
        macos_destroy_window(ptr);
        fprintf(stderr, "PASS: host/native key and AX routing, overlapping clipping and hit testing, unbind cleanup, file sheets scoped to each window\n");
    }
    return 0;
}
