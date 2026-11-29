// Test driver only, compiled into the temporary Note fixture home. No global key
// posting, switching input sources, AX crawling or screen recording. The owning
// Node runner supplies the exact executable path and process ID from spawn().
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>
#include <stdlib.h>
#include <unistd.h>

static id ax(AXUIElementRef e, CFStringRef key) {
    CFTypeRef v = NULL;
    return AXUIElementCopyAttributeValue(e,key,&v) == kAXErrorSuccess ? CFBridgingRelease(v) : nil;
}
static BOOL objectsInNoteProcess(NSRunningApplication *target, NSString *requested) {
    NSString *actual = target.executableURL.path.stringByResolvingSymlinksInPath;
    BOOL fixture = [actual hasSuffix:@"/NoteInputAcceptance.app/Contents/MacOS/zerowork"] &&
        [target.bundleIdentifier isEqual:@"dev.zerowork.notes.input-acceptance"] &&
        [[[actual componentsSeparatedByString:@"/"] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@",@"zw-notes-native-"]] count]==1;
    return actual && [actual isEqual:requested.stringByResolvingSymlinksInPath] &&
        ![actual hasPrefix:@"/Applications/"] && ([actual hasSuffix:@"/bin/zerowork"] || fixture);
}
static int pressSave(AXUIElementRef sheet, NSString *label) {
    NSMutableArray *items=[NSMutableArray arrayWithObject:(__bridge id)sheet];
    id def=ax(sheet,kAXDefaultButtonAttribute);
    if (def) [items addObject:def];
    NSMutableArray *labels=[NSMutableArray array];
    for (NSUInteger i=0; items.count && i<600; ++i) {
        id obj=items.lastObject; [items removeLastObject];
        AXUIElementRef item=(__bridge AXUIElementRef)obj;
        if ([ax(item,kAXRoleAttribute) isEqual:(__bridge NSString *)kAXButtonRole]) {
            NSString *title=ax(item,kAXTitleAttribute) ?: @"";
            NSString *descr=ax(item,kAXDescriptionAttribute) ?: @"";
            if ([title isEqual:label] || [descr isEqual:label]) {
                if ([ax(item,kAXEnabledAttribute) boolValue])
                    return AXUIElementPerformAction(item,kAXPressAction)==kAXErrorSuccess ? 0 : 8;
            }
            [labels addObject:title.length ? title : descr];
        }
        NSArray *child=ax(item,kAXChildrenAttribute);
        if (child) [items addObjectsFromArray:child];
    }
    fprintf(stderr,"Own panel buttons: %s\n",[[labels componentsJoinedByString:@"/"] UTF8String]); return 9;
}
static int confirmPanel(pid_t pid, NSString *expected, NSString *label) {
    if (pid < 2 || !AXIsProcessTrusted() || !objectsInNoteProcess(
        [NSRunningApplication runningApplicationWithProcessIdentifier:pid],expected)) return 4;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    NSArray *windows = ax(app,kAXWindowsAttribute); CFRelease(app);
    NSMutableArray *pending = [NSMutableArray arrayWithArray:windows ?: @[]];
    NSUInteger count=0, checkedSheets=0;
    while (pending.count && ++count < 900) {
        id obj = pending.lastObject; [pending removeLastObject];
        AXUIElementRef item = (__bridge AXUIElementRef)obj;
        NSString *role = ax(item,kAXRoleAttribute);
        if ([role isEqual:(__bridge NSString *)kAXSheetRole]) {
            ++checkedSheets;
            return pressSave(item,label);
        }
        NSArray *children = ax(item,kAXChildrenAttribute);
        if (children) [pending addObjectsFromArray:children];
    }
    fprintf(stderr, "Scoped save sheet not ready (windows=%lu sheets=%lu nodes=%lu)\n",(unsigned long)windows.count,(unsigned long)checkedSheets,(unsigned long)count);
    return 9;
}
static NSDictionary *systemState(pid_t captureCandidatesFor) {
    TISInputSourceRef current = TISCopyCurrentKeyboardInputSource();
    if (!current) return nil;
    NSString *source = [(__bridge NSString *)TISGetInputSourceProperty(current, kTISPropertyInputSourceID) copy];
    CFRelease(current);
    NSWorkspace *ws = NSWorkspace.sharedWorkspace;
    pid_t front = ws.frontmostApplication.processIdentifier;
        NSMutableDictionary *out = [@{@"source":source ?: @"",@"front":@(front),
                                      @"uptime":@(NSProcessInfo.processInfo.systemUptime)} mutableCopy];
        out[@"frontWindow"]=@0;
        NSArray *screen = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly|kCGWindowListExcludeDesktopElements,kCGNullWindowID));
        for (NSDictionary *w in screen) {
            if ([w[(id)kCGWindowOwnerPID] intValue]==front && [w[(id)kCGWindowLayer] intValue]==0 && [w[(id)kCGWindowAlpha] doubleValue]>0) {
                out[@"frontWindow"]=w[(id)kCGWindowNumber]; break;
            }
        }
        if (captureCandidatesFor>0) {
            NSMutableArray *owned=[NSMutableArray array];
            for (NSDictionary *w in screen) {
                if ([w[(id)kCGWindowOwnerPID] intValue]==captureCandidatesFor &&
                    [w[(id)kCGWindowAlpha] doubleValue]>0 && [w[(id)kCGWindowIsOnscreen] boolValue])
                    [owned addObject:w[(id)kCGWindowNumber]];
            }
            out[@"ownedOnScreen"]=owned;
        }
        if (captureCandidatesFor==front && front>0) {
            NSMutableDictionary *owners = [NSMutableDictionary new];
            for (NSRunningApplication *app in ws.runningApplications) {
                NSString *id = app.bundleIdentifier;
                if ([id isEqual:@"com.apple.inputmethod.SCIM"] || [id isEqual:@"com.apple.SCIM-Container"] || [id isEqual:@"com.apple.TextInputMenuAgent"] ||
                    [id isEqual:@"com.apple.TextInputUI.xpc.CursorUIViewService"])
                    owners[@(app.processIdentifier)] = id;
            }
            NSArray *windows = screen;
            NSMutableArray *found = [NSMutableArray new];
            for (NSDictionary *w in windows) {
                NSString *owner = owners[w[(id)kCGWindowOwnerPID]];
                if (!owner) continue;
                NSDictionary *b = w[(id)kCGWindowBounds];
                // Skip input indicators, menu-bar items and invisible placeholder windows.
                if ([b[@"Width"] doubleValue] < 80 || [b[@"Height"] doubleValue] < 23 ||
                    [b[@"Width"] doubleValue] > 1100 || [b[@"Height"] doubleValue] > 500 ||
                    [w[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
                [found addObject:@{@"id":w[(id)kCGWindowNumber], @"owner":owner,
                                    @"x":b[@"X"], @"y":b[@"Y"], @"w":b[@"Width"], @"h":b[@"Height"]}];
            }
            out[@"candidates"] = found;
        } else out[@"candidates"] = @[];
        return out;
}

static BOOL emit(NSDictionary *state) {
    if (!state) return NO;
    NSData *data=[NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    if (!data) return NO;
    fwrite(data.bytes,1,data.length,stdout); fputc('\n',stdout);
    return fflush(stdout)==0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2 || argc > 5) return 2;
        NSString *action=@(argv[1]);
        if ([action isEqual:@"confirm-panel"] && argc == 5 && (!strcmp(argv[4],"导出") || !strcmp(argv[4],"保存")))
            return confirmPanel(atoi(argv[2]), @(argv[3]), @(argv[4]));
        if ([action isEqual:@"focused"] && argc==2) return emit(systemState(0)) ? 0 : 3;
        if ([action isEqual:@"watch"] && argc==4) {
            pid_t pid=atoi(argv[2]);
            NSString *path=@(argv[3]);
            // AppKit's workspace properties are refreshed on the main run loop,
            // not by polling inside usleep. The heartbeat makes this testable
            // without changing system focus; only observe our verified target.
            NSRunLoop *runLoop=NSRunLoop.mainRunLoop;
            NSPort *keepAlive=[NSMachPort port];
            [runLoop addPort:keepAlive forMode:NSRunLoopCommonModes];
            __block NSUInteger runLoopTicks=0;
            NSTimer *heartbeat=[NSTimer timerWithTimeInterval:.05 repeats:YES block:^(NSTimer *tick) {
                (void)tick; ++runLoopTicks;
            }];
            [runLoop addTimer:heartbeat forMode:NSRunLoopCommonModes];
            const NSTimeInterval until=NSProcessInfo.processInfo.systemUptime+500;
            while (NSProcessInfo.processInfo.systemUptime<until) {
                @autoreleasepool {
                    NSRunningApplication *target=[NSRunningApplication runningApplicationWithProcessIdentifier:pid];
                    if (pid<2 || !objectsInNoteProcess(target,path)) return 4;
                    NSMutableDictionary *state=[systemState(pid) mutableCopy];
                    state[@"ownedDockName"]=target.localizedName ?: @"";
                    state[@"ownedActivationPolicy"]=@(target.activationPolicy);
                    state[@"ownedHidden"]=@(target.hidden);
                    state[@"runLoopTicks"]=@(runLoopTicks);
                    if (!emit(state)) return 3;
                    [runLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.10]];
                }
            }
            return 0;
        }
        return 2;
    }
}
