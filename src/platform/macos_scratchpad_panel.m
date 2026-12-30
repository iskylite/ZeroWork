#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#include <stdbool.h>
#include <stdint.h>

typedef void (*ZWScratchpadCallback)(void *ctx, int action, int value);

static const int kZWSpActionSlot = 1;
static const int kZWSpActionMode = 2;
static const int kZWSpActionArchive = 3;
static const int kZWSpActionClear = 4;
static const int kZWSpActionClose = 5;
static const int kZWSpActionResignHide = 6;
static const int kZWSpActionFrameChanged = 7;

static const CGFloat kZWSpHeaderHeight = 38.0;
static const NSUInteger kZWSpSlotCount = 5;

static NSColor *zw_sp_color(uint32_t rgba) {
    return [NSColor colorWithSRGBRed:((rgba >> 24) & 0xFF) / 255.0
                               green:((rgba >> 16) & 0xFF) / 255.0
                                blue:((rgba >> 8) & 0xFF) / 255.0
                               alpha:(rgba & 0xFF) / 255.0];
}

static NSColor *zw_sp_slot_color(NSUInteger idx) {
    static const uint32_t palette[5] = {
        0x387767FF,
        0x4C64ACFF,
        0xB07D2BFF,
        0x74618EFF,
        0x5B6670FF,
    };
    return zw_sp_color(palette[idx % 5]);
}

@class ZWScratchpadHeaderView;

@interface ZWScratchpadTintView : NSView
@end

@implementation ZWScratchpadTintView
- (NSView *)hitTest:(NSPoint)point {
    (void)point;
    return nil;
}
@end

@interface ZWScratchpadHeaderView : NSView
@property (nonatomic, strong) NSView *divider;
@property (nonatomic, strong) NSTrackingArea *cursorTrackingArea;
- (void)syncCursorForWindowPoint:(NSPoint)winPt;
- (void)syncCursorFromCurrentMouse;
@end

@interface ZWScratchpadTooltipPanel : NSPanel
@property (nonatomic, strong) NSView *containerView;
@property (nonatomic, strong) NSTextField *label;
- (void)applyThemeDark:(BOOL)dark surfaceColor:(NSColor *)surface fgColor:(NSColor *)fg borderColor:(NSColor *)border;
- (void)showText:(NSString *)text forView:(NSView *)anchorView relativeToWindow:(NSWindow *)parentWindow;
- (void)hideImmediately;
@end

@implementation ZWScratchpadTooltipPanel
- (instancetype)init {
    self = [super initWithContentRect:NSMakeRect(0, 0, 80, 26)
                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (!self) return nil;
    self.opaque = NO;
    self.backgroundColor = NSColor.clearColor;
    self.hasShadow = YES;
    self.ignoresMouseEvents = YES;
    self.releasedWhenClosed = NO;
    self.hidesOnDeactivate = NO;
    self.animationBehavior = NSWindowAnimationBehaviorNone;
    self.collectionBehavior =
        NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary |
        NSWindowCollectionBehaviorTransient |
        NSWindowCollectionBehaviorIgnoresCycle;

    NSView *container = [[NSView alloc] initWithFrame:self.contentView.bounds];
    container.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    container.wantsLayer = YES;
    container.layer.cornerRadius = 7.0;
    container.layer.masksToBounds = YES;
    container.layer.borderWidth = 0.75;
    self.contentView = container;
    self.containerView = container;

    NSTextField *label = [NSTextField labelWithString:@""];
    label.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    label.drawsBackground = NO;
    label.bordered = NO;
    label.selectable = NO;
    label.lineBreakMode = NSLineBreakByClipping;
    [container addSubview:label];
    self.label = label;
    self.alphaValue = 0.0;
    return self;
}

- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }

- (void)applyThemeDark:(BOOL)dark surfaceColor:(NSColor *)surface fgColor:(NSColor *)fg borderColor:(NSColor *)border {
    self.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    self.containerView.layer.backgroundColor = [surface colorWithAlphaComponent:0.97].CGColor;
    self.containerView.layer.borderColor = border.CGColor;
    self.label.textColor = fg;
}

- (void)showText:(NSString *)text forView:(NSView *)anchorView relativeToWindow:(NSWindow *)parentWindow {
    if (!text.length || !anchorView || !parentWindow) return;
    self.label.stringValue = text;
    [self.label sizeToFit];
    NSSize labelSize = self.label.frame.size;
    CGFloat w = ceil(labelSize.width) + 20.0;
    CGFloat h = MAX(26.0, ceil(labelSize.height) + 10.0);
    self.label.frame = NSMakeRect(floor((w - labelSize.width) * 0.5), floor((h - labelSize.height) * 0.5), labelSize.width, labelSize.height);

    NSRect anchorInWindow = [anchorView convertRect:anchorView.bounds toView:nil];
    NSRect anchorOnScreen = [parentWindow convertRectToScreen:anchorInWindow];
    CGFloat x = round(NSMidX(anchorOnScreen) - w * 0.5);
    CGFloat y = round(NSMinY(anchorOnScreen) - h - 6.0);

    NSScreen *screen = parentWindow.screen ?: NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    if (screen) {
        NSRect vis = screen.visibleFrame;
        CGFloat minX = NSMinX(vis) + 8.0;
        CGFloat maxX = NSMaxX(vis) - w - 8.0;
        if (maxX >= minX) {
            x = MAX(minX, MIN(maxX, x));
        }
        if (y < NSMinY(vis) + 8.0) {
            y = round(NSMaxY(anchorOnScreen) + 6.0);
        }
    }

    BOOL wasVisible = self.isVisible && self.alphaValue > 0.01;
    self.level = parentWindow.level + 1;
    [self setFrame:NSMakeRect(x, y, w, h) display:YES];
    [self orderWindow:NSWindowAbove relativeTo:parentWindow.windowNumber];
    if (wasVisible) {
        self.alphaValue = 1.0;
    } else {
        self.alphaValue = 0.0;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.10;
            self.animator.alphaValue = 1.0;
        } completionHandler:nil];
    }
}

- (void)hideImmediately {
    self.alphaValue = 0.0;
    [self orderOut:nil];
}
@end

@interface ZWScratchpadIconButton : NSButton
@property (nonatomic) BOOL isHovered;
@property (nonatomic) BOOL isPressed;
@property (nonatomic) BOOL isActive;
@property (nonatomic) BOOL darkTheme;
@property (nonatomic, copy) NSString *zwTipText;
@property (nonatomic, copy) void (^onHoverChanged)(NSView *sender, BOOL hovered);
@property (nonatomic, copy) void (^onPressBegin)(void);
@property (nonatomic, strong) NSColor *restTintColor;
@property (nonatomic, strong) NSColor *hoverTintColor;
@property (nonatomic, strong) NSColor *activeTintColor;
@property (nonatomic, strong) NSColor *hoverBgColor;
@property (nonatomic, strong) NSColor *pressedBgColor;
@property (nonatomic, strong) NSColor *activeBgColor;
@property (nonatomic, strong) NSTrackingArea *hoverTrackingArea;
- (void)setSymbolName:(NSString *)symbolName accessibilityDescription:(NSString *)desc;
- (void)updateVisualState;
- (void)clearInteractionState;
@end

@implementation ZWScratchpadIconButton
- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (!self) return nil;
    self.bordered = NO;
    self.title = @"";
    self.imagePosition = NSImageOnly;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 13.0;
    self.layer.masksToBounds = YES;
    self.restTintColor = NSColor.secondaryLabelColor;
    self.hoverTintColor = NSColor.labelColor;
    self.activeTintColor = NSColor.controlAccentColor;
    self.hoverBgColor = [NSColor colorWithWhite:0.5 alpha:0.14];
    self.pressedBgColor = [NSColor colorWithWhite:0.5 alpha:0.22];
    self.activeBgColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.14];
    return self;
}

- (void)setSymbolName:(NSString *)symbolName accessibilityDescription:(NSString *)desc {
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:13.0
                                                                                    weight:NSFontWeightMedium
                                                                                     scale:NSImageSymbolScaleMedium];
    NSImage *img = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:desc];
    if (img) {
        img = [img imageWithSymbolConfiguration:cfg] ?: img;
        img.template = YES;
    }
    self.image = img;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverTrackingArea) {
        [self removeTrackingArea:self.hoverTrackingArea];
    }
    self.hoverTrackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                          options:NSTrackingMouseEnteredAndExited |
                                                                  NSTrackingActiveAlways |
                                                                  NSTrackingInVisibleRect
                                                            owner:self
                                                         userInfo:nil];
    [self addTrackingArea:self.hoverTrackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    self.isHovered = YES;
    [self updateVisualState];
    [NSCursor.pointingHandCursor set];
    if (self.onHoverChanged) self.onHoverChanged(self, YES);
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.isHovered = NO;
    [self updateVisualState];
    if (self.onHoverChanged) self.onHoverChanged(self, NO);
    if ([self.superview isKindOfClass:ZWScratchpadHeaderView.class]) {
        [(ZWScratchpadHeaderView *)self.superview syncCursorFromCurrentMouse];
    }
}

- (void)mouseDown:(NSEvent *)event {
    if (self.onPressBegin) self.onPressBegin();
    self.isPressed = YES;
    [self updateVisualState];
    [super mouseDown:event];
    self.isPressed = NO;
    [self updateVisualState];
}

- (void)updateVisualState {
    NSColor *bg = NSColor.clearColor;
    if (self.isPressed) {
        bg = self.isActive
            ? [self.activeTintColor colorWithAlphaComponent:self.darkTheme ? 0.32 : 0.22]
            : self.pressedBgColor;
    } else if (self.isHovered) {
        bg = self.isActive
            ? [self.activeTintColor colorWithAlphaComponent:self.darkTheme ? 0.24 : 0.16]
            : self.hoverBgColor;
    } else if (self.isActive) {
        bg = self.activeBgColor;
    }
    self.layer.backgroundColor = bg.CGColor;
    self.contentTintColor = self.isActive
        ? self.activeTintColor
        : ((self.isHovered || self.isPressed) ? self.hoverTintColor : self.restTintColor);
}

- (void)clearInteractionState {
    self.isHovered = NO;
    self.isPressed = NO;
    [self updateVisualState];
}
@end

@interface ZWScratchpadSlotDot : NSButton
@property (nonatomic) NSUInteger slotIndex;
@property (nonatomic) BOOL slotActive;
@property (nonatomic) BOOL slotOccupied;
@property (nonatomic) BOOL darkTheme;
@property (nonatomic) BOOL isHovered;
@property (nonatomic, copy) NSString *zwTipText;
@property (nonatomic, copy) void (^onHoverChanged)(NSView *sender, BOOL hovered);
@property (nonatomic, copy) void (^onPressBegin)(void);
@property (nonatomic, strong) NSTrackingArea *hoverTrackingArea;
- (void)clearInteractionState;
@end

@implementation ZWScratchpadSlotDot
- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.pointingHandCursor];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.hoverTrackingArea) {
        [self removeTrackingArea:self.hoverTrackingArea];
    }
    self.hoverTrackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                          options:NSTrackingMouseEnteredAndExited |
                                                                  NSTrackingActiveAlways |
                                                                  NSTrackingInVisibleRect
                                                            owner:self
                                                         userInfo:nil];
    [self addTrackingArea:self.hoverTrackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    (void)event;
    self.isHovered = YES;
    [self setNeedsDisplay:YES];
    [NSCursor.pointingHandCursor set];
    if (self.onHoverChanged) self.onHoverChanged(self, YES);
}

- (void)mouseExited:(NSEvent *)event {
    (void)event;
    self.isHovered = NO;
    [self setNeedsDisplay:YES];
    if (self.onHoverChanged) self.onHoverChanged(self, NO);
    if ([self.superview isKindOfClass:ZWScratchpadHeaderView.class]) {
        [(ZWScratchpadHeaderView *)self.superview syncCursorFromCurrentMouse];
    }
}

- (void)mouseDown:(NSEvent *)event {
    if (self.onPressBegin) self.onPressBegin();
    [super mouseDown:event];
}

- (void)clearInteractionState {
    if (self.isHovered) {
        self.isHovered = NO;
        [self setNeedsDisplay:YES];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat cx = NSMidX(bounds);
    CGFloat cy = NSMidY(bounds);
    NSColor *color = zw_sp_slot_color(self.slotIndex);

    if (self.slotActive) {
        NSRect ringRect = NSMakeRect(cx - 8.0, cy - 8.0, 16, 16);
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:ringRect];
        ring.lineWidth = 1.5;
        [[color colorWithAlphaComponent:self.darkTheme ? 0.95 : 0.85] setStroke];
        [ring stroke];
    } else if (self.isHovered) {
        NSRect ringRect = NSMakeRect(cx - 8.0, cy - 8.0, 16, 16);
        NSBezierPath *ring = [NSBezierPath bezierPathWithOvalInRect:ringRect];
        ring.lineWidth = 1.25;
        [[color colorWithAlphaComponent:0.38] setStroke];
        [ring stroke];
    }

    NSRect dotRect = NSMakeRect(cx - 5.0, cy - 5.0, 10, 10);
    NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:dotRect];
    if (self.slotActive) {
        [color setFill];
        [dot fill];
    } else if (self.isHovered) {
        [[color colorWithAlphaComponent:self.slotOccupied ? 0.88 : 0.48] setFill];
        [dot fill];
    } else if (self.slotOccupied) {
        [[color colorWithAlphaComponent:0.72] setFill];
        [dot fill];
    } else {
        [[color colorWithAlphaComponent:0.26] setFill];
        [dot fill];
        dot.lineWidth = 1.0;
        [[color colorWithAlphaComponent:0.52] setStroke];
        [dot stroke];
    }
}
@end

@implementation ZWScratchpadHeaderView
- (BOOL)mouseDownCanMoveWindow {
    return YES;
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:NSCursor.arrowCursor];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.cursorTrackingArea) {
        [self removeTrackingArea:self.cursorTrackingArea];
    }
    self.cursorTrackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                           options:NSTrackingMouseEnteredAndExited |
                                                                   NSTrackingMouseMoved |
                                                                   NSTrackingCursorUpdate |
                                                                   NSTrackingActiveAlways |
                                                                   NSTrackingInVisibleRect
                                                             owner:self
                                                          userInfo:nil];
    [self addTrackingArea:self.cursorTrackingArea];
}

- (void)syncCursorForWindowPoint:(NSPoint)winPt {
    NSPoint local = [self convertPoint:winPt fromView:nil];
    if (!NSPointInRect(local, self.bounds)) return;
    for (NSView *sub in self.subviews) {
        if (!sub.hidden && [sub isKindOfClass:NSButton.class] && NSPointInRect(local, sub.frame)) {
            [NSCursor.pointingHandCursor set];
            return;
        }
    }
    [NSCursor.arrowCursor set];
}

- (void)syncCursorFromCurrentMouse {
    if (!self.window || !self.window.isVisible) return;
    NSPoint winPt = [self.window convertPointFromScreen:NSEvent.mouseLocation];
    [self syncCursorForWindowPoint:winPt];
}

- (void)mouseEntered:(NSEvent *)event {
    [self syncCursorForWindowPoint:event.locationInWindow];
}

- (void)mouseMoved:(NSEvent *)event {
    [self syncCursorForWindowPoint:event.locationInWindow];
}

- (void)cursorUpdate:(NSEvent *)event {
    [self syncCursorForWindowPoint:event.locationInWindow];
}

- (void)mouseDown:(NSEvent *)event {
    if (self.window) {
        [self.window performWindowDragWithEvent:event];
    }
}
@end

@interface ZWScratchpadPanel : NSPanel
@property (nonatomic, copy) void (^escapeHandler)(void);
@end

@implementation ZWScratchpadPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
- (void)cancelOperation:(id)sender {
    (void)sender;
    if (self.escapeHandler) {
        self.escapeHandler();
    } else {
        [super cancelOperation:sender];
    }
}
@end

@interface ZWScratchpadController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) ZWScratchpadPanel *panel;
@property (nonatomic, strong) NSVisualEffectView *effectView;
@property (nonatomic, strong) ZWScratchpadTintView *tintView;
@property (nonatomic, strong) ZWScratchpadHeaderView *headerView;
@property (nonatomic, strong) NSView *editorContainer;
@property (nonatomic, strong) NSArray<ZWScratchpadSlotDot *> *slotButtons;
@property (nonatomic, strong) ZWScratchpadIconButton *modeButton;
@property (nonatomic, strong) ZWScratchpadIconButton *archiveButton;
@property (nonatomic, strong) ZWScratchpadIconButton *clearButton;
@property (nonatomic, strong) ZWScratchpadIconButton *closeButton;
@property (nonatomic, strong) ZWScratchpadTooltipPanel *tooltipPanel;
@property (nonatomic, weak) NSView *hoveredTipAnchor;
@property (nonatomic) CFTimeInterval lastTooltipHideTime;
@property (nonatomic) int windowMode;
@property (nonatomic) uint8_t activeSlot;
@property (nonatomic) uint8_t occupiedMask;
@property (nonatomic) BOOL darkTheme;
@property (nonatomic) BOOL hasExplicitFrame;
@property (nonatomic) void *callbackContext;
@property (nonatomic) ZWScratchpadCallback callback;
- (void)applyWindowMode:(int)mode;
- (void)refreshModeButton;
- (void)refreshSlots;
- (void)clearHeaderHoverStates;
- (void)handleButtonHover:(NSView *)sender hovered:(BOOL)hovered;
- (void)showPendingTooltip;
- (void)hideTooltip;
@end

@implementation ZWScratchpadController
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.windowMode = 1;
    self.darkTheme = YES;

    NSRect initialFrame = NSMakeRect(0, 0, 420, 520);
    NSWindowStyleMask mask =
        NSWindowStyleMaskTitled |
        NSWindowStyleMaskFullSizeContentView |
        NSWindowStyleMaskResizable |
        NSWindowStyleMaskNonactivatingPanel;
    ZWScratchpadPanel *panel = [[ZWScratchpadPanel alloc] initWithContentRect:initialFrame
                                                                    styleMask:mask
                                                                      backing:NSBackingStoreBuffered
                                                                        defer:NO];
    panel.delegate = self;
    panel.titleVisibility = NSWindowTitleHidden;
    panel.titlebarAppearsTransparent = YES;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.hidesOnDeactivate = NO;
    panel.movable = YES;
    panel.movableByWindowBackground = NO;
    panel.acceptsMouseMovedEvents = YES;
    panel.minSize = NSMakeSize(320, 260);
    panel.releasedWhenClosed = NO;
    [panel standardWindowButton:NSWindowCloseButton].hidden = YES;
    [panel standardWindowButton:NSWindowMiniaturizeButton].hidden = YES;
    [panel standardWindowButton:NSWindowZoomButton].hidden = YES;
    self.panel = panel;

    NSVisualEffectView *effect = [[NSVisualEffectView alloc] initWithFrame:panel.contentView.bounds];
    effect.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    effect.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    effect.state = NSVisualEffectStateActive;
    effect.material = NSVisualEffectMaterialPopover;
    effect.wantsLayer = YES;
    effect.layer.cornerRadius = 14.0;
    effect.layer.masksToBounds = YES;
    effect.layer.borderWidth = 0.75;
    effect.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.16].CGColor;
    panel.contentView = effect;
    self.effectView = effect;

    ZWScratchpadTintView *tint = [[ZWScratchpadTintView alloc] initWithFrame:effect.bounds];
    tint.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    tint.wantsLayer = YES;
    tint.layer.backgroundColor = [NSColor colorWithWhite:0.15 alpha:0.78].CGColor;
    [effect addSubview:tint];
    self.tintView = tint;

    NSRect headerFrame = NSMakeRect(0, effect.bounds.size.height - kZWSpHeaderHeight, effect.bounds.size.width, kZWSpHeaderHeight);
    ZWScratchpadHeaderView *header = [[ZWScratchpadHeaderView alloc] initWithFrame:headerFrame];
    header.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [effect addSubview:header];
    self.headerView = header;

    NSView *divider = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, headerFrame.size.width, 0.5)];
    divider.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = [NSColor colorWithWhite:1.0 alpha:0.12].CGColor;
    [header addSubview:divider];
    header.divider = divider;

    ZWScratchpadTooltipPanel *tipPanel = [ZWScratchpadTooltipPanel new];
    [tipPanel applyThemeDark:YES
                surfaceColor:[NSColor colorWithWhite:0.16 alpha:0.96]
                     fgColor:[NSColor colorWithWhite:0.95 alpha:1.0]
                 borderColor:[NSColor colorWithWhite:1.0 alpha:0.16]];
    self.tooltipPanel = tipPanel;

    __weak ZWScratchpadController *weakSelf = self;
    void (^hoverHandler)(NSView *, BOOL) = ^(NSView *sender, BOOL hovered) {
        [weakSelf handleButtonHover:sender hovered:hovered];
    };
    void (^pressHandler)(void) = ^{
        [weakSelf hideTooltip];
    };

    NSMutableArray<ZWScratchpadSlotDot *> *dots = [NSMutableArray arrayWithCapacity:kZWSpSlotCount];
    for (NSUInteger i = 0; i < kZWSpSlotCount; ++i) {
        ZWScratchpadSlotDot *dot = [[ZWScratchpadSlotDot alloc] initWithFrame:NSMakeRect(12 + i * 22, 9, 20, 20)];
        dot.bordered = NO;
        dot.title = @"";
        dot.slotIndex = i;
        dot.tag = (NSInteger)i;
        dot.target = self;
        dot.action = @selector(onSlotClicked:);
        NSString *tip = [NSString stringWithFormat:@"便签 %lu", (unsigned long)(i + 1)];
        dot.zwTipText = tip;
        dot.toolTip = nil;
        dot.onHoverChanged = hoverHandler;
        dot.onPressBegin = pressHandler;
        [dot setAccessibilityLabel:tip];
        [dot setAccessibilityHelp:tip];
        [header addSubview:dot];
        [dots addObject:dot];
    }
    self.slotButtons = dots;

    ZWScratchpadIconButton *modeBtn = [self makeIconButton:@"pin.fill" toolTip:@"置顶悬浮（点击切换为贴在桌面）" action:@selector(onModeClicked:)];
    ZWScratchpadIconButton *archiveBtn = [self makeIconButton:@"tray.and.arrow.down" toolTip:@"转存到笔记库" action:@selector(onArchiveClicked:)];
    ZWScratchpadIconButton *clearBtn = [self makeIconButton:@"trash" toolTip:@"清空当前便签" action:@selector(onClearClicked:)];
    ZWScratchpadIconButton *closeBtn = [self makeIconButton:@"xmark" toolTip:@"关闭 (⌥⇧N)" action:@selector(onCloseClicked:)];
    modeBtn.onHoverChanged = hoverHandler;
    modeBtn.onPressBegin = pressHandler;
    archiveBtn.onHoverChanged = hoverHandler;
    archiveBtn.onPressBegin = pressHandler;
    clearBtn.onHoverChanged = hoverHandler;
    clearBtn.onPressBegin = pressHandler;
    closeBtn.onHoverChanged = hoverHandler;
    closeBtn.onPressBegin = pressHandler;

    modeBtn.frame = NSMakeRect(headerFrame.size.width - 126, 6, 26, 26);
    archiveBtn.frame = NSMakeRect(headerFrame.size.width - 96, 6, 26, 26);
    clearBtn.frame = NSMakeRect(headerFrame.size.width - 66, 6, 26, 26);
    closeBtn.frame = NSMakeRect(headerFrame.size.width - 36, 6, 26, 26);
    modeBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    archiveBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    clearBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;
    closeBtn.autoresizingMask = NSViewMinXMargin | NSViewMinYMargin;

    [header addSubview:modeBtn];
    [header addSubview:archiveBtn];
    [header addSubview:clearBtn];
    [header addSubview:closeBtn];
    self.modeButton = modeBtn;
    self.archiveButton = archiveBtn;
    self.clearButton = clearBtn;
    self.closeButton = closeBtn;

    NSRect editorFrame = NSMakeRect(0, 0, effect.bounds.size.width, effect.bounds.size.height - kZWSpHeaderHeight);
    NSView *editorContainer = [[NSView alloc] initWithFrame:editorFrame];
    editorContainer.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [effect addSubview:editorContainer];
    self.editorContainer = editorContainer;

    [self applyWindowMode:1];
    [self refreshSlots];
    [self refreshModeButton];
    [self positionDefaultFrame];
    return self;
}

- (ZWScratchpadIconButton *)makeIconButton:(NSString *)symbolName toolTip:(NSString *)toolTip action:(SEL)action {
    ZWScratchpadIconButton *btn = [[ZWScratchpadIconButton alloc] initWithFrame:NSMakeRect(0, 0, 26, 26)];
    btn.target = self;
    btn.action = action;
    btn.zwTipText = toolTip;
    btn.toolTip = nil;
    [btn setSymbolName:symbolName accessibilityDescription:toolTip];
    [btn setAccessibilityLabel:toolTip];
    [btn setAccessibilityHelp:toolTip];
    return btn;
}

- (void)positionDefaultFrame {
    NSScreen *screen = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    if (!screen) return;
    NSRect vis = screen.visibleFrame;
    NSSize size = self.panel.frame.size;
    CGFloat x = NSMaxX(vis) - size.width - 28.0;
    CGFloat y = NSMaxY(vis) - size.height - 44.0;
    [self.panel setFrameOrigin:NSMakePoint(MAX(NSMinX(vis) + 12, x), MAX(NSMinY(vis) + 12, y))];
}

- (void)applyWindowMode:(int)mode {
    self.windowMode = mode;
    if (mode == 0) {
        // Transient: floats above all apps/spaces, dismisses on resign key.
        self.panel.level = NSFloatingWindowLevel;
        self.panel.collectionBehavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary |
            NSWindowCollectionBehaviorTransient;
    } else if (mode == 2) {
        // Desktop sticky: sits immediately above wallpaper and below normal windows.
        self.panel.level = (NSWindowLevel)(CGWindowLevelForKey(kCGDesktopWindowLevelKey) + 1);
        self.panel.collectionBehavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorStationary |
            NSWindowCollectionBehaviorIgnoresCycle;
    } else {
        // Floating: pinned above normal windows across spaces.
        self.panel.level = NSFloatingWindowLevel;
        self.panel.collectionBehavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary;
    }
    [self refreshModeButton];
}

- (void)refreshModeButton {
    NSString *symbol = @"pin.fill";
    NSString *tip = @"置顶悬浮（点击切换为贴在桌面）";
    BOOL active = YES;
    if (self.windowMode == 0) {
        symbol = @"pin.slash";
        tip = @"随叫随退（点击切换为置顶悬浮）";
        active = NO;
    } else if (self.windowMode == 2) {
        symbol = @"menubar.dock.rectangle";
        tip = @"贴在桌面（点击切换为随叫随退）";
        active = YES;
    }
    self.modeButton.title = @"";
    self.modeButton.isActive = active;
    [self.modeButton setSymbolName:symbol accessibilityDescription:tip];
    self.modeButton.zwTipText = tip;
    self.modeButton.toolTip = nil;
    [self.modeButton setAccessibilityLabel:tip];
    [self.modeButton setAccessibilityHelp:tip];
    [self.modeButton updateVisualState];
}

- (NSString *)tooltipTextForView:(NSView *)view {
    if ([view isKindOfClass:ZWScratchpadIconButton.class]) {
        return ((ZWScratchpadIconButton *)view).zwTipText;
    }
    if ([view isKindOfClass:ZWScratchpadSlotDot.class]) {
        return ((ZWScratchpadSlotDot *)view).zwTipText;
    }
    return nil;
}

- (BOOL)isAnchorHovered:(NSView *)view {
    if ([view isKindOfClass:ZWScratchpadIconButton.class]) {
        return ((ZWScratchpadIconButton *)view).isHovered;
    }
    if ([view isKindOfClass:ZWScratchpadSlotDot.class]) {
        return ((ZWScratchpadSlotDot *)view).isHovered;
    }
    return NO;
}

- (void)handleButtonHover:(NSView *)sender hovered:(BOOL)hovered {
    if (!hovered) {
        if (self.hoveredTipAnchor == sender) {
            [self hideTooltip];
        }
        return;
    }
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(showPendingTooltip) object:nil];
    self.hoveredTipAnchor = sender;
    if (!self.panel.isVisible) return;
    CFTimeInterval now = CACurrentMediaTime();
    BOOL warm = (self.tooltipPanel.isVisible && self.tooltipPanel.alphaValue > 0.01) ||
        (self.lastTooltipHideTime > 0 && (now - self.lastTooltipHideTime) < 0.20);
    if (warm) {
        [self showPendingTooltip];
    } else {
        [self performSelector:@selector(showPendingTooltip) withObject:nil afterDelay:0.25 inModes:@[NSRunLoopCommonModes]];
    }
}

- (void)showPendingTooltip {
    NSView *anchor = self.hoveredTipAnchor;
    if (!anchor || !self.panel.isVisible || ![self isAnchorHovered:anchor]) return;
    NSString *text = [self tooltipTextForView:anchor];
    if (!text.length) return;
    [self.tooltipPanel showText:text forView:anchor relativeToWindow:self.panel];
}

- (void)hideTooltip {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(showPendingTooltip) object:nil];
    self.hoveredTipAnchor = nil;
    if (self.tooltipPanel.isVisible) {
        self.lastTooltipHideTime = CACurrentMediaTime();
    }
    [self.tooltipPanel hideImmediately];
}

- (void)clearHeaderHoverStates {
    [self hideTooltip];
    for (ZWScratchpadSlotDot *dot in self.slotButtons) {
        [dot clearInteractionState];
    }
    [self.modeButton clearInteractionState];
    [self.archiveButton clearInteractionState];
    [self.clearButton clearInteractionState];
    [self.closeButton clearInteractionState];
}

- (void)refreshSlots {
    for (ZWScratchpadSlotDot *dot in self.slotButtons) {
        dot.slotActive = (dot.slotIndex == self.activeSlot);
        dot.slotOccupied = ((self.occupiedMask & (1u << dot.slotIndex)) != 0);
        dot.darkTheme = self.darkTheme;
        [dot setNeedsDisplay:YES];
    }
}

- (void)onSlotClicked:(NSButton *)sender {
    if (self.callback) self.callback(self.callbackContext, kZWSpActionSlot, (int)sender.tag);
}

- (void)onModeClicked:(id)sender {
    (void)sender;
    int next = (self.windowMode + 1) % 3;
    [self applyWindowMode:next];
    if (self.callback) self.callback(self.callbackContext, kZWSpActionMode, next);
}

- (void)onArchiveClicked:(id)sender {
    (void)sender;
    if (self.callback) self.callback(self.callbackContext, kZWSpActionArchive, (int)self.activeSlot);
}

- (void)onClearClicked:(id)sender {
    (void)sender;
    if (self.callback) self.callback(self.callbackContext, kZWSpActionClear, (int)self.activeSlot);
}

- (void)onCloseClicked:(id)sender {
    (void)sender;
    [self clearHeaderHoverStates];
    [self.panel orderOut:nil];
    if (self.callback) self.callback(self.callbackContext, kZWSpActionClose, 0);
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    [self hideTooltip];
    if (self.windowMode == 0 && self.panel.isVisible) {
        [self clearHeaderHoverStates];
        [self.panel orderOut:nil];
        if (self.callback) self.callback(self.callbackContext, kZWSpActionResignHide, 0);
    }
}

- (void)emitFrameChanged {
    if (self.callback) self.callback(self.callbackContext, kZWSpActionFrameChanged, 0);
}

- (void)windowWillMove:(NSNotification *)notification {
    (void)notification;
    [self hideTooltip];
}

- (void)windowDidMove:(NSNotification *)notification {
    (void)notification;
    [self hideTooltip];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(emitFrameChanged) object:nil];
    [self performSelector:@selector(emitFrameChanged) withObject:nil afterDelay:0.35];
}

- (void)windowWillStartLiveResize:(NSNotification *)notification {
    (void)notification;
    [self hideTooltip];
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
    (void)notification;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(emitFrameChanged) object:nil];
    [self emitFrameChanged];
}
@end

static ZWScratchpadController *g_scratchpad = nil;

void *zw_scratchpad_panel_create(void) {
    if (!NSThread.isMainThread) return NULL;
    if (!g_scratchpad) {
        g_scratchpad = [ZWScratchpadController new];
        __weak ZWScratchpadController *weakCtrl = g_scratchpad;
        g_scratchpad.panel.escapeHandler = ^{
            ZWScratchpadController *ctrl = weakCtrl;
            if (!ctrl) return;
            if (ctrl.windowMode == 0 && ctrl.panel.isVisible) {
                [ctrl.panel orderOut:nil];
                if (ctrl.callback) ctrl.callback(ctrl.callbackContext, kZWSpActionResignHide, 0);
            }
        };
    }
    return (__bridge void *)g_scratchpad;
}

void zw_scratchpad_panel_destroy(void) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:g_scratchpad selector:@selector(emitFrameChanged) object:nil];
    [g_scratchpad hideTooltip];
    [g_scratchpad.tooltipPanel close];
    g_scratchpad.tooltipPanel = nil;
    g_scratchpad.callback = NULL;
    g_scratchpad.callbackContext = NULL;
    g_scratchpad.panel.escapeHandler = nil;
    g_scratchpad.panel.delegate = nil;
    [g_scratchpad.panel orderOut:nil];
    [g_scratchpad.panel close];
    g_scratchpad = nil;
}

void zw_scratchpad_panel_set_callback(void *ctx, ZWScratchpadCallback cb) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    g_scratchpad.callbackContext = ctx;
    g_scratchpad.callback = cb;
}

void *zw_scratchpad_panel_editor_view(void) {
    if (!NSThread.isMainThread || !g_scratchpad) return NULL;
    return (__bridge void *)g_scratchpad.editorContainer;
}

void zw_scratchpad_panel_show(bool activate) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    [g_scratchpad clearHeaderHoverStates];
    if (activate) {
        [g_scratchpad.panel makeKeyAndOrderFront:nil];
    } else {
        [g_scratchpad.panel orderFrontRegardless];
    }
    [g_scratchpad.panel invalidateCursorRectsForView:g_scratchpad.headerView];
}

void zw_scratchpad_panel_hide(void) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    [NSObject cancelPreviousPerformRequestsWithTarget:g_scratchpad selector:@selector(emitFrameChanged) object:nil];
    [g_scratchpad emitFrameChanged];
    [g_scratchpad clearHeaderHoverStates];
    [g_scratchpad.panel orderOut:nil];
}

bool zw_scratchpad_panel_is_visible(void) {
    if (!NSThread.isMainThread || !g_scratchpad) return false;
    return g_scratchpad.panel.isVisible;
}

bool zw_scratchpad_panel_is_key(void) {
    if (!NSThread.isMainThread || !g_scratchpad) return false;
    return g_scratchpad.panel.isKeyWindow;
}

bool zw_scratchpad_copy_clipboard(const uint8_t *bytes, size_t len) {
    if (!NSThread.isMainThread || !bytes || len == 0) return false;
    NSString *text = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    if (!text) return false;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    return [pb setString:text forType:NSPasteboardTypeString];
}

void zw_scratchpad_panel_set_mode(int mode) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    [g_scratchpad applyWindowMode:mode];
}

void zw_scratchpad_panel_set_slots(uint8_t active_slot, uint8_t occupied_mask) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    g_scratchpad.activeSlot = active_slot;
    g_scratchpad.occupiedMask = occupied_mask;
    [g_scratchpad refreshSlots];
}

void zw_scratchpad_panel_set_theme(
    bool dark,
    uint32_t surface_rgba,
    uint32_t fg_rgba,
    uint32_t fg_muted_rgba,
    uint32_t border_rgba,
    uint32_t accent_rgba,
    uint32_t hover_rgba,
    uint32_t pressed_rgba
) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    g_scratchpad.darkTheme = dark;
    g_scratchpad.effectView.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    g_scratchpad.effectView.material = dark ? NSVisualEffectMaterialHUDWindow : NSVisualEffectMaterialPopover;
    NSColor *surface = zw_sp_color(surface_rgba);
    NSColor *border = zw_sp_color(border_rgba);
    g_scratchpad.tintView.layer.backgroundColor = surface.CGColor;
    g_scratchpad.effectView.layer.borderColor = border.CGColor;
    g_scratchpad.headerView.divider.layer.backgroundColor = border.CGColor;
    NSColor *fg = zw_sp_color(fg_rgba);
    NSColor *fgMuted = zw_sp_color(fg_muted_rgba);
    NSColor *accent = zw_sp_color(accent_rgba);
    NSColor *hover = zw_sp_color(hover_rgba);
    NSColor *pressed = zw_sp_color(pressed_rgba);
    NSColor *activeBg = [accent colorWithAlphaComponent:dark ? 0.18 : 0.12];
    [g_scratchpad.tooltipPanel applyThemeDark:dark surfaceColor:surface fgColor:fg borderColor:border];
    NSArray<ZWScratchpadIconButton *> *buttons = @[
        g_scratchpad.modeButton,
        g_scratchpad.archiveButton,
        g_scratchpad.clearButton,
        g_scratchpad.closeButton,
    ];
    for (ZWScratchpadIconButton *btn in buttons) {
        btn.darkTheme = dark;
        btn.restTintColor = fgMuted;
        btn.hoverTintColor = fg;
        btn.activeTintColor = accent;
        btn.hoverBgColor = hover;
        btn.pressedBgColor = pressed;
        btn.activeBgColor = activeBg;
        [btn updateVisualState];
    }
    [g_scratchpad refreshSlots];
}

bool zw_scratchpad_panel_get_frame(double *x, double *y, double *w, double *h) {
    if (!NSThread.isMainThread || !g_scratchpad) return false;
    NSRect f = g_scratchpad.panel.frame;
    if (x) *x = f.origin.x;
    if (y) *y = f.origin.y;
    if (w) *w = f.size.width;
    if (h) *h = f.size.height;
    return true;
}

void zw_scratchpad_panel_set_frame(double x, double y, double w, double h) {
    if (!NSThread.isMainThread || !g_scratchpad) return;
    NSRect desired = NSMakeRect(x, y, MAX(320.0, w), MAX(260.0, h));
    BOOL visibleOnAnyScreen = NO;
    for (NSScreen *screen in NSScreen.screens) {
        if (NSIntersectsRect(screen.visibleFrame, desired)) {
            visibleOnAnyScreen = YES;
            break;
        }
    }
    if (visibleOnAnyScreen) {
        [g_scratchpad.panel setFrame:desired display:YES];
    } else {
        [g_scratchpad positionDefaultFrame];
    }
}
