#import <AppKit/AppKit.h>
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

typedef void (*zw_tab_drag_move_cb)(
    void *ctx,
    uint32_t target_window_number,
    float local_x,
    float local_y,
    float screen_x,
    float screen_y
);

typedef void (*zw_tab_drag_end_cb)(
    void *ctx,
    uint32_t target_window_number,
    float local_x,
    float local_y,
    float screen_x,
    float screen_y,
    bool cancelled
);

static NSPanel *g_drag_panel = nil;
static id g_local_monitor = nil;
static id g_global_monitor = nil;
static zw_tab_drag_move_cb g_on_move = NULL;
static zw_tab_drag_end_cb g_on_end = NULL;
static void *g_ctx = NULL;
static bool g_active = false;
static CGFloat g_panel_w = 180;
static CGFloat g_panel_h = 32;

static void zw_tab_drag_resolve_target(
    NSPoint screen_point,
    uint32_t *out_win_num,
    float *out_local_x,
    float *out_local_y
) {
    *out_win_num = 0;
    *out_local_x = 0;
    *out_local_y = 0;
    NSInteger below = g_drag_panel ? g_drag_panel.windowNumber : 0;
    NSInteger hit = [NSWindow windowNumberAtPoint:screen_point belowWindowWithWindowNumber:below];
    if (hit <= 0) return;
    NSWindow *win = [NSApp windowWithWindowNumber:hit];
    if (!win || !win.contentView) return;
    NSPoint win_pt = [win convertPointFromScreen:screen_point];
    NSPoint view_pt = [win.contentView convertPoint:win_pt fromView:nil];
    CGFloat h = win.contentView.bounds.size.height;
    *out_win_num = (uint32_t)hit;
    *out_local_x = (float)view_pt.x;
    *out_local_y = (float)(h - view_pt.y);
}

static void zw_tab_drag_position_panel(NSPoint screen_point) {
    if (!g_drag_panel) return;
    NSPoint origin = NSMakePoint(screen_point.x - g_panel_w * 0.5, screen_point.y - g_panel_h * 0.5);
    [g_drag_panel setFrameOrigin:origin];
}

static void zw_tab_drag_finish(bool cancelled) {
    if (!g_active) return;
    g_active = false;
    if (g_local_monitor) {
        [NSEvent removeMonitor:g_local_monitor];
        g_local_monitor = nil;
    }
    if (g_global_monitor) {
        [NSEvent removeMonitor:g_global_monitor];
        g_global_monitor = nil;
    }
    NSPoint screen_point = [NSEvent mouseLocation];
    uint32_t win_num = 0;
    float local_x = 0, local_y = 0;
    zw_tab_drag_resolve_target(screen_point, &win_num, &local_x, &local_y);
    if (g_drag_panel) {
        [g_drag_panel orderOut:nil];
        g_drag_panel = nil;
    }
    zw_tab_drag_end_cb on_end = g_on_end;
    void *ctx = g_ctx;
    g_on_move = NULL;
    g_on_end = NULL;
    g_ctx = NULL;
    if (on_end) {
        on_end(ctx, win_num, local_x, local_y, (float)screen_point.x, (float)screen_point.y, cancelled);
    }
}

static void zw_tab_drag_update(void) {
    if (!g_active) return;
    NSPoint screen_point = [NSEvent mouseLocation];
    zw_tab_drag_position_panel(screen_point);
    uint32_t win_num = 0;
    float local_x = 0, local_y = 0;
    zw_tab_drag_resolve_target(screen_point, &win_num, &local_x, &local_y);
    if (g_on_move) {
        g_on_move(g_ctx, win_num, local_x, local_y, (float)screen_point.x, (float)screen_point.y);
    }
}

bool zw_tab_drag_begin(
    const char *title_utf8,
    size_t title_len,
    zw_tab_drag_move_cb on_move,
    zw_tab_drag_end_cb on_end,
    void *ctx
) {
    if (g_active || !on_end) return false;
    NSString *title = nil;
    if (title_utf8 && title_len > 0) {
        title = [[NSString alloc] initWithBytes:title_utf8 length:title_len encoding:NSUTF8StringEncoding];
    }
    if (!title || title.length == 0) title = @"Session";

    NSFont *font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    NSSize text_size = [title sizeWithAttributes:@{ NSFontAttributeName: font }];
    g_panel_w = MIN(MAX(text_size.width + 28.0, 96.0), 260.0);
    g_panel_h = 30.0;

    NSPoint screen_point = [NSEvent mouseLocation];
    NSRect frame = NSMakeRect(screen_point.x - g_panel_w * 0.5, screen_point.y - g_panel_h * 0.5, g_panel_w, g_panel_h);
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.ignoresMouseEvents = YES;
    panel.level = NSStatusWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorTransient;
    panel.hidesOnDeactivate = NO;

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, g_panel_w, g_panel_h)];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 8.0;
    bg.layer.masksToBounds = YES;
    bg.layer.borderWidth = 1.0;
    bg.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.22] CGColor];

    NSTextField *label = [NSTextField labelWithString:title];
    label.font = font;
    label.textColor = [NSColor labelColor];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.alignment = NSTextAlignmentCenter;
    label.frame = NSMakeRect(12.0, (g_panel_h - 17.0) * 0.5, g_panel_w - 24.0, 17.0);
    [bg addSubview:label];
    panel.contentView = bg;

    g_drag_panel = panel;
    g_on_move = on_move;
    g_on_end = on_end;
    g_ctx = ctx;
    g_active = true;
    [panel orderFrontRegardless];

    NSEventMask local_mask = NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp | NSEventMaskKeyDown;
    g_local_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:local_mask handler:^NSEvent *(NSEvent *event) {
        if (!g_active) return event;
        if (event.type == NSEventTypeKeyDown && event.keyCode == 53) {
            zw_tab_drag_finish(true);
            return nil;
        }
        if (event.type == NSEventTypeLeftMouseUp) {
            zw_tab_drag_finish(false);
            return nil;
        }
        if (event.type == NSEventTypeLeftMouseDragged) {
            zw_tab_drag_update();
            return nil;
        }
        return event;
    }];

    NSEventMask global_mask = NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp;
    g_global_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:global_mask handler:^(NSEvent *event) {
        if (!g_active) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!g_active) return;
            if (event.type == NSEventTypeLeftMouseUp) {
                zw_tab_drag_finish(false);
            } else if (event.type == NSEventTypeLeftMouseDragged) {
                zw_tab_drag_update();
            }
        });
    }];

    zw_tab_drag_update();
    return true;
}

void zw_tab_drag_cancel(void) {
    zw_tab_drag_finish(true);
}

bool zw_window_set_top_left(uint32_t window_number, float screen_x, float screen_y) {
    NSWindow *win = [NSApp windowWithWindowNumber:window_number];
    if (!win) return false;
    NSRect frame = win.frame;
    NSScreen *screen = nil;
    NSPoint pt = NSMakePoint(screen_x, screen_y);
    for (NSScreen *candidate in [NSScreen screens]) {
        if (NSPointInRect(pt, candidate.frame)) {
            screen = candidate;
            break;
        }
    }
    if (!screen) screen = win.screen ?: [NSScreen mainScreen];
    CGFloat x = screen_x - frame.size.width * 0.25;
    CGFloat y = screen_y - 24.0;
    if (screen) {
        NSRect vis = screen.visibleFrame;
        x = MIN(MAX(x, vis.origin.x), NSMaxX(vis) - frame.size.width);
        y = MIN(MAX(y, vis.origin.y + frame.size.height), NSMaxY(vis));
    }
    [win setFrameTopLeftPoint:NSMakePoint(x, y)];
    return true;
}
