// Native acceptance only. The ordinary app and shipping builds do not link this file.
// Exercise the *real* save sheet, retaining its genuine callback and URL. Restrict
// every action to an owned temporary home. No system-wide key or source changes.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <sys/stat.h>
#import <stdatomic.h>
#import <unistd.h>

static IMP originalSavePanel;
static NSUInteger sheetNumber;

static NSString *testHome(void) {
    NSProcessInfo *process = NSProcessInfo.processInfo;
    NSDictionary *env = process.environment;
    NSString *home = [env[@"HOME"] stringByResolvingSymlinksInPath];
    NSString *tmp = [NSTemporaryDirectory() stringByResolvingSymlinksInPath];
    struct stat info;
    if (![env[@"CFFIXED_USER_HOME"] isEqualToString:env[@"HOME"]] ||
        ![NSHomeDirectory().stringByResolvingSymlinksInPath isEqualToString:home] ||
        ![home.stringByDeletingLastPathComponent isEqualToString:tmp.stringByStandardizingPath] ||
        ![home.lastPathComponent hasPrefix:@"zw-notes-native-"] ||
        lstat(home.fileSystemRepresentation, &info) || !S_ISDIR(info.st_mode) ||
        info.st_uid != geteuid() || (info.st_mode & 077)) return nil;
    return home;
}

static id fixtureSavePanel(id receiver, SEL selector) {
    NSSavePanel *panel = ((id(*)(id, SEL))originalSavePanel)(receiver, selector);
    NSString *home = testHome();
    if (!panel || !home || NSApp.active) _Exit(72);
    NSUInteger n = ++sheetNumber;
    if (n > 6) _Exit(72);
    // AppKit only permits choosing an initial directory *before* the sheet runs.
    // Do not replace the name supplied by the Note or fill in a fabricated result.
    panel.directoryURL = [NSURL fileURLWithPath:home isDirectory:YES];
    NSString *ext = n <= 2 ? @"html" : n <= 4 ? @"pdf" : @"md";
    NSString *leaf = [@"原生笔记验收" stringByAppendingPathExtension:ext];
    NSString *dest = [home stringByAppendingPathComponent:leaf];
    __weak NSSavePanel *weak = panel;
    NSTimer *timer;
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 12;
    timer = [NSTimer timerWithTimeInterval:0.08 repeats:YES block:^(NSTimer *tick) {
        NSSavePanel *sheet = weak;
        if (!sheet || NSProcessInfo.processInfo.systemUptime > deadline || NSApp.active) {
            fprintf(stderr, "ZW_NOTE_PANEL_FAIL %lu attached=%d active=%d extok=%d dirok=%d\n", (unsigned long)n, sheet.sheetParent!=nil, NSApp.active, [sheet.nameFieldStringValue isEqualToString:leaf], [sheet.directoryURL.path.stringByResolvingSymlinksInPath isEqualToString:home]);
            [tick invalidate];
            if (sheet.sheetParent) [sheet cancel:nil];
            return;
        }
        NSWindow *parent = sheet.sheetParent;
        if (!parent || parent.attachedSheet != sheet) return;
        NSString *selectedDir = sheet.directoryURL.path.stringByResolvingSymlinksInPath;
        if (![selectedDir isEqualToString:home] || ![sheet.nameFieldStringValue isEqualToString:leaf]) return;
        if ([NSFileManager.defaultManager fileExistsAtPath:dest]) _Exit(72);
        [tick invalidate];
        fprintf(stderr, "ZW_NOTE_PANEL_ACTION %lu %s %s\n", (unsigned long)n,
                n % 2 ? "cancel" : "save", ext.UTF8String);
        NSDate *until = [NSDate dateWithTimeIntervalSinceNow:8];
        NSTimer *finished = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *watch) {
            if (parent.attachedSheet == sheet && until.timeIntervalSinceNow > 0) return;
            fprintf(stderr, "ZW_NOTE_PANEL_%s %lu\n",
                    parent.attachedSheet == sheet ? "FAIL" : "DISMISSED", (unsigned long)n);
            [watch invalidate];
        }];
        [NSRunLoop.mainRunLoop addTimer:finished forMode:NSRunLoopCommonModes];
        // Some macOS releases forbid calling -ok: on the NSRemoteSavePanel
        // proxy (it throws). The external driver presses the real default
        // accessibility button, scoped to this process's attached sheet only.
        if (n % 2) [sheet cancel:nil];
    }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    return panel;
}

static IMP originalNextEvent, originalHandle, originalInsert;
static BOOL captureOnly, allowPresentation, watchedAnyKey, watchedSampleKey, committedSample;
static __weak NSWindow *manualWindow;
static __weak NSEvent *firstSampleEvent;
static _Atomic bool tookManualFocus=false, readyForInput=false;
static const int64_t queueMarker=INT64_C(0x5a574e4f54454c);
static NSMutableArray<NSEvent *> *ownedQueue;

static NSWindow *fixtureEditorWindow(void) {
    NSWindow *only = nil;
    for (NSWindow *win in NSApp.windows) {
        if (![win.delegate respondsToSelector:NSSelectorFromString(@"textInputEnabled")]) continue;
        if (only) return nil;
        only = win;
    }
    return only;
}
static int wrapperFlag(NSWindow *win, NSString *flag) {
    id wrapper = win.delegate;
    return [wrapper respondsToSelector:NSSelectorFromString(flag)] ? [[wrapper valueForKey:flag] boolValue] : -1;
}
static BOOL takeSignal(NSString *home, NSString *name) {
    const char *path = [home stringByAppendingPathComponent:name].fileSystemRepresentation;
    struct stat f;
    if (lstat(path,&f) || !S_ISREG(f.st_mode) || f.st_uid!=geteuid() || (f.st_mode&077) || f.st_size!=1) return NO;
    return unlink(path)==0;
}
static BOOL ownForeground(void) {
    return NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier==getpid();
}
static BOOL nativeFocus(NSWindow *win) {
    return win && NSApp.active && NSApp.keyWindow==win && win.keyWindow &&
        [win.firstResponder isKindOfClass:NSClassFromString(@"MetalView")];
}
static BOOL isPinyin(NSString *source) {
    return [source isEqualToString:@"com.apple.inputmethod.SCIM.ITABC"];
}
static BOOL manualReady(NSWindow *win) {
    return allowPresentation && ownForeground() && nativeFocus(win) &&
        wrapperFlag(win,@"textInputEnabled")==1 && wrapperFlag(win,@"keyboardIsolated")==0 &&
        isPinyin([(NSView *)win.firstResponder inputContext].selectedKeyboardInputSource);
}
static void arrangeLocalKeys(void) {
    // Synthetic AppKit keys are only available to the inactive, before-IME gate probe.
    NSString *home=testHome();
    if (!home) _Exit(72);
    ownedQueue = [NSMutableArray new];
    NSTimeInterval end=NSProcessInfo.processInfo.systemUptime+60;
    NSTimer *poll=[NSTimer timerWithTimeInterval:.025 repeats:YES block:^(NSTimer *timer) {
        if (NSProcessInfo.processInfo.systemUptime > end) { [timer invalidate]; return; }
        if (!takeSignal(home,@"owned-ime-key-45")) return;
        if (!captureOnly || NSApp.active || ownForeground()) _Exit(72);
        if (ownedQueue.count>20) _Exit(72);
        for (int down=1;down>=0;--down) {
            CGEventRef raw=CGEventCreateKeyboardEvent(NULL,45,down!=0);
            if (!raw) _Exit(72);
            CGEventSetFlags(raw,0);
            CGEventSetIntegerValueField(raw,kCGEventSourceUserData,queueMarker);
            NSEvent *e=[NSEvent eventWithCGEvent:raw]; CFRelease(raw);
            if (!e) _Exit(72);
            [ownedQueue addObject:e]; [NSApp postEvent:e atStart:NO];
        }
        fprintf(stderr,"ZW_NOTE_IME_LOCAL_POSTED uptime=%.6f code=45\n",NSProcessInfo.processInfo.systemUptime);
    }];
    [NSRunLoop.mainRunLoop addTimer:poll forMode:NSRunLoopCommonModes];
}
static BOOL claimFocusOnce(_Atomic bool *latch, BOOL presented, BOOL focused) {
    return presented && focused && !atomic_exchange(latch,true);
}
static void verifyFocusLatch(void) {
    _Atomic bool sample=false;
    if (claimFocusOnce(&sample,NO,YES) || claimFocusOnce(&sample,YES,NO) ||
        atomic_load(&sample) || !claimFocusOnce(&sample,YES,YES) ||
        !atomic_load(&sample) || claimFocusOnce(&sample,YES,YES)) _Exit(72);
    fprintf(stderr,"ZW_NOTE_IME_FOCUS_LATCH_CHECKED\n");
}
static void scheduleFixtureExit(int seconds, _Atomic bool *cancelIfSet, const char *trace) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)seconds*NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY,0), ^{
        if (cancelIfSet && atomic_load(cancelIfSet)) return;
        (void)write(STDERR_FILENO,trace,strlen(trace));
        kill(getpid(),SIGTERM);
    });
}
static void arrangeManualInput(void) {
    NSString *home=testHome();
    if (!home) _Exit(72);
    NSTimeInterval end=NSProcessInfo.processInfo.systemUptime+480;
    verifyFocusLatch();
    __block NSString *lastState=nil;
    __block BOOL visibilityVerified=NO;
    NSTimer *poll=[NSTimer timerWithTimeInterval:.05 repeats:YES block:^(NSTimer *timer) {
        if (NSProcessInfo.processInfo.systemUptime > end) { [timer invalidate]; return; }
        NSWindow *win=manualWindow ?: fixtureEditorWindow();
        BOOL front=ownForeground(), key=nativeFocus(win);
        BOOL available=win && win.canBecomeKeyWindow &&
            [win.firstResponder isKindOfClass:NSClassFromString(@"MetalView")] &&
            wrapperFlag(win,@"textInputEnabled")==1 && wrapperFlag(win,@"keyboardIsolated")==0;
        if (takeSignal(home,@"owned-note-show")) {
            if (!allowPresentation || !available || front || NSApp.active || manualWindow || win.visible ||
                NSApp.activationPolicy!=NSApplicationActivationPolicyAccessory) {
                fprintf(stderr,"ZW_NOTE_IME_EXPOSURE_REFUSED\n");
            } else {
                NSRect display=NSScreen.mainScreen.visibleFrame;
                if (NSWidth(display)<680 || NSHeight(display)<550) _Exit(72);
                manualWindow=win;
                // Expose only this test window, without ordering it key or activating the app.
                // Derive the frame from the current display rather than assuming screen origin 0.
                CGFloat width=MIN(880,NSWidth(display)-48);
                CGFloat height=MIN(620,NSHeight(display)-96);
                NSRect desired=NSMakeRect(NSMaxX(display)-width-32,NSMaxY(display)-height-66,width,height);
                win.title=@"ZeroWork Note 拼音测试";
                win.titleVisibility=NSWindowTitleVisible;
                if (![NSApp setActivationPolicy:NSApplicationActivationPolicyRegular]) _Exit(72);
                [win setFrame:desired display:YES];
                [win orderFrontRegardless];
                fprintf(stderr,"ZW_NOTE_IME_WINDOW_ORDERED uptime=%.6f visible=%d regular=%d foreground=%d\n",
                    NSProcessInfo.processInfo.systemUptime,win.visible,
                    NSApp.activationPolicy==NSApplicationActivationPolicyRegular,ownForeground() || NSApp.active);
                // Do not spend entry time while the user is merely locating our window.
                scheduleFixtureExit(190,&tookManualFocus,"ZW_NOTE_IME_EXPIRED wait-for-click\n");
            }
        }
        if (manualWindow && !visibilityVerified && !front && !NSApp.active && win.visible &&
            !win.keyWindow && win.windowNumber>0 && (win.occlusionState&NSWindowOcclusionStateVisible)) {
            visibilityVerified=YES;
            NSRect frame=win.frame;
            fprintf(stderr,"ZW_NOTE_IME_SCREEN_READY uptime=%.6f id=%ld width=%.0f height=%.0f\n",
                NSProcessInfo.processInfo.systemUptime,(long)win.windowNumber,NSWidth(frame),NSHeight(frame));
        }
        if (claimFocusOnce(&tookManualFocus,manualWindow!=nil,front || NSApp.active)) {
            fprintf(stderr,"ZW_NOTE_IME_FOCUS_WINDOW uptime=%.6f\n",NSProcessInfo.processInfo.systemUptime);
            scheduleFixtureExit(8,&readyForInput,"ZW_NOTE_IME_EXPIRED got-focus-but-not-editor\n");
        }
        BOOL pinyin=key && isPinyin([(NSView *)win.firstResponder inputContext].selectedKeyboardInputSource);
        BOOL ready=win==manualWindow && available && front && key && pinyin;
        if (ready && !atomic_exchange(&readyForInput,true)) {
            fprintf(stderr,"ZW_NOTE_IME_INPUT_READY uptime=%.6f window=%ld\n",
                    NSProcessInfo.processInfo.systemUptime,(long)win.windowNumber);
            // Allow sixty full seconds for the physical sample after editor focus.
            scheduleFixtureExit(65,NULL,"ZW_NOTE_IME_EXPIRED input-window\n");
        }
        NSString *state=[NSString stringWithFormat:@"ready=%d prepared=%d visible=%d external=%d active=%d key=%d pinyin=%d window=%ld",
                         ready,available,win.visible,front,NSApp.active,key,pinyin,(long)win.windowNumber];
        if (![state isEqual:lastState]) {
            lastState=state;
            fprintf(stderr,"ZW_NOTE_IME_READINESS %s\n",state.UTF8String);
        }
    }];
    [NSRunLoop.mainRunLoop addTimer:poll forMode:NSRunLoopCommonModes];
}
static BOOL observeHandle(NSTextInputContext *context, SEL selector, NSEvent *event) {
    BOOL test = event && event == firstSampleEvent &&
        [context.client isKindOfClass:NSClassFromString(@"MetalView")];
    if (test) fprintf(stderr,"ZW_NOTE_IME_HANDLE before uptime=%.6f source=%s\n",
                      NSProcessInfo.processInfo.systemUptime,context.selectedKeyboardInputSource.UTF8String ?: "none");
    BOOL handled=((BOOL(*)(id,SEL,id))originalHandle)(context,selector,event);
    if (test) fprintf(stderr,"ZW_NOTE_IME_HANDLE after uptime=%.6f source=%s handled=%d\n",
                      NSProcessInfo.processInfo.systemUptime,context.selectedKeyboardInputSource.UTF8String ?: "none",handled);
    return handled;
}
static NSEvent *observeQueue(NSApplication *app, SEL sel, NSEventMask mask, NSDate *until, NSRunLoopMode mode, BOOL dequeue) {
    NSEvent *ev=((NSEvent*(*)(id,SEL,NSEventMask,id,id,BOOL))originalNextEvent)(app,sel,mask,until,mode,dequeue);
    if(!ev || !dequeue || (ev.type!=NSEventTypeKeyDown && ev.type!=NSEventTypeKeyUp)) return ev;
    if (!captureOnly) {
        // Never log arbitrary keys/text. Only the first n of the instructed
        // sample, only inside our approved, focused test window.
        if (ev.type==NSEventTypeKeyDown && manualReady(manualWindow)) {
            const BOOL matchesN=ev.keyCode==45 || [ev.charactersIgnoringModifiers isEqualToString:@"n"];
            if (!watchedAnyKey) {
                watchedAnyKey=YES;
                fprintf(stderr,"ZW_NOTE_IME_FIRST_KEY_DELIVERED matchesExpectedN=%d normalPayload=%d\n",matchesN,ev.CGEvent!=NULL);
            }
            if (!watchedSampleKey && matchesN) {
                watchedSampleKey=YES;
                firstSampleEvent=ev;
                fprintf(stderr,"ZW_NOTE_IME_FIRST_N uptime=%.6f\n",NSProcessInfo.processInfo.systemUptime);
            }
            if (committedSample && ev.keyCode==53 && [(id)manualWindow.firstResponder hasMarkedText])
                fprintf(stderr,"ZW_NOTE_IME_CANCEL_KEY uptime=%.6f\n",NSProcessInfo.processInfo.systemUptime);
        }
        return ev;
    }
    CGEventRef cg=ev.CGEvent;
    int64_t tag=cg ? CGEventGetIntegerValueField(cg,kCGEventSourceUserData) : 0;
    NSUInteger own=[ownedQueue indexOfObjectIdenticalTo:ev];
    if (ownedQueue && own!=NSNotFound) [ownedQueue removeObjectAtIndex:own];
    if (tag!=queueMarker && (!ownedQueue || own==NSNotFound)) return ev;
    NSWindow *win=ev.window ?: NSApp.keyWindow ?: fixtureEditorWindow();
    fprintf(stderr,"ZW_NOTE_IME_QUEUED via=queue uptime=%.6f code=%u down=%d text=%d isolated=%d nativeKey=%d responder=%s foreground=%d\n",
            NSProcessInfo.processInfo.systemUptime,ev.keyCode,ev.type==NSEventTypeKeyDown,
            wrapperFlag(win,@"textInputEnabled"),wrapperFlag(win,@"keyboardIsolated"),win.keyWindow,
            win.firstResponder ? NSStringFromClass(win.firstResponder.class).UTF8String : "none", NSApp.active);
    return nil; // Gate probe stops its keys before IMK.
}
static IMP originalPreedit;
static void marked(id receiver, SEL selector, id text, NSRange selected, NSRange replacement) {
    if (manualReady(manualWindow) && receiver==manualWindow.firstResponder) {
        NSString *value=[text isKindOfClass:NSAttributedString.class] ? [text string] : text;
        NSString *source = [[receiver inputContext] selectedKeyboardInputSource];
        fprintf(stderr,"ZW_NOTE_IME_MARKED uptime=%.6f length=%lu exactN=%d source=%s\n",
                NSProcessInfo.processInfo.systemUptime, (unsigned long)value.length, [value isEqualToString:@"n"], source.UTF8String ?: "none");
    }
    ((void(*)(id,SEL,id,NSRange,NSRange))originalPreedit)(receiver,selector,text,selected,replacement);
}
static void insert(id receiver, SEL selector, id text, NSRange replacement) {
    if (manualReady(manualWindow) && receiver==manualWindow.firstResponder) {
        NSString *value=[text isKindOfClass:NSAttributedString.class] ? [text string] : text;
        if (!committedSample && [value isEqualToString:@"你好"]) {
            committedSample=YES;
            fprintf(stderr,"ZW_NOTE_IME_COMMITTED_SAMPLE uptime=%.6f\n",NSProcessInfo.processInfo.systemUptime);
        }
    }
    ((void(*)(id,SEL,id,NSRange))originalInsert)(receiver,selector,text,replacement);
}
@interface ZWNoteAppKitFixture : NSObject
@end
@implementation ZWNoteAppKitFixture
+ (void)load {
    const char *pinyin = getenv("ZW_TEST_NOTES_PINYIN");
    if (pinyin && (!strcmp(pinyin,"manual-stage") || !strcmp(pinyin,"manual-click") || !strcmp(pinyin,"gate-check"))) {
        @autoreleasepool {
            captureOnly=!strcmp(pinyin,"gate-check");
            allowPresentation=!strcmp(pinyin,"manual-click");
            if (!testHome() || strcmp(getenv("ZENIT_E2E_BACKGROUND") ?: "", "1") ||
                (allowPresentation && strcmp(getenv("ZW_NOTES_FOREGROUND_CONSENT") ?: "", "pinyin-click-only"))) _Exit(72);
            Method poll = class_getInstanceMethod(NSApplication.class,@selector(nextEventMatchingMask:untilDate:inMode:dequeue:));
            if (!poll) _Exit(72);
            originalNextEvent=method_setImplementation(poll,(IMP)observeQueue);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (captureOnly) arrangeLocalKeys(); else arrangeManualInput();
            });
            if (allowPresentation) {
                Method m = class_getInstanceMethod(NSClassFromString(@"MetalView"), @selector(setMarkedText:selectedRange:replacementRange:));
                if (!m) _Exit(72);
                originalPreedit = method_setImplementation(m, (IMP)marked);
                Method commit=class_getInstanceMethod(NSClassFromString(@"MetalView"),@selector(insertText:replacementRange:));
                if (!commit) _Exit(72);
                originalInsert=method_setImplementation(commit,(IMP)insert);
                Method handle=class_getInstanceMethod(NSTextInputContext.class,@selector(handleEvent:));
                if (!handle) _Exit(72);
                originalHandle=method_setImplementation(handle,(IMP)observeHandle);
                [NSNotificationCenter.defaultCenter addObserverForName:NSTextInputContextKeyboardSelectionDidChangeNotification
                    object:nil queue:nil usingBlock:^(NSNotification *notification) {
                        (void)notification;
                        if (manualWindow) fprintf(stderr,"ZW_NOTE_IME_SOURCE_CHANGE uptime=%.6f\n", NSProcessInfo.processInfo.systemUptime);
                    }];
            }
        }
        return;
    }
    const char *mode = getenv("ZW_TEST_NOTES_PANEL");
    if (!mode || strcmp(mode, "background") != 0) return;
    @autoreleasepool {
        if (!testHome() || strcmp(getenv("ZENIT_E2E_BACKGROUND") ?: "", "1") != 0) _Exit(72);
        Method make = class_getClassMethod(NSSavePanel.class, @selector(savePanel));
        if (!make) _Exit(72);
        originalSavePanel = method_setImplementation(make, (IMP)fixtureSavePanel);
        fprintf(stderr, "ZW_NOTE_PANEL_SCOPED\n");
    }
}
@end
