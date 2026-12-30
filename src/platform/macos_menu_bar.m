#import <AppKit/AppKit.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <math.h>

static const uint64_t ZW_MENU_ACTION_TOGGLE_SCRATCHPAD = UINT64_MAX;

static NSString *ActivityBadgeLabel(uint64_t count) {
    if (!count) return nil;
    return count > 99 ? @"99+" : [NSString stringWithFormat:@"%llu", (unsigned long long)count];
}

@interface ZWSessionMenuItem : NSMenuItem
@property(nonatomic, strong) NSImage *sourceIcon;
@property(nonatomic, strong) NSColor *iconColor;
@property(nonatomic) uint32_t iconTint;
@property(nonatomic) uint32_t iconBackdrop;
@property(nonatomic) BOOL originalColors;
@property(nonatomic) BOOL bouncing;
- (NSImage *)iconAtOffset:(CGFloat)offset;
@end
@implementation ZWSessionMenuItem
- (NSImage *)iconAtOffset:(CGFloat)offset {
    NSImage *source = self.sourceIcon;
    NSColor *color = self.iconColor;
    BOOL original = self.originalColors;
    BOOL bouncing = self.bouncing;
    uint32_t backdrop = self.iconBackdrop;
    NSImage *image = [NSImage imageWithSize:NSMakeSize(14, bouncing ? 20 : 14) flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        NSRect target = NSMakeRect(0, bouncing ? 3 + offset : 0, 14, 14);
        [source drawInRect:target fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1];
        if (!original) { [color setFill]; NSRectFillUsingOperation(bounds, NSCompositingOperationSourceIn); }
        if (backdrop & 255) {
            [NSGraphicsContext saveGraphicsState];
            NSGraphicsContext.currentContext.compositingOperation = NSCompositingOperationDestinationOver;
            [[NSColor colorWithSRGBRed:((backdrop >> 24) & 255)/255.0 green:((backdrop >> 16) & 255)/255.0 blue:((backdrop >> 8) & 255)/255.0 alpha:(backdrop & 255)/255.0] setFill];
            [[NSBezierPath bezierPathWithOvalInRect:target] fill];
            [NSGraphicsContext restoreGraphicsState];
        }
        return YES;
    }];
    image.template = NO;
    return image;
}
@end

@interface ZWMenuBar : NSObject <NSMenuDelegate>
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic, strong) NSMenu *menu;
@property(nonatomic) uint64_t action;
@property(nonatomic, strong) NSImage *logo;
@property(nonatomic) uint64_t count;
@property(nonatomic) void *actionContext;
@property(nonatomic) void (*actionHandler)(void *, uint64_t);
@property(nonatomic, strong) NSTimer *animationTimer;
@property(nonatomic) NSTimeInterval animationStart;
@property(nonatomic) BOOL hasCachedCount;
@property(nonatomic) uint64_t cachedBadgeCount;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSImage *> *iconCache;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSImage *> *sourceIconCache;
- (NSImage *)imageForCount:(uint64_t)count;
@end
@implementation ZWMenuBar
- (void)animateSessionIcons {
    // Menu tracking runs its own loop, so the workspace cannot be relied on
    // to expire this snapshot while the native menu remains open.
    double phase = MAX(0, (NSProcessInfo.processInfo.systemUptime - self.animationStart) * 1000);
    CGFloat offset = phase < 480 ? (phase < 240 ? 3 : 1.5) * sin(fmod(phase, 240) / 240 * M_PI) : 0;
    for (NSMenuItem *candidate in self.menu.itemArray) if ([candidate isKindOfClass:ZWSessionMenuItem.class]) {
        ZWSessionMenuItem *item = (ZWSessionMenuItem *)candidate;
        if (item.bouncing) {
            if (phase >= 480) item.bouncing = NO;
            item.image = [item iconAtOffset:offset];
        }
    }
    if (phase >= 480) {
        [self.animationTimer invalidate];
        self.animationTimer = nil;
    }
}
- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    BOOL animate = NO;
    for (NSMenuItem *candidate in self.menu.itemArray) if ([candidate isKindOfClass:ZWSessionMenuItem.class] && ((ZWSessionMenuItem *)candidate).bouncing) animate = YES;
    if (!animate) return;
    [self.animationTimer invalidate];
    self.animationStart = NSProcessInfo.processInfo.systemUptime;
    __weak ZWMenuBar *weakSelf = self;
    self.animationTimer = [NSTimer timerWithTimeInterval:1.0/60 repeats:YES block:^(NSTimer *timer) { (void)timer; [weakSelf animateSessionIcons]; }];
    [NSRunLoop.mainRunLoop addTimer:self.animationTimer forMode:NSEventTrackingRunLoopMode];
}
- (void)menuDidClose:(NSMenu *)menu {
    (void)menu;
    [self.animationTimer invalidate];
    self.animationTimer = nil;
}
- (NSImage *)imageForCount:(uint64_t)count {
    NSString *label = ActivityBadgeLabel(count);
    NSDictionary *attributes = @{NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:8 weight:NSFontWeightMedium], NSForegroundColorAttributeName: NSColor.whiteColor};
    NSSize textSize = [label sizeWithAttributes:attributes];
    CGFloat badgeWidth = MAX(11, ceil(textSize.width) + 4);
    NSSize size = NSMakeSize(count ? 14 + badgeWidth + 1 : 21, 22);
    NSImage *logo = self.logo;
    NSImage *image = [NSImage imageWithSize:size flipped:NO drawingHandler:^BOOL(NSRect bounds) {
        (void)bounds;
        // AppIcon.png main alpha bounds: (63, 41)-(997, 984), top-left pixels.
        // Trim transparent padding while preserving the artwork and aspect ratio.
        NSRect source = NSMakeRect(logo.size.width * 63/1024.0, logo.size.height * 40/1024.0,
                                   logo.size.width * 934/1024.0, logo.size.height * 943/1024.0);
        CGFloat logoWidth = 21 * 934/943.0;
        [logo drawInRect:NSMakeRect((21 - logoWidth)/2, .5, logoWidth, 21) fromRect:source operation:NSCompositingOperationSourceOver fraction:1];
        if (count) {
            NSRect badge = NSMakeRect(14, 11, badgeWidth, 11);
            [[NSColor colorWithSRGBRed:1 green:59/255.0 blue:48/255.0 alpha:1] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:badge xRadius:5.5 yRadius:5.5] fill];
            NSPoint origin = NSMakePoint(NSMidX(badge) - textSize.width / 2, NSMidY(badge) - textSize.height / 2);
            [label drawAtPoint:origin withAttributes:attributes];
        }
        return YES;
    }];
    image.template = NO;
    return image;
}
- (void)clicked:(id)sender {
    NSEvent *event = NSApp.currentEvent;
    if (event.type == NSEventTypeRightMouseUp) {
        [NSMenu popUpContextMenu:self.menu withEvent:event forView:self.item.button];
    } else {
        [self open:sender];
    }
}
- (void)selectSession:(NSMenuItem *)sender {
    uint64_t token = [sender.representedObject unsignedLongLongValue];
    if (self.actionHandler) self.actionHandler(self.actionContext, token);
    else self.action = token;
}
- (void)toggleScratchpad:(id)sender {
    (void)sender;
    if (self.actionHandler) self.actionHandler(self.actionContext, ZW_MENU_ACTION_TOGGLE_SCRATCHPAD);
    else self.action = ZW_MENU_ACTION_TOGGLE_SCRATCHPAD;
}
- (void)quit:(id)sender { (void)sender; self.action = 2; }
- (void)open:(id)sender {
    (void)sender;
    [NSApp activateIgnoringOtherApps:YES];
    NSWindow *window = NSApp.mainWindow;
    if (!window) for (NSWindow *candidate in NSApp.windows) {
        if (candidate.canBecomeMainWindow) { window = candidate; break; }
    }
    [window deminiaturize:nil];
    [window makeKeyAndOrderFront:nil];
    if (self.actionHandler) self.actionHandler(self.actionContext, 1);
}
@end
static ZWMenuBar *menuBar;

bool zw_menu_bar_start(const unsigned char *bytes, size_t length) {
    if (!NSThread.isMainThread || !NSApp || !bytes || !length) return false;
    if (menuBar) return true;
    NSImage *logo = [[NSImage alloc] initWithData:[NSData dataWithBytes:bytes length:length]];
    if (!logo.valid) return false;
    ZWMenuBar *value = [ZWMenuBar new];
    value.logo = logo;
    value.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    if (!value.item.button) return false;
    value.item.button.image = [value imageForCount:0];
    value.item.button.imagePosition = NSImageOnly;
    value.item.button.toolTip = @"ZeroWork · 没有新活动的会话";
    [value.item.button setAccessibilityLabel:value.item.button.toolTip];
    value.menu = [NSMenu new];
    value.menu.delegate = value;
    value.item.button.target = value;
    value.item.button.action = @selector(clicked:);
    [value.item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    menuBar = value;
    NSApp.dockTile.badgeLabel = nil;
    return true;
}
void zw_menu_bar_set_action_handler(void *context, void (*handler)(void *, uint64_t)) {
    if (!NSThread.isMainThread || !menuBar) return;
    menuBar.actionContext = context;
    menuBar.actionHandler = handler;
}
void zw_menu_bar_stop(void) {
    if (!NSThread.isMainThread || !menuBar) return;
    [menuBar.animationTimer invalidate];
    [NSStatusBar.systemStatusBar removeStatusItem:menuBar.item];
    NSApp.dockTile.badgeLabel = nil;
    menuBar = nil;
}
bool zw_menu_bar_active(void) { return NSApp.isActive; }
static uint64_t zw_fnv1a(const unsigned char *bytes, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)bytes[i];
        h *= 1099511628211ULL;
    }
    return h;
}

void zw_menu_bar_trim_caches(void) {
    if (!NSThread.isMainThread || !menuBar) return;
    [menuBar.iconCache removeAllObjects];
    [menuBar.sourceIconCache removeAllObjects];
}

static _Atomic uint64_t g_zw_memory_pressure_epoch = 0;
static dispatch_source_t g_zw_memory_pressure_source = nil;

void zw_memory_pressure_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_zw_memory_pressure_source = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
            0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        if (g_zw_memory_pressure_source) {
            dispatch_source_set_event_handler(g_zw_memory_pressure_source, ^{
                atomic_fetch_add_explicit(&g_zw_memory_pressure_epoch, 1, memory_order_release);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (NSApp) {
                        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                                           location:NSZeroPoint
                                                      modifierFlags:0
                                                          timestamp:0
                                                       windowNumber:0
                                                            context:nil
                                                            subtype:0
                                                              data1:0
                                                              data2:0];
                        if (wake) [NSApp postEvent:wake atStart:NO];
                    }
                });
            });
            dispatch_resume(g_zw_memory_pressure_source);
        }
    });
}

uint64_t zw_memory_pressure_epoch(void) {
    return atomic_load_explicit(&g_zw_memory_pressure_epoch, memory_order_acquire);
}

void zw_menu_bar_update(uint64_t count) {
    if (!NSThread.isMainThread || !menuBar) return;
    menuBar.count = count;
    if (!menuBar.hasCachedCount || menuBar.cachedBadgeCount != count) {
        menuBar.hasCachedCount = YES;
        menuBar.cachedBadgeCount = count;
        menuBar.item.button.image = [menuBar imageForCount:count];
        // Both surfaces consume the same activity projection and clear together.
        NSApp.dockTile.badgeLabel = ActivityBadgeLabel(count);
        NSString *summary = count == 0 ? @"没有新活动的会话" : [NSString stringWithFormat:@"%llu 个会话有新活动", (unsigned long long)count];
        menuBar.item.button.toolTip = [@"ZeroWork · " stringByAppendingString:summary];
        [menuBar.item.button setAccessibilityLabel:menuBar.item.button.toolTip];
    }
    [menuBar.menu removeAllItems];
    NSMenuItem *heading = [[NSMenuItem alloc] initWithTitle:count ? @"活动会话" : @"没有新活动的会话" action:nil keyEquivalent:@""];
    [menuBar.menu addItem:heading];
}

void zw_menu_bar_add_session(uint64_t token, const unsigned char *title, size_t length, const unsigned char *svg, size_t svg_length, const unsigned char *rgba, size_t rgba_length, uint32_t tint, uint32_t backdrop, bool original, bool bouncing, bool current, const unsigned char *status, size_t status_length) {
    if (!NSThread.isMainThread || !menuBar || !title) return;
    NSString *name = [[NSString alloc] initWithBytes:title length:length encoding:NSUTF8StringEncoding];
    if (!name.length) name = @"会话";
    ZWSessionMenuItem *item = [[ZWSessionMenuItem alloc] initWithTitle:name action:@selector(selectSession:) keyEquivalent:@""];
    item.iconTint = tint;
    item.iconBackdrop = backdrop;
    item.originalColors = original;
    item.bouncing = bouncing;
    item.state = current ? NSControlStateValueOn : NSControlStateValueOff;
    if (status && status_length) item.toolTip = [[NSString alloc] initWithBytes:status length:status_length encoding:NSUTF8StringEncoding];
    {
        if (!menuBar.iconCache) menuBar.iconCache = [NSMutableDictionary dictionary];
        if (!menuBar.sourceIconCache) menuBar.sourceIconCache = [NSMutableDictionary dictionary];
        if (menuBar.iconCache.count > 128) [menuBar.iconCache removeAllObjects];
        if (menuBar.sourceIconCache.count > 64) [menuBar.sourceIconCache removeAllObjects];
        uint64_t srcHash = 0;
        BOOL hasRgba = (rgba && rgba_length == 72 * 72 * 4);
        BOOL hasSvg = (!hasRgba && svg && svg_length);
        if (hasRgba) srcHash = zw_fnv1a(rgba, rgba_length);
        else if (hasSvg) srcHash = zw_fnv1a(svg, svg_length);
        NSImage *source = nil;
        NSString *srcKey = (hasRgba || hasSvg) ? [NSString stringWithFormat:@"%c:%llx:%zu", hasRgba ? 'r' : 's', (unsigned long long)srcHash, hasRgba ? rgba_length : svg_length] : nil;
        if (srcKey) source = menuBar.sourceIconCache[srcKey];
        if (!source && hasRgba) {
            NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:72 pixelsHigh:72 bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bitmapFormat:NSBitmapFormatAlphaNonpremultiplied bytesPerRow:72*4 bitsPerPixel:32];
            if (rep) {
                memcpy(rep.bitmapData, rgba, rgba_length);
                source = [[NSImage alloc] initWithSize:NSMakeSize(14, 14)];
                [source addRepresentation:rep];
            }
            if (source.valid && srcKey) menuBar.sourceIconCache[srcKey] = source;
        } else if (!source && hasSvg) {
            source = [[NSImage alloc] initWithData:[NSData dataWithBytes:svg length:svg_length]];
            if (source.valid && srcKey) menuBar.sourceIconCache[srcKey] = source;
        }
        if (source.valid) {
            item.sourceIcon = source;
            item.iconColor = [NSColor colorWithSRGBRed:((tint >> 24) & 255)/255.0 green:((tint >> 16) & 255)/255.0 blue:((tint >> 8) & 255)/255.0 alpha:(tint & 255)/255.0];
            NSString *renderKey = [NSString stringWithFormat:@"%@:%x:%x:%d:%d", srcKey, tint, backdrop, (int)original, (int)bouncing];
            NSImage *rendered = menuBar.iconCache[renderKey];
            if (!rendered) {
                rendered = [item iconAtOffset:0];
                if (rendered) menuBar.iconCache[renderKey] = rendered;
            }
            item.image = rendered;
        }
    }
    item.target = menuBar;
    item.representedObject = @(token);
    [menuBar.menu addItem:item];
}
void zw_menu_bar_finish(void) {
    if (!NSThread.isMainThread || !menuBar) return;
    [menuBar.menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *scratchpad = [[NSMenuItem alloc] initWithTitle:@"临时笔记 (⌥⇧N)" action:@selector(toggleScratchpad:) keyEquivalent:@""];
    scratchpad.target = menuBar;
    [menuBar.menu addItem:scratchpad];
    [menuBar.menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"退出 ZeroWork" action:@selector(quit:) keyEquivalent:@""];
    quit.target = menuBar; [menuBar.menu addItem:quit];
}
uint64_t zw_menu_bar_take_action(void) {
    if (!NSThread.isMainThread || !menuBar) return 0;
    uint64_t action = menuBar.action;
    menuBar.action = 0;
    return action;
}

#ifdef ZW_MENU_BAR_TEST
// Read-only probe for the opt-in native test harness; absent from production.
size_t zw_menu_bar_snapshot(unsigned char *buffer, size_t capacity) {
    if (!NSThread.isMainThread || !menuBar || !buffer) return 0;
    NSMutableArray *rows = [NSMutableArray new];
    for (NSMenuItem *item in menuBar.menu.itemArray) {
        if (![item.representedObject isKindOfClass:NSNumber.class]) continue;
        ZWSessionMenuItem *session = (ZWSessionMenuItem *)item;
        [rows addObject:@{@"token":item.representedObject, @"title":item.title,
            @"current":@(item.state == NSControlStateValueOn), @"has_icon":@(item.image.valid),
            @"icon_tint":@(session.iconTint), @"icon_backdrop":@(session.iconBackdrop), @"original_colours":@(session.originalColors), @"bouncing":@(session.bouncing),
            @"icon_width":@(item.image.size.width), @"status":item.toolTip ?: @""}];
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"count":@(menuBar.count), @"dock_badge":NSApp.dockTile.badgeLabel ?: @"", @"foreground":@(NSApp.isActive), @"rows":rows} options:0 error:nil];
    if (!json || json.length > capacity) return 0;
    memcpy(buffer, json.bytes, json.length);
    return json.length;
}
#endif
