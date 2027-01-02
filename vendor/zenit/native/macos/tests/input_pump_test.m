// In-process AppKit regression: no global CGEvents, input-source changes, or
// timing sleeps. The real bridge/pump runs against a deterministic input
// context; the client document is advanced only at the SDK dispatch boundary.
#import "../window_bridge.m"
#include "empty_a11y.inc"
#include "no_render_copy.inc"
#include <assert.h>

static NSMutableString *document;
static BOOL liveFrameEnabled;
static BOOL textOffsetsUnavailable;
static BOOL reverseTextOffsetsUnavailable;
static NSRect liveFrame;
static uint32_t queriedStart, queriedEnd;
uint64_t zenit_text_input_length(uint32_t wid) { return document.length; }
int zenit_text_input_copy(uint32_t wid, uint64_t start, char *buf, int len) {
    NSData *bytes = [document dataUsingEncoding:NSUTF8StringEncoding];
    if (start > bytes.length) return 0;
    NSUInteger count = MIN((NSUInteger)len, bytes.length - start);
    memcpy(buf, (const char *)bytes.bytes + start, count);
    return (int)count;
}
int zenit_text_input_selection(uint32_t wid, uint32_t *start, uint32_t *end, uint32_t *caret) {
    *start = *end = *caret = (uint32_t)document.length;
    return 1;
}
int zenit_text_input_frame(uint32_t wid, uint32_t start, uint32_t end,
                           float *x, float *y, float *width, float *height) {
    if (!liveFrameEnabled) return 0;
    queriedStart = start;
    queriedEnd = end;
    *x = liveFrame.origin.x; *y = liveFrame.origin.y;
    *width = liveFrame.size.width; *height = liveFrame.size.height;
    return 1;
}
int zenit_text_input_range_at_point(uint32_t wid, float x, float y,
                                    uint32_t *start, uint32_t *end) { return 0; }
uint64_t zenit_text_input_utf16_for_utf8(uint32_t wid, uint64_t offset) { return reverseTextOffsetsUnavailable ? ZENIT_TEXT_OFFSET_INVALID : offset; }
uint64_t zenit_text_input_utf8_for_utf16(uint32_t wid, uint64_t offset) { return textOffsetsUnavailable ? ZENIT_TEXT_OFFSET_INVALID : offset; }

@interface PumpInputContext : NSTextInputContext
@property NSUInteger calls;
@property BOOL compose;
@property (strong) NSMutableArray<NSNumber *> *selections;
@end
@implementation PumpInputContext
- (BOOL)handleEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown) return NO;
    self.calls++;
    [self.selections addObject:@(self.client.selectedRange.location)];
    if (self.compose) {
        [self.client setMarkedText:event.characters selectedRange:NSMakeRange(1, 0)
                  replacementRange:NSMakeRange(NSNotFound, 0)];
    } else {
        [self.client insertText:event.characters replacementRange:NSMakeRange(NSNotFound, 0)];
    }
    return YES;
}
@end

@interface CompositionCommandContext : NSTextInputContext
@property NSUInteger calls;
@end
@implementation CompositionCommandContext
- (BOOL)handleEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown) return NO;
    self.calls++;
    if (event.keyCode == 53) {
        if (self.client.hasMarkedText) {
            [self.client setMarkedText:@"" selectedRange:NSMakeRange(0, 0)
                      replacementRange:NSMakeRange(NSNotFound, 0)];
        } else [self.client doCommandBySelector:@selector(cancelOperation:)];
    } else {
        if (self.client.hasMarkedText) {
            [self.client insertText:@"你" replacementRange:NSMakeRange(NSNotFound, 0)];
        } else [self.client doCommandBySelector:@selector(insertNewline:)];
    }
    return YES;
}
@end

@interface ForeignProbeWindow : NSWindow
@property NSUInteger receivedKeys;
@property unsigned short lastKeyCode;
@property NSUInteger receivedClicks;
@end
@implementation ForeignProbeWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (void)sendEvent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown) {
        self.receivedKeys++;
        self.lastKeyCode = event.keyCode;
    } else if (event.type == NSEventTypeLeftMouseDown) {
        self.receivedClicks++;
    }
}
@end

static NSEvent *key(WindowWrapper *w, NSString *text, unsigned short code) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:0 timestamp:0 windowNumber:w.window.windowNumber context:nil
        characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:code];
}
static NSEvent *click(WindowWrapper *w, NSEventType type) {
    return [NSEvent mouseEventWithType:type location:NSMakePoint(120, 120)
        modifierFlags:0 timestamp:0 windowNumber:w.window.windowNumber context:nil
        eventNumber:0 clickCount:1 pressure:1];
}
static NSEvent *systemKey(unsigned short code) {
    // IMK consumes the low-level keyboard payload. keyEventWithType: alone
    // has no CGEvent and exercises AppKit's literal fallback instead.
    CGEventRef raw = CGEventCreateKeyboardEvent(NULL, code, true);
    CGEventSetFlags(raw, 0);
    NSEvent *event = [NSEvent eventWithCGEvent:raw];
    CFRelease(raw);
    return event;
}
static void enqueue(NSArray<NSEvent *> *events) {
    for (NSEvent *event in events.reverseObjectEnumerator) [NSApp postEvent:event atStart:YES];
}
static void dispatchToClient(WindowWrapper *w) {
    // This models SDK -> Cx: clicking enables the logical text client, and
    // applying text updates the selection queried by the next native key.
    if (w.mouseButtonQueue.count) macos_set_text_input_enabled((__bridge void *)w, 1);
    for (ZenitTextEventPacket *packet in w.inputTextQueue) [document appendString:packet.text];
    [w.mouseButtonQueue removeAllObjects];
    [w.mouseMoveQueue removeAllObjects];
    [w.keyEventQueue removeAllObjects];
    [w.inputTextQueue removeAllObjects];
    [w.imePreeditQueue removeAllObjects];
    [w.imeCommitQueue removeAllObjects];
    w.hasImePreedit = w.hasImeCommit = NO;
}

static void verifyCompositionCommandOwnership(WindowWrapper *w) {
    NSTextInputContext *previous = w.metalView.zenitInputContext;
    CompositionCommandContext *context = [[CompositionCommandContext alloc] initWithClient:w.metalView];
    w.metalView.zenitInputContext = context;
    w.lastKeyboardInputSource = context.selectedKeyboardInputSource;
    macos_set_text_input_enabled((__bridge void *)w, 1);
    for (NSNumber *codeValue in @[@36, @76, @53]) {
        unsigned short code = codeValue.unsignedShortValue;
        NSString *text = code == 53 ? @"\x1b" : @"\r";
        context.calls = 0;
        [w.metalView setMarkedText:@"ni" selectedRange:NSMakeRange(2, 0)
                 replacementRange:NSMakeRange(NSNotFound, 0)];
        dispatchToClient(w);
        enqueue(@[key(w, text, code)]);
        for (int i = 0; i < 16 && context.calls == 0; i++) pumpAppEventsWithTimeout(0);
        assert(context.calls == 1 && !w.metalView.hasMarkedText);
        // The native callback has ended composition before the SDK drains
        // the queues. No raw command may survive to submit/close the editor.
        assert(w.keyEventQueue.count == 0);
        if (code == 53) {
            assert(w.imeCommitQueue.count == 0 && w.imePreeditQueue.count == 1);
            assert(w.imePreeditQueue.firstObject.text.length == 0);
        } else {
            assert(w.imeCommitQueue.count == 1);
            assert([w.imeCommitQueue.firstObject.text isEqualToString:@"你"]);
        }
        dispatchToClient(w);
        // A later physical press without composition still reaches widgets,
        // and Return is no longer duplicated by a post-IME re-bridge.
        enqueue(@[key(w, text, code)]);
        for (int i = 0; i < 16 && context.calls == 1; i++) pumpAppEventsWithTimeout(0);
        assert(context.calls == 2 && w.keyEventQueue.count == 1);
        dispatchToClient(w);
        NSEvent *up = [NSEvent keyEventWithType:NSEventTypeKeyUp location:NSZeroPoint
            modifierFlags:0 timestamp:0 windowNumber:w.window.windowNumber context:nil
            characters:text charactersIgnoringModifiers:text isARepeat:NO keyCode:code];
        enqueue(@[up]);
        for (int i = 0; i < 16 && w.keyEventQueue.count == 0; i++) pumpAppEventsWithTimeout(0);
        assert(w.keyEventQueue.count == 1);
        KeyEventPacket packet;
        [w.keyEventQueue.firstObject getValue:&packet];
        assert(packet.keycode == code && !packet.pressed);
        dispatchToClient(w);
    }
    w.metalView.zenitInputContext = previous;
    w.lastKeyboardInputSource = previous.selectedKeyboardInputSource;
    fprintf(stderr, "PASS: IME Return/Enter/Escape commands are consumed before composition ends; later presses and key-up remain\n");
}

// AppKit can publish the new source only after handling its first composing
// key. The next key must not discard that already accepted first letter.
@interface SourceTransitionInputContext : NSTextInputContext
@property (nonatomic, copy) NSString *reportedSource;
@property NSUInteger calls;
@end
@implementation SourceTransitionInputContext
- (NSString *)selectedKeyboardInputSource { return self.reportedSource; }
- (BOOL)handleEvent:(NSEvent *)event {
    if (event.type != NSEventTypeKeyDown) return NO;
    self.calls++;
    MetalView *view = (MetalView *)self.client;
    NSString *text = [view.markedTextStorage.string stringByAppendingString:event.characters];
    [view setMarkedText:text selectedRange:NSMakeRange(text.length, 0)
       replacementRange:NSMakeRange(NSNotFound, 0)];
    self.reportedSource = @"com.apple.inputmethod.SCIM.ITABC";
    return YES;
}
@end

static void verifySourceTransitionPreservesFirstLetter(WindowWrapper *w, BOOL publishBeforeKey) {
    NSTextInputContext *previous = w.metalView.zenitInputContext;
    SourceTransitionInputContext *context = [[SourceTransitionInputContext alloc] initWithClient:w.metalView];
    context.reportedSource = @"com.apple.keylayout.ABC";
    w.metalView.zenitInputContext = context;
    w.lastKeyboardInputSource = context.selectedKeyboardInputSource;
    // Both event orders occur: the source may change before the first key,
    // or only become observable after that key's setMarkedText callback.
    if (publishBeforeKey) context.reportedSource = @"com.apple.inputmethod.SCIM.ITABC";
    macos_set_text_input_enabled((__bridge void *)w, 1);
    enqueue(@[key(w, @"n", 45)]);
    for (int i = 0; i < 16 && w.keyEventQueue.count == 0; i++) pumpAppEventsWithTimeout(0);
    assert(w.metalView.zenitInputContext == context);
    assert(context.calls == 1 && [w.metalView.markedTextStorage.string isEqualToString:@"n"]);
    dispatchToClient(w);
    enqueue(@[key(w, @"i", 34)]);
    for (int i = 0; i < 16 && w.keyEventQueue.count == 0; i++) pumpAppEventsWithTimeout(0);
    assert(w.metalView.zenitInputContext == context);
    assert(context.calls == 2 && [w.metalView.markedTextStorage.string isEqualToString:@"ni"]);
    assert([w.imePreeditQueue.lastObject.text isEqualToString:@"ni"]);
    assert([w.lastKeyboardInputSource isEqualToString:context.reportedSource]);
    macos_ime_discard((__bridge void *)w);
    dispatchToClient(w);
    w.metalView.zenitInputContext = previous;
    w.lastKeyboardInputSource = previous.selectedKeyboardInputSource;
    fprintf(stderr, "PASS: %s input-source publication preserves first composing letter and context\n",
            publishBeforeKey ? "early" : "delayed");
}

// Observe the native ordering boundary with two logical client documents.
// The editor semantics of blur/undo are covered by the app's native E2E.
static void verifyQueuedTextBeforeFocusClick(WindowWrapper *w, PumpInputContext *probe) {
    NSMutableString *previousDocument = document;
    const unsigned long long previousSeq = w.keyDispatchSeq;
    w.keyDispatchSeq = 0;
    for (int channel = 0; channel < 3; channel++) {
        NSMutableString *oldDocument = [@"A" mutableCopy];
        NSMutableString *newDocument = [@"B" mutableCopy];
        document = oldDocument;
        probe.compose = NO;
        probe.calls = 0;
        [probe.selections removeAllObjects];
        macos_set_text_input_enabled((__bridge void *)w, 1);
        if (channel == 0) {
            [w.metalView insertText:@"X" replacementRange:NSMakeRange(NSNotFound, 0)];
        } else if (channel == 1) {
            [w.metalView insertText:@"X" replacementRange:NSMakeRange(1, 0)];
        } else {
            [w.metalView setMarkedText:@"X" selectedRange:NSMakeRange(1, 0)
                     replacementRange:NSMakeRange(NSNotFound, 0)];
        }
        enqueue(@[click(w, NSEventTypeLeftMouseDown), key(w, @"k", 40)]);
        pumpAppEventsWithTimeout(UINT32_MAX);
        assert(w.mouseButtonQueue.count == 0 && probe.calls == 0);
        NSArray<ZenitTextEventPacket *> *packets = channel == 0 ? w.inputTextQueue :
            (channel == 1 ? w.imeCommitQueue : w.imePreeditQueue);
        assert(packets.count == 1 && [packets.firstObject.text isEqualToString:@"X"]);
        // The pending packet must reach the OLD client before the queued click.
        [document appendString:packets.firstObject.text];
        [w.inputTextQueue removeAllObjects];
        [w.imeCommitQueue removeAllObjects];
        [w.imePreeditQueue removeAllObjects];
        w.hasImePreedit = w.hasImeCommit = NO;
        macos_ime_discard((__bridge void *)w);
        dispatchToClient(w);
        BOOL clicked = NO;
        for (int i = 0; i < 16 && !clicked; i++) {
            pumpAppEventsWithTimeout(0);
            assert(probe.calls == 0);
            clicked = w.mouseButtonQueue.count > 0;
            if (clicked) document = newDocument;
            dispatchToClient(w);
        }
        assert(clicked);
        for (int i = 0; i < 16 && probe.calls == 0; i++) {
            pumpAppEventsWithTimeout(0);
            dispatchToClient(w);
        }
        assert([oldDocument isEqualToString:@"AX"]);
        assert([newDocument isEqualToString:@"Bk"]);
        assert(probe.calls == 1 && [probe.selections isEqualToArray:@[@1]]);
        for (int i = 0; i < 4; i++) { pumpAppEventsWithTimeout(0); dispatchToClient(w); }
    }
    document = previousDocument;
    w.keyDispatchSeq = previousSeq;
    fprintf(stderr, "PASS: queued input/commit/preedit reaches old client before click and new-client key\n");
}

static void verifySystemComposition(WindowWrapper *w, BOOL japanese) {
    [document setString:@""];
    enqueue(@[systemKey(0)]);
    BOOL composing = NO;
    for (int i = 0; i < 16; i++) {
        pumpAppEventsWithTimeout(0);
        for (ZenitTextEventPacket *packet in w.imePreeditQueue)
            if (packet.text.length) composing = YES;
        dispatchToClient(w);
    }
    fprintf(stderr, "system source=%s first-key preedit=%d literal=%s\n",
            w.metalView.inputContext.selectedKeyboardInputSource.UTF8String,
            composing, document.UTF8String);
    assert(composing && document.length == 0);
    enqueue(@[systemKey(japanese ? 36 : 49)]);
    BOOL committed = NO;
    for (int i = 0; i < 16; i++) {
        pumpAppEventsWithTimeout(0);
        for (ZenitTextEventPacket *packet in w.imeCommitQueue)
            if (packet.text.length) committed = YES;
        dispatchToClient(w);
    }
    assert(committed);
}

static void verifyCandidateAnchor(WindowWrapper *w) {
    liveFrameEnabled = YES;
    // Empty terminal text model, with an insertion point away from the origin.
    [document setString:@""];
    liveFrame = NSMakeRect(180, 65, 9, 18);
    for (int moved = 0; moved < 2; moved++) {
        NSRange actual;
        NSRect result = [w.metalView firstRectForCharacterRange:NSMakeRange(NSNotFound, 0)
                                                   actualRange:&actual];
        NSRect local = NSMakeRect(liveFrame.origin.x,
            w.window.contentView.bounds.size.height - liveFrame.origin.y - liveFrame.size.height,
            liveFrame.size.width, liveFrame.size.height);
        NSRect expected = [w.window convertRectToScreen:
            [w.window.contentView convertRect:local toView:nil]];
        assert(NSEqualRects(result, expected));
        assert(actual.location == 0 && actual.length == 0);
        assert(queriedStart == 0 && queriedEnd == 0);
        liveFrame.origin.x += 45;
        liveFrame.origin.y += 36;
    }
    // A regular editor's explicit range must still be forwarded unchanged.
    [document setString:@"abcdef"];
    NSRange actual;
    [w.metalView firstRectForCharacterRange:NSMakeRange(1, 3) actualRange:&actual];
    assert(queriedStart == 1 && queriedEnd == 4);
    assert(actual.location == 1 && actual.length == 3);

    [document setString:@"abc\ndef\nghi"];
    [w.metalView.markedTextStorage setAttributedString:[[NSAttributedString alloc] initWithString:@"nihao"]];
    w.metalView.markedDocumentRange = NSMakeRange(2, 5);
    w.metalView.markedTextSelectedRange = NSMakeRange(5, 0);
    // Marked text covers offsets that also exist on a later committed row.
    // The marked range must use the editor's painted caret, even when the
    // same numeric range is valid in the committed document.
    macos_set_ime_cursor_rect((__bridge void *)w, 120, 45, 1, 24);
    liveFrame = NSMakeRect(10, 71, 20, 26);
    const NSRect candidate = zenitLogicalScreenRect(w, 120, 45, 1, 24);
    NSRect result = [w.metalView firstRectForCharacterRange:NSMakeRange(2, 5) actualRange:&actual];
    assert(NSEqualRects(result, candidate));
    assert(NSEqualRanges(actual, NSMakeRange(2, 5)));
    result = [w.metalView firstRectForCharacterRange:NSMakeRange(7, 0) actualRange:&actual];
    assert(NSEqualRects(result, candidate));
    result = [w.metalView firstRectForCharacterRange:NSMakeRange(NSNotFound, 0) actualRange:&actual];
    assert(NSEqualRects(result, candidate));
    assert(NSEqualRanges(actual, NSMakeRange(7, 0)));
    [w.metalView firstRectForCharacterRange:NSMakeRange(0, 1) actualRange:&actual];
    assert(queriedStart == 0 && queriedEnd == 1);
    w.hasImeCursorRect = NO;
    [w.metalView firstRectForCharacterRange:NSMakeRange(7, 0) actualRange:&actual];
    assert(queriedStart == 2 && queriedEnd == 2);
    [w.metalView.markedTextStorage setAttributedString:[[NSAttributedString alloc] initWithString:@""]];
    w.metalView.markedDocumentRange = NSMakeRange(NSNotFound, 0);
    [document setString:@""];
    liveFrameEnabled = NO;
    fprintf(stderr, "PASS: IME marked text follows the painted caret; committed ranges use live geometry\n");
}

@interface DiscardInputContext : NSTextInputContext
@property BOOL callsUnmark;
@end
@implementation DiscardInputContext
- (void)discardMarkedText { if (self.callsUnmark) [self.client unmarkText]; }
@end

static void verifyUnmarkAndDiscard(WindowWrapper *w) {
    void *ptr = (__bridge void *)w;
    macos_set_text_input_enabled(ptr, 1);
    [w.metalView setMarkedText:@"hello" selectedRange:NSMakeRange(2, 0)
             replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.imePreeditQueue removeAllObjects];
    [w.metalView unmarkText];
    assert(!w.metalView.hasMarkedText);
    assert(w.imePreeditQueue.count == 0);
    assert(w.imeCommitQueue.count == 1);
    assert([w.imeCommitQueue.firstObject.text isEqualToString:@"hello"]);
    [w.metalView unmarkText];
    assert(w.imeCommitQueue.count == 1);
    [w.imeCommitQueue removeAllObjects];

    NSTextInputContext *previous = w.metalView.zenitInputContext;
    DiscardInputContext *discardContext = [[DiscardInputContext alloc] initWithClient:w.metalView];
    discardContext.callsUnmark = YES;
    w.metalView.zenitInputContext = discardContext;
    [w.metalView setMarkedText:@"cancel" selectedRange:NSMakeRange(6, 0)
             replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.imePreeditQueue removeAllObjects];
    macos_ime_discard(ptr);
    assert(!w.metalView.hasMarkedText && !w.metalView.discardingMarkedText);
    assert(w.imeCommitQueue.count == 0);
    assert(w.imePreeditQueue.count == 1);
    assert(w.imePreeditQueue.firstObject.text.length == 0);
    // The context may not call the client at all. The SDK must still clear
    // its pending projection once, including a queued but now unmarked one.
    discardContext.callsUnmark = NO;
    [w.imePreeditQueue removeAllObjects];
    [w.metalView setMarkedText:@"cancel" selectedRange:NSMakeRange(6, 0)
             replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.imePreeditQueue removeAllObjects];
    macos_ime_discard(ptr);
    assert(w.imeCommitQueue.count == 0 && w.imePreeditQueue.count == 1);
    assert(w.imePreeditQueue.firstObject.text.length == 0);
    [w.imePreeditQueue removeAllObjects];
    assert(!w.metalView.hasMarkedText && w.hasImePreedit);
    macos_ime_discard(ptr);
    assert(w.imeCommitQueue.count == 0 && w.imePreeditQueue.count == 1);
    assert(w.imePreeditQueue.firstObject.text.length == 0);
    w.metalView.zenitInputContext = previous;
    [w.imePreeditQueue removeAllObjects];
    macos_set_text_input_enabled(ptr, 0);
    fprintf(stderr, "PASS: unmark accepts once; explicit discard clears without committing\n");
}

static void verifyExplicitReplacementCommit(WindowWrapper *w) {
    void *ptr = (__bridge void *)w;
    macos_set_text_input_enabled(ptr, 1);
    // Conversion stubs in this pump test use ASCII identity coordinates;
    // the app e2e covers actual UTF16/UTF8 conversion after an emoji prefix.
    for (NSNumber *marked in @[@NO, @YES]) {
        for (NSString *value in @[@"replacement", @""]) {
            [document setString:@"abcXYZtail"];
            if (marked.boolValue) {
                [w.metalView setMarkedText:@"XYZ" selectedRange:NSMakeRange(3, 0)
                    replacementRange:NSMakeRange(3, 3)];
            }
            [w.imePreeditQueue removeAllObjects];
            [w.imeCommitQueue removeAllObjects];
            [w.inputTextQueue removeAllObjects];
            [w.metalView insertText:value replacementRange:NSMakeRange(3, 3)];
            assert(w.imePreeditQueue.count == 0);
            assert(w.inputTextQueue.count == 0 && w.imeCommitQueue.count == 1);
            ZenitTextEventPacket *packet = w.imeCommitQueue.firstObject;
            assert(packet.replaceStartUtf8 == 3 && packet.replaceEndUtf8 == 6);
            assert([packet.text isEqualToString:value]);
            assert(!w.metalView.hasMarkedText);
            [w.imeCommitQueue removeAllObjects];
        }
    }
    [w.metalView insertText:@"" replacementRange:NSMakeRange(NSNotFound, 0)];
    assert(w.imePreeditQueue.count == 0 && w.imeCommitQueue.count == 0 && w.inputTextQueue.count == 0);
    [w.metalView insertText:@"x" replacementRange:NSMakeRange(NSNotFound, 0)];
    assert(w.imePreeditQueue.count == 1 && w.inputTextQueue.count == 1);
    assert(w.imePreeditQueue.firstObject.sequence < w.inputTextQueue.firstObject.sequence);
    dispatchToClient(w);
    [document setString:@""];
    macos_set_text_input_enabled(ptr, 0);
    fprintf(stderr, "PASS: explicit replacement commits without invalidating its coordinates, including deletion\n");
}

static void verifyCompositionStartsNewInsertIdentity(WindowWrapper *w) {
    void *ptr = (__bridge void *)w;
    macos_set_text_input_enabled(ptr, 1);
    const unsigned long long previousSeq = w.keyDispatchSeq;
    w.keyDispatchSeq = 4242;
    w.lastInsertText = nil;
    [document setString:@"abc"];
    for (int round = 0; round < 4; round++) {
        if (round < 2) {
            [w.metalView setMarkedText:@"ni" selectedRange:NSMakeRange(2, 0)
                     replacementRange:NSMakeRange(NSNotFound, 0)];
        }
        // Also cover an explicit empty replacement without a nonempty mark.
        [w.metalView setMarkedText:@"" selectedRange:NSMakeRange(0, 0)
                 replacementRange:round < 2 ? NSMakeRange(NSNotFound, 0) : NSMakeRange(0, 1)];
        [w.inputTextQueue removeAllObjects];
        [w.imeCommitQueue removeAllObjects];
        [w.imePreeditQueue removeAllObjects];
        [w.metalView insertText:@"你" replacementRange:NSMakeRange(NSNotFound, 0)];
        assert(w.inputTextQueue.count == 1);
        // Duplicate callbacks within that same composition remain suppressed.
        [w.metalView insertText:@"你" replacementRange:NSMakeRange(NSNotFound, 0)];
        assert(w.inputTextQueue.count == 1);
    }
    // An implicit empty update after commit is cleanup, not a new candidate.
    // Keep the same-key suppression of the commit's trailing space callback.
    [w.inputTextQueue removeAllObjects];
    [w.imeCommitQueue removeAllObjects];
    [w.metalView setMarkedText:@"ni" selectedRange:NSMakeRange(2, 0)
             replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.metalView insertText:@"你" replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.metalView setMarkedText:@"" selectedRange:NSMakeRange(0, 0)
             replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.metalView insertText:@" " replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.metalView insertText:@"　" replacementRange:NSMakeRange(NSNotFound, 0)];
    assert(w.imeCommitQueue.count == 1 && w.inputTextQueue.count == 0);
    w.keyDispatchSeq = previousSeq;
    w.lastInsertText = nil;
    w.lastInsertHadMarked = NO;
    [w.inputTextQueue removeAllObjects];
    [w.imeCommitQueue removeAllObjects];
    [w.imePreeditQueue removeAllObjects];
    macos_set_text_input_enabled(ptr, 0);
    fprintf(stderr, "PASS: a new composition cannot inherit an earlier insert dedupe identity\n");
}

static void verifyRejectedReplacement(WindowWrapper *w) {
    void *ptr = (__bridge void *)w;
    macos_set_text_input_enabled(ptr, 1);
    [document setString:@"abcXYZtail"];
    [w.metalView setMarkedText:@"XYZ" selectedRange:NSMakeRange(1, 0)
        replacementRange:NSMakeRange(3, 3)];
    [w.imePreeditQueue removeAllObjects];
    [w.imeCommitQueue removeAllObjects];
    [w.inputTextQueue removeAllObjects];
    w.lastInsertText = @"previous commit";
    w.lastInsertKeyDispatchSeq = 1234;
    w.lastInsertHadMarked = YES;
    NSString *previousInsert = w.lastInsertText;
    const NSRange previousMarked = w.metalView.markedRange;
    const NSRange previousSelected = w.metalView.selectedRange;
    for (NSNumber *mode in @[@0, @1, @2]) {
        textOffsetsUnavailable = mode.integerValue == 1;
        reverseTextOffsetsUnavailable = mode.integerValue == 2;
        // Overflow rejects before lookup; missing-client conversion rejects
        // before either native marked storage or dedupe state is published.
        const NSRange range = mode.integerValue > 0 ? NSMakeRange(3, 3) : NSMakeRange(NSUIntegerMax - 1, 4);
        for (NSString *value in @[@"Q", @""]) {
            [w.metalView insertText:value replacementRange:range];
            [w.metalView setMarkedText:value selectedRange:NSMakeRange(0, 0) replacementRange:range];
            assert(w.imePreeditQueue.count == 0 && w.imeCommitQueue.count == 0 && w.inputTextQueue.count == 0);
            assert([w.metalView.markedTextStorage.string isEqualToString:@"XYZ"]);
            assert(NSEqualRanges(previousMarked, w.metalView.markedRange));
            assert(NSEqualRanges(previousSelected, w.metalView.selectedRange));
            assert(w.lastInsertText == previousInsert);
            assert(w.lastInsertKeyDispatchSeq == 1234 && w.lastInsertHadMarked);
        }
    }
    textOffsetsUnavailable = reverseTextOffsetsUnavailable = NO;
    uint32_t start = 123, end = 456;
    // NSNotFound's length is ignored for compatibility; the u32 ABI reserves
    // UINT32_MAX as absence, so that exact byte endpoint is unrepresentable.
    assert(zenitImeConvertReplacementRange(w.metalView, NSMakeRange(NSNotFound, 9), &start, &end));
    assert(start == ZENIT_IME_NO_REPLACEMENT && end == ZENIT_IME_NO_REPLACEMENT);
    assert(zenitImeConvertReplacementRange(w.metalView, NSMakeRange(UINT32_MAX - 1, 0), &start, &end));
    assert(start == UINT32_MAX - 1 && end == UINT32_MAX - 1);
    assert(!zenitImeConvertReplacementRange(w.metalView, NSMakeRange(UINT32_MAX, 0), &start, &end));
    assert(start == ZENIT_IME_NO_REPLACEMENT && end == ZENIT_IME_NO_REPLACEMENT);
    [w.metalView unmarkText];
    dispatchToClient(w);
    [document setString:@""];
    macos_set_text_input_enabled(ptr, 0);
    fprintf(stderr, "PASS: rejected replacement preserves native marked state, dedupe and event queues\n");
}

static void verifyAppliedMarkedOrigin(WindowWrapper *w) {
    macos_set_text_input_enabled((__bridge void *)w, 1);
    [document setString:@"abcXYZtail"];
    [w.metalView setMarkedText:@"XYZ" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(3, 3)];
    [w.imePreeditQueue removeAllObjects];
    assert(w.metalView.markedRange.location == 3);
    [document setString:@"zXYZtail"]; // earlier cursor replacement shifted primary
    assert(zenit_text_input_preedit_applied((uint32_t)w.window.windowNumber, 1, 4, 1, 4));
    assert(w.metalView.markedRange.location == 1 && w.metalView.selectedRange.location == 2);
    assert(w.imePreeditQueue.count == 0 && w.imeCommitQueue.count == 0);
    [w.metalView setMarkedText:@"ABC" selectedRange:NSMakeRange(2, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    const NSRange pendingRange = w.metalView.markedRange;
    assert(!zenit_text_input_preedit_applied((uint32_t)w.window.windowNumber, 2, 5, 1, 4));
    assert(NSEqualRanges(pendingRange, w.metalView.markedRange)); // different queued text
    assert(!zenit_text_input_preedit_applied((uint32_t)w.window.windowNumber, 2, 4, 1, 4)); // length mismatch
    NSMutableString *longCandidate = [NSMutableString string];
    for (int i = 0; i < 255; i++) [longCandidate appendString:@"a"];
    [longCandidate appendString:@"🙂x"];
    [w.metalView setMarkedText:longCandidate selectedRange:NSMakeRange(0, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    [document setString:@"p"];
    [document appendString:longCandidate];
    const NSUInteger byteCount = [longCandidate lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    assert(zenit_text_input_preedit_applied((uint32_t)w.window.windowNumber, 1, 1 + longCandidate.length, 1, (uint32_t)(1 + byteCount)));
    assert(w.metalView.markedRange.location == 1);
    [w.metalView unmarkText];
    assert(!zenit_text_input_preedit_applied((uint32_t)w.window.windowNumber, 1, 4, 1, 4));
    dispatchToClient(w);
    [document setString:@""];
    macos_set_text_input_enabled((__bridge void *)w, 0);
    fprintf(stderr, "PASS: applied marked origin follows model; unmatched and ended candidates remain untouched\n");
}

static void testScrollDeltaUnits(void) {
    const CGScrollEventUnit units[] = { kCGScrollEventUnitLine, kCGScrollEventUnitPixel };
    for (int i = 0; i < 2; i++) {
        CGEventRef raw = CGEventCreateScrollWheelEvent(NULL, units[i], 2, 1, -2);
        assert(raw != NULL);
        NSEvent *event = [NSEvent eventWithCGEvent:raw];
        assert(event != nil);
        assert(event.hasPreciseScrollingDeltas == (i == 1));
        float dx = 0, dy = 0;
        zenitScrollDeltas(event, &dx, &dy);
        assert(dx == (i == 0 ? -80.0f : -2.0f));
        assert(dy == (i == 0 ? 40.0f : 1.0f));
        CFRelease(raw);
    }
    fprintf(stderr, "PASS: line wheels normalize to logical points; precise deltas pass through\n");
}

// Queue real NSEvents inside this process: unlike harness Cx injection, these
// exercise both pump entry points (which share one dispatcher) without global input.
static void verifyScrollNormalization(WindowWrapper *w) {
    for (int pump = 0; pump < 2; pump++) {
        for (int precise = 0; precise < 2; precise++) {
            for (int variant = 0; variant < 4; variant++) {
                const BOOL zero = (variant & 2) != 0;
                const BOOL shifted = (variant & 1) != 0;
                CGEventRef raw = CGEventCreateScrollWheelEvent(NULL,
                    precise ? kCGScrollEventUnitPixel : kCGScrollEventUnitLine,
                    2, zero ? 0 : -3, zero ? 0 : 2);
                assert(raw);
                CGEventSetFlags(raw, shifted ? kCGEventFlagMaskShift : 0);
                NSEvent *event = [NSEvent eventWithCGEvent:raw];
                CFRelease(raw);
                assert(event.hasPreciseScrollingDeltas == (BOOL)precise);
                const float dx = (float)(event.scrollingDeltaX * (precise ? 1 : 40));
                const float dy = (float)(event.scrollingDeltaY * (precise ? 1 : 40));
                if (!zero) {
                    assert(dx != 0 || dy != 0);
                    if (!shifted) assert(dx != 0 && dy != 0);
                }
                [w.scrollEventQueue removeAllObjects];
                enqueue(@[event]);
                for (int attempt = 0; attempt < 16 && w.scrollEventQueue.count == 0; attempt++) {
                    if (pump) pumpAppEventsWithTimeout(0);
                    else macos_poll_events((__bridge void *)w);
                }
                assert(w.scrollEventQueue.count == 1);
                ScrollEventPacket packet;
                [w.scrollEventQueue.firstObject getValue:&packet];
                assert(packet.dx == dx && packet.dy == dy);
                assert(packet.modifiers == (uint32_t)event.modifierFlags);
                assert(packet.phase == 0);
                assert(packet.momentum == 0);
                [w.scrollEventQueue removeAllObjects];
            }
        }
    }
    fprintf(stderr, "PASS: both native scroll entry points normalize line units and preserve precise deltas, axes, zero and modifiers\n");
}

// Explicit SDK phase expectations, independent of the bridge mapping helpers.
// Zero-delta lifecycle packets must survive queueing and native ABI dequeue:
// scroll ownership/bounce completion depends on them even without movement.
static void verifyScrollLifecycle(WindowWrapper *w) {
    const struct {
        CGScrollPhase phase;
        CGMomentumScrollPhase momentum;
        uint8_t expectedPhase, expectedMomentum;
        int dy;
    } cases[] = {
        { kCGScrollPhaseMayBegin, kCGMomentumScrollPhaseNone, 1, 0, 0 },
        { kCGScrollPhaseBegan, kCGMomentumScrollPhaseNone, 2, 0, 0 },
        { kCGScrollPhaseChanged, kCGMomentumScrollPhaseNone, 3, 0, -3 },
        { kCGScrollPhaseEnded, kCGMomentumScrollPhaseNone, 4, 0, 0 },
        { 0, kCGMomentumScrollPhaseBegin, 0, 1, -2 },
        { 0, kCGMomentumScrollPhaseContinue, 0, 2, -1 },
        { 0, kCGMomentumScrollPhaseEnd, 0, 3, 0 },
        { kCGScrollPhaseBegan, kCGMomentumScrollPhaseNone, 2, 0, 0 },
        { kCGScrollPhaseCancelled, kCGMomentumScrollPhaseNone, 5, 0, 0 },
    };
    for (int pump = 0; pump < 2; pump++) {
        unsigned long long previousSequence = 0;
        for (NSUInteger i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            CGEventRef raw = CGEventCreateScrollWheelEvent(NULL,
                kCGScrollEventUnitPixel, 2, cases[i].dy, 0);
            assert(raw);
            CGEventSetIntegerValueField(raw, kCGScrollWheelEventScrollPhase, cases[i].phase);
            CGEventSetIntegerValueField(raw, kCGScrollWheelEventMomentumPhase, cases[i].momentum);
            NSEvent *event = [NSEvent eventWithCGEvent:raw];
            CFRelease(raw);
            assert(event.hasPreciseScrollingDeltas);
            enqueue(@[event]);
            for (int attempt = 0; attempt < 16 && w.scrollEventQueue.count == 0; attempt++) {
                if (pump) pumpAppEventsWithTimeout(0);
                else macos_poll_events((__bridge void *)w);
            }
            float x, y, dx, dy;
            uint8_t phase, momentum;
            uint32_t modifiers;
            unsigned long long sequence;
            assert(macos_get_scroll_event((__bridge void *)w, &x, &y, &dx, &dy,
                &phase, &momentum, &modifiers, &sequence));
            assert(dx == 0 && dy == cases[i].dy);
            assert(phase == cases[i].expectedPhase && momentum == cases[i].expectedMomentum);
            assert(sequence > previousSequence);
            previousSequence = sequence;
            assert(!macos_get_scroll_event((__bridge void *)w, &x, &y, &dx, &dy,
                &phase, &momentum, &modifiers, &sequence));
        }
    }
    fprintf(stderr, "PASS: native scroll lifecycle preserves zero-delta boundaries, momentum and dequeue order\n");
}

static void verifyKeyboardIsolation(WindowWrapper *w, PumpInputContext *probe) {
    void *ptr = (__bridge void *)w;
    dispatchToClient(w);
    assert(!w.keyboardIsolated);
    macos_set_text_input_enabled(ptr, 1);
    macos_set_keyboard_isolated(ptr, 1);
    NSUInteger calls = probe.calls;
    NSEvent *quit = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:NSEventModifierFlagCommand timestamp:0
        windowNumber:w.window.windowNumber context:nil characters:@"q"
        charactersIgnoringModifiers:@"q" isARepeat:NO keyCode:12];
    NSEvent *close = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
        modifierFlags:NSEventModifierFlagCommand | NSEventModifierFlagShift timestamp:0
        windowNumber:w.window.windowNumber context:nil characters:@"W"
        charactersIgnoringModifiers:@"W" isARepeat:NO keyCode:13];
    enqueue(@[quit, close, key(w, @"x", 7)]);
    for (int i = 0; i < 4; ++i) pumpAppEventsWithTimeout(0);
    assert(!w.shouldClose && !g_app_should_quit);
    assert(probe.calls == calls);
    assert(w.keyEventQueue.count == 0 && w.inputTextQueue.count == 0);
    // Asynchronous candidate callbacks must not mutate native marked state.
    [w.metalView setMarkedText:@"candidate" selectedRange:NSMakeRange(1, 0)
        replacementRange:NSMakeRange(NSNotFound, 0)];
    [w.metalView insertText:@"candidate" replacementRange:NSMakeRange(NSNotFound, 0)];
    assert(w.imePreeditQueue.count == 0 && w.imeCommitQueue.count == 0);
    assert(w.inputTextQueue.count == 0 && !w.metalView.hasMarkedText);
    // Isolation belongs to the target window, not the process or key window.
    void *otherPtr = macos_create_window(200, 100, "input isolation other window");
    assert(otherPtr);
    WindowWrapper *other = (__bridge WindowWrapper *)otherPtr;
    assert(!other.keyboardIsolated);
    PumpInputContext *otherProbe = [[PumpInputContext alloc] initWithClient:other.metalView];
    otherProbe.selections = [NSMutableArray array];
    other.metalView.zenitInputContext = otherProbe;
    other.lastKeyboardInputSource = otherProbe.selectedKeyboardInputSource;
    macos_set_text_input_enabled(otherPtr, 1);
    enqueue(@[key(other, @"b", 11)]);
    pumpAppEventsWithTimeout(0);
    assert(otherProbe.calls == 1 && other.keyEventQueue.count == 1);
    assert(probe.calls == calls && w.keyEventQueue.count == 0);
    dispatchToClient(other);
    macos_destroy_window(otherPtr);
    macos_set_keyboard_isolated(ptr, 0);
    enqueue(@[key(w, @"x", 7)]);
    pumpAppEventsWithTimeout(0);
    assert(probe.calls == calls + 1 && w.keyEventQueue.count == 1);
    dispatchToClient(w);
    fprintf(stderr, "PASS: per-window keyboard isolation blocks quit/close/IME, preserves other windows and restores normal input\n");
}

// Keep drag tests non-blocking while exercising the real native hit policy.
@interface TitlebarProbeWindow : ZenitWindow
@property NSUInteger dragCalls;
@property NSUInteger zoomCalls;
@property BOOL pretendFullscreen;
@end
@implementation TitlebarProbeWindow
- (void)performWindowDragWithEvent:(NSEvent *)event { self.dragCalls++; }
- (void)zoom:(id)sender { self.zoomCalls++; }
- (NSWindowStyleMask)styleMask {
    return [super styleMask] | (self.pretendFullscreen ? NSWindowStyleMaskFullScreen : 0);
}
@end
static int titlebarControl(void *ctx, float x, float y) { return x >= 100 && x <= 220; }
static int titlebarRegion(void *ctx, float x, float y) { return titlebarControl(ctx,x,y) ? 1 : 2; }
static NSEvent *titlebarClick(WindowWrapper *w, CGFloat x, CGFloat y, NSInteger count) {
    NSPoint p = [w.window.contentView convertPoint:NSMakePoint(x, w.window.contentView.bounds.size.height-y) toView:nil];
    return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:p
        modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime
        windowNumber:w.window.windowNumber context:nil eventNumber:0 clickCount:count pressure:1];
}
static void verifyTitlebarDoubleClick(WindowWrapper *live) {
    WindowWrapper *w = [WindowWrapper new];
    TitlebarProbeWindow *probe = [[TitlebarProbeWindow alloc] initWithContentRect:NSMakeRect(100,100,640,400)
        styleMask:NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    probe.releasedWhenClosed = NO;
    w.window = probe;
    w.titlebarDragHeight = 40;
    w.titlebarDragRightInset = 150;
    w.titlebarHitCallback = titlebarControl;
    assert(handleTitlebarMouseDown(w,titlebarClick(w,300,10,1)) && probe.dragCalls == 1);
    assert(handleTitlebarMouseDown(w,titlebarClick(w,300,10,2)) && probe.zoomCalls == 1);
    assert(handleTitlebarMouseDown(w,titlebarClick(w,600,10,2)) && probe.zoomCalls == 2); // right action gap
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,150,10,2))); // Tab / button owns click
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,300,80,2))); // body
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,638,10,2))); // resize edge
    w.chromeFullscreenTransition = YES;
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,300,10,2)));
    w.chromeFullscreenTransition = NO;
    probe.pretendFullscreen = YES;
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,300,10,2)));
    probe.pretendFullscreen = NO;
    NSButton *close = [probe standardWindowButton:NSWindowCloseButton];
    NSPoint native = [probe.contentView convertPoint:NSMakePoint(NSMidX(close.bounds),NSMidY(close.bounds)) fromView:close];
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,native.x,probe.contentView.bounds.size.height-native.y,2)));
    w.titlebarHitCallback = NULL;
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,600,10,2))); // rectangle fallback keeps exclusion
    w.chromeHitCallback = titlebarRegion;
    assert(!handleTitlebarMouseDown(w,titlebarClick(w,150,10,2)));
    assert(handleTitlebarMouseDown(w,titlebarClick(w,300,10,2)) && probe.zoomCalls == 3);
    assert(probe.dragCalls == 1);
    [probe close];

    // Deliver real NSEvents through the registered window pump, including the
    // legacy single-window entry, and verify AppKit restores the precise frame.
    void *siblingPtr = macos_create_window(420,260,"titlebar sibling isolation");
    WindowWrapper *sibling = (__bridge WindowWrapper *)siblingPtr;
    NSRect siblingFrame = sibling.window.frame;
    NSRect original = live.window.frame;
    const ZenitTitlebarClientRect clientRects[] = {{120,12,100,28},{270,12,120,28}};
    void *livePtr = (__bridge void *)live;
    macos_set_titlebar_client_rects(livePtr,clientRects,2);
    assert(live.titlebarClientViews.count == 2 && live.window.movable);
    NSView *block = live.titlebarClientViews.firstObject;
    assert(block.opaque && !block.mouseDownCanMoveWindow);
    assert(block.superview == [live.window standardWindowButton:NSWindowCloseButton].superview);
    macos_set_titlebar_client_rects(livePtr,clientRects + 1,1);
    assert(live.titlebarClientViews.count == 1 && live.titlebarClientViews.firstObject == block);
    macos_set_titlebar_client_rects(livePtr,NULL,0);
    assert(live.titlebarClientViews.count == 0 && !block.superview);
    live.titlebarDragHeight = 40;
    live.titlebarDragRightInset = 150;
    live.titlebarHitCallback = titlebarControl;
    for (int pass=0;pass<2;pass++) {
        enqueue(@[titlebarClick(live,300,10,2)]);
        for (int i=0;i<32;i++) {
            if (pass == 0) pumpAppEventsWithTimeout(0);
            else macos_poll_events((__bridge void *)live);
            if (live.window.isZoomed == (pass == 0)) break;
        }
        assert(live.window.isZoomed == (pass == 0));
        assert(!(live.window.styleMask & NSWindowStyleMaskFullScreen));
        assert(NSEqualRects(siblingFrame,sibling.window.frame));
    }
    assert(NSEqualRects(original,live.window.frame));
    live.titlebarDragHeight = 0;
    live.titlebarDragRightInset = 0;
    live.titlebarHitCallback = NULL;
    macos_destroy_window(siblingPtr);
    fprintf(stderr,"PASS: titlebar drag, double-click zoom/restore, controls, right gaps, resize edges, fullscreen guards and window isolation\n");
}

static void verifyResizeCursors(WindowWrapper *w) {
    NSCursor *nwse = diagonalResizeFallback(YES), *nesw = diagonalResizeFallback(NO);
    assert(nwse == diagonalResizeFallback(YES) && nesw == diagonalResizeFallback(NO));
    assert(![nwse.image.TIFFRepresentation isEqual:nesw.image.TIFFRepresentation]);
    assert(![nwse.image.TIFFRepresentation isEqual:NSCursor.arrowCursor.image.TIFFRepresentation]);
    assert(NSEqualPoints(nwse.hotSpot, NSMakePoint(nwse.image.size.width / 2, nwse.image.size.height / 2)));
    assert(NSEqualPoints(nesw.hotSpot, nwse.hotSpot));
    const int shapes[] = {7, 8, 9, 10, 11, 12, 1};
    NSCursor *expected[] = {NSCursor.openHandCursor, NSCursor.closedHandCursor,
        NSCursor.resizeLeftRightCursor, NSCursor.resizeUpDownCursor,
        diagonalResizeCursor(YES), diagonalResizeCursor(NO), NSCursor.arrowCursor};
    for (NSUInteger i = 0; i < sizeof(shapes) / sizeof(shapes[0]); i++) {
        macos_set_cursor_shape((__bridge void *)w, shapes[i]);
        assert([w.metalView.zenitDesiredCursor.image.TIFFRepresentation isEqual:expected[i].image.TIFFRepresentation]);
    }
    fprintf(stderr, "PASS: native grab, grabbing, four resize axes, reset and cached macOS 14 diagonal artwork\n");
}

static void verifyDisplayP3(WindowWrapper *w) {
    CAMetalLayer *layer = w.metalView.metalLayer;
    assert(layer.pixelFormat == MTLPixelFormatBGRA8Unorm);
    CGColorSpaceRef monitor = w.window.screen.colorSpace.CGColorSpace;
    const BOOL supported = monitor && CGColorSpaceIsWideGamutRGB(monitor);
    assert(macos_update_display_p3((__bridge void *)w, 1) == supported);
    assert(CFEqual(CGColorSpaceGetName(layer.colorspace), supported ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB));
    assert(layer.pixelFormat == MTLPixelFormatBGRA8Unorm);
    assert(macos_update_display_p3((__bridge void *)w, 0) == 0);
    assert(CFEqual(CGColorSpaceGetName(layer.colorspace), kCGColorSpaceSRGB));
    assert(layer.pixelFormat == MTLPixelFormatBGRA8Unorm);
    fprintf(stderr, "PASS: actual screen %s wide gamut; forced fallback restores sRGB on BGRA8Unorm\n", supported ? "supports" : "does not support");
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        testScrollDeltaUnits();
        macos_init_app();
        void *ptr = macos_create_window(400, 240, "zenit input pump regression");
        assert(ptr);
        WindowWrapper *w = (__bridge WindowWrapper *)ptr;
        if (argc == 2 && strcmp(argv[1], "--color-space-only") == 0) {
            verifyDisplayP3(w);
            macos_destroy_window(ptr);
            return 0;
        }
        verifyDisplayP3(w);
        verifyResizeCursors(w);
        if (argc == 2 && strcmp(argv[1], "--cursors-only") == 0) {
            macos_destroy_window(ptr);
            return 0;
        }
        document = [NSMutableString string];
        verifyCandidateAnchor(w);
        verifyScrollNormalization(w);
        verifyScrollLifecycle(w);
        if (argc == 2 && strcmp(argv[1], "--system-ime") == 0) {
            // Real keyboard delivery requires an active application. Wait on
            // that OS condition only, never on IME readiness or a fixed delay.
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
            [[NSRunningApplication currentApplication] activateWithOptions:
                NSApplicationActivateIgnoringOtherApps | NSApplicationActivateAllWindows];
            while ((!NSApp.active || !w.window.keyWindow) && deadline.timeIntervalSinceNow > 0) {
                pumpAppEventsWithTimeout(10);
                dispatchToClient(w);
            }
            if (!NSApp.active || !w.window.keyWindow) {
                fprintf(stderr, "FAIL: OS activation precondition active=%d key=%d\n",
                        NSApp.active, w.window.keyWindow);
                macos_destroy_window(ptr);
                return 2;
            }
            NSString *source = w.metalView.inputContext.selectedKeyboardInputSource;
            const BOOL chinese = [source isEqualToString:@"com.apple.inputmethod.SCIM.WBX"] ||
                [source isEqualToString:@"com.apple.inputmethod.SCIM.ITABC"];
            const BOOL japanese = [source isEqualToString:@"com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"];
            if (!chinese && !japanese) {
                fprintf(stderr, "SKIP: --system-ime supports Apple Wubi/Pinyin/Japanese\n");
                macos_destroy_window(ptr);
                return 3;
            }
            // No activation warmup or sacrificial key: exercise the current
            // system input method on this window's first text key.
            macos_set_text_input_enabled(ptr, 1);
            verifySystemComposition(w, japanese);
            fprintf(stderr, "PASS: system IME first key composes and commits without warmup\n");

            void *childPtr = macos_create_window(400, 240, "input child");
            WindowWrapper *child = (__bridge WindowWrapper *)childPtr;
            macos_set_text_input_enabled(childPtr, 1);
            verifySystemComposition(child, japanese);
            macos_begin_window_close(childPtr);
            [w.window makeKeyAndOrderFront:nil];
            deadline = [NSDate dateWithTimeIntervalSinceNow:3];
            while (!macos_window_close_completed(childPtr) && deadline.timeIntervalSinceNow > 0) {
                pumpAppEventsWithTimeout(10);
                dispatchToClient(child);
                dispatchToClient(w);
            }
            assert(macos_window_close_completed(childPtr));
            macos_destroy_window(childPtr);
            verifySystemComposition(w, japanese);
            fprintf(stderr, "PASS: original window first IME key after child destruction\n");
            macos_destroy_window(ptr);
            return 0;
        }
        verifyTitlebarDoubleClick(w);
        verifyUnmarkAndDiscard(w);
        verifyExplicitReplacementCommit(w);
        verifyCompositionStartsNewInsertIdentity(w);
        verifyRejectedReplacement(w);
        verifyAppliedMarkedOrigin(w);
        // Consume startup AppKit notifications before placing a controlled
        // burst at the front of this process's queue.
        for (int i = 0; i < 16; i++) { pumpAppEventsWithTimeout(0); dispatchToClient(w); }
        PumpInputContext *probe = [[PumpInputContext alloc] initWithClient:w.metalView];
        probe.selections = [NSMutableArray array];
        w.metalView.zenitInputContext = probe;
        w.lastKeyboardInputSource = probe.selectedKeyboardInputSource;
        verifyKeyboardIsolation(w, probe);
        verifyCompositionCommandOwnership(w);
        verifySourceTransitionPreservesFirstLetter(w, YES);
        verifySourceTransitionPreservesFirstLetter(w, NO);
        verifyQueuedTextBeforeFocusClick(w, probe);

        // First click and first key queued together: the old pump consumed
        // both with textInputEnabled=NO and irretrievably lost the first key.
        for (int iteration = 0; iteration < 32; iteration++) {
            [document setString:@""];
            probe.calls = 0;
            [probe.selections removeAllObjects];
            macos_set_text_input_enabled(ptr, 0);
            dispatchToClient(w);
            enqueue(@[click(w, NSEventTypeLeftMouseDown), click(w, NSEventTypeLeftMouseUp),
                      key(w, @"a", 0), key(w, @"b", 11)]);
            for (int i = 0; i < 8; i++) { pumpAppEventsWithTimeout(0); dispatchToClient(w); }
            assert([document isEqualToString:@"ab"]);
            assert(probe.calls == 2);
            assert(([probe.selections isEqualToArray:@[@0, @1]]));
        }
        fprintf(stderr, "PASS: 32 click + first-key bursts and live selection ordering\n");

        // A preedit produced outside the pump must reach Zig even when the
        // next pump was asked to block indefinitely. It must also precede
        // the already queued key's live-client query.
        [document setString:@""];
        [probe.selections removeAllObjects];
        zenitEnqueueInputText(w, @"x");
        enqueue(@[key(w, @"y", 16)]);
        pumpAppEventsWithTimeout(UINT32_MAX);
        assert(probe.selections.count == 0);
        dispatchToClient(w);
        pumpAppEventsWithTimeout(0);
        dispatchToClient(w);
        assert([document isEqualToString:@"xy"]);
        assert([probe.selections isEqualToArray:@[@1]]);
        fprintf(stderr, "PASS: out-of-pump text is dispatched before waiting/interpreting\n");

        // An IMK callback can run *inside* nextEvent's wait without producing
        // a keyboard NSEvent. It must wake the app, not wait for another key.
        for (int i = 0; i < 8; i++) { pumpAppEventsWithTimeout(0); dispatchToClient(w); }
        __block BOOL callbackRan = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            callbackRan = YES;
            zenitEnqueueInputText(w, @"z");
        });
        NSDate *waitStart = [NSDate date];
        pumpAppEventsWithTimeout(2000);
        assert(callbackRan);
        assert(-waitStart.timeIntervalSinceNow < 1.0);
        assert(w.inputTextQueue.count == 1);
        dispatchToClient(w);
        assert([document isEqualToString:@"xyz"]);
        fprintf(stderr, "PASS: asynchronous text callback wakes an idle native pump\n");

        // The same first-key ordering must apply to composition callbacks.
        macos_set_text_input_enabled(ptr, 0);
        dispatchToClient(w);
        probe.compose = YES;
        probe.calls = 0;
        enqueue(@[click(w, NSEventTypeLeftMouseDown), key(w, @"n", 45)]);
        BOOL sawPreedit = NO;
        for (int i = 0; i < 4; i++) {
            pumpAppEventsWithTimeout(0);
            for (ZenitTextEventPacket *packet in w.imePreeditQueue)
                if ([packet.text isEqualToString:@"n"]) sawPreedit = YES;
            dispatchToClient(w);
        }
        assert(probe.calls == 1 && sawPreedit);
        fprintf(stderr, "PASS: first composition key after focus transition\n");

        // Foreign native windows (NSSavePanel / NSOpenPanel / NSAlert) and
        // sheets attached to a Zenit window must receive their own key/mouse
        // events via AppKit instead of leaking into the underlying window or
        // having firstResponder stolen.
        {
            dispatchToClient(w);
            ForeignProbeWindow *sheet = [[ForeignProbeWindow alloc]
                initWithContentRect:NSMakeRect(0, 0, 200, 120)
                          styleMask:NSWindowStyleMaskTitled
                            backing:NSBackingStoreBuffered
                              defer:NO];
            sheet.releasedWhenClosed = NO;
            [sheet makeKeyWindow];
            NSEvent *foreignEsc = [NSEvent keyEventWithType:NSEventTypeKeyDown
                location:NSZeroPoint modifierFlags:0 timestamp:0
                windowNumber:sheet.windowNumber context:nil
                characters:@"\x1b" charactersIgnoringModifiers:@"\x1b"
                isARepeat:NO keyCode:53];
            NSEvent *foreignClick = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                location:NSMakePoint(20, 20) modifierFlags:0 timestamp:0
                windowNumber:sheet.windowNumber context:nil
                eventNumber:0 clickCount:1 pressure:1];
            assert(zenitEventBelongsToForeignWindowOrSheet(foreignEsc));
            assert(zenitEventBelongsToForeignWindowOrSheet(foreignClick));
            enqueue(@[foreignEsc, foreignClick]);
            pumpAppEventsWithTimeout(0);
            pumpAppEventsWithTimeout(0);
            assert(sheet.receivedClicks == 1);
            assert(w.keyEventQueue.count == 0);
            assert(w.mouseButtonQueue.count == 0);
            [sheet close];

            // While a modal sheet is attached to a Zenit window, events aimed
            // at the parent window must also bypass Zenit's queues so clicks
            // cannot leak through and firstResponder is not stolen.
            NSWindow *attached = [[ForeignProbeWindow alloc]
                initWithContentRect:NSMakeRect(0, 0, 200, 120)
                          styleMask:NSWindowStyleMaskTitled
                            backing:NSBackingStoreBuffered
                              defer:NO];
            attached.releasedWhenClosed = NO;
            [w.window beginSheet:attached completionHandler:nil];
            assert(w.window.attachedSheet == attached);
            NSResponder *savedResponder = w.window.firstResponder;
            NSEvent *parentEsc = key(w, @"\x1b", 53);
            NSEvent *parentClick = click(w, NSEventTypeLeftMouseDown);
            assert(zenitEventBelongsToForeignWindowOrSheet(parentEsc));
            assert(zenitEventBelongsToForeignWindowOrSheet(parentClick));
            enqueue(@[parentEsc, parentClick]);
            pumpAppEventsWithTimeout(0);
            pumpAppEventsWithTimeout(0);
            assert(w.keyEventQueue.count == 0);
            assert(w.mouseButtonQueue.count == 0);
            assert(w.window.firstResponder == savedResponder);
            [w.window endSheet:attached returnCode:NSModalResponseCancel];
            [attached close];
            fprintf(stderr, "PASS: foreign window/sheet receives events without leaking to parent window\n");
        }
        macos_destroy_window(ptr);
    }
    return 0;
}
