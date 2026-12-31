#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreServices/CoreServices.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

static const int kZWSysEventOpenDir = 1;
static const int kZWSysEventOpenFile = 2;
static const int kZWSysEventOpenUrl = 3;
static const int kZWSysEventToggleScratchpad = 4;
static const int kZWSysEventClipScratchpad = 5;

static const size_t kZWSysMaxPayloadBytes = 256 * 1024;
static const NSUInteger kZWSysMaxQueueLength = 64;
static const OSType kZWSysHotKeySignature = 'ZWSK';
static const UInt32 kZWSysHotKeyScratchpadId = 1;

@interface ZWSysEvent : NSObject
@property (nonatomic) int kind;
@property (nonatomic, copy) NSData *payload;
@end

@implementation ZWSysEvent
@end

static NSMutableArray<ZWSysEvent *> *g_sys_events = nil;
static id g_sys_queue_lock = nil;

static void zw_sys_init_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_sys_queue_lock = [NSObject new];
        g_sys_events = [NSMutableArray array];
    });
}

static void zw_sys_post_wake(void) {
    dispatch_block_t wake = ^{
        if (!NSApp) return;
        NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                            location:NSZeroPoint
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                             subtype:0
                                               data1:0
                                               data2:0];
        if (event) [NSApp postEvent:event atStart:NO];
    };
    if (NSThread.isMainThread) wake();
    else dispatch_async(dispatch_get_main_queue(), wake);
}

static void zw_sys_enqueue(int kind, NSString *text) {
    NSData *bytes = nil;
    if (text.length > 0) {
        NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8.length > kZWSysMaxPayloadBytes) {
            // Trim safely on UTF-8 codepoint boundary.
            size_t len = kZWSysMaxPayloadBytes;
            const uint8_t *raw = (const uint8_t *)utf8.bytes;
            while (len > 0 && (raw[len] & 0xC0) == 0x80) len--;
            bytes = [NSData dataWithBytes:raw length:len];
        } else {
            bytes = utf8;
        }
    }
    zw_sys_init_queue();
    @synchronized (g_sys_queue_lock) {
        if (g_sys_events.count >= kZWSysMaxQueueLength) {
            [g_sys_events removeObjectAtIndex:0];
        }
        ZWSysEvent *ev = [ZWSysEvent new];
        ev.kind = kind;
        ev.payload = bytes ?: [NSData data];
        [g_sys_events addObject:ev];
    }
    zw_sys_post_wake();
}

static NSString *zw_sys_resolve_directory_path(NSURL *url) {
    if (!url || !url.isFileURL) return nil;
    NSURL *resolved = url.URLByResolvingSymlinksInPath ?: url;
    NSString *path = resolved.path;
    if (!path.length) return nil;
    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&isDir]) return nil;
    if (!isDir) {
        path = path.stringByDeletingLastPathComponent;
        if (!path.length) return nil;
    }
    return path;
}

@interface ZWServicesProvider : NSObject
- (void)openTerminalAtFolder:(NSPasteboard *)pboard userData:(NSString *)userData error:(NSString **)error;
- (void)clipToScratchpad:(NSPasteboard *)pboard userData:(NSString *)userData error:(NSString **)error;
- (void)handleGetURLEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
@end

@implementation ZWServicesProvider
- (void)openTerminalAtFolder:(NSPasteboard *)pboard userData:(NSString *)userData error:(NSString **)error {
    (void)userData;
    NSArray<NSURL *> *urls = [pboard readObjectsForClasses:@[NSURL.class]
                                                  options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSUInteger queued = 0;
    for (NSURL *url in urls) {
        NSString *dir = zw_sys_resolve_directory_path(url);
        if (dir.length > 0) {
            zw_sys_enqueue(kZWSysEventOpenDir, dir);
            queued++;
        }
    }
    if (queued == 0) {
        NSString *raw = [pboard stringForType:NSPasteboardTypeString];
        NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length > 0) {
            NSString *expanded = trimmed.stringByExpandingTildeInPath;
            NSURL *url = [NSURL fileURLWithPath:expanded];
            NSString *dir = zw_sys_resolve_directory_path(url);
            if (dir.length > 0) {
                zw_sys_enqueue(kZWSysEventOpenDir, dir);
                queued++;
            }
        }
    }
    if (queued == 0 && error) {
        *error = @"未找到可打开的目录路径。";
    }
}

- (void)clipToScratchpad:(NSPasteboard *)pboard userData:(NSString *)userData error:(NSString **)error {
    (void)userData;
    NSString *text = [pboard stringForType:NSPasteboardTypeString];
    if (!text.length) {
        if (error) *error = @"没有可记入临时笔记的文本。";
        return;
    }
    zw_sys_enqueue(kZWSysEventClipScratchpad, text);
}

- (void)handleGetURLEvent:(NSAppleEventDescriptor *)event withReplyEvent:(NSAppleEventDescriptor *)replyEvent {
    (void)replyEvent;
    NSString *raw = [event paramDescriptorForKeyword:keyDirectObject].stringValue;
    if (!raw.length) return;
    if (raw.length >= 11 && [[raw substringToIndex:11].lowercaseString isEqualToString:@"zerowork://"]) {
        zw_sys_enqueue(kZWSysEventOpenUrl, raw);
        return;
    }
    NSURL *url = [NSURL URLWithString:raw];
    if (!url) return;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if ([scheme isEqualToString:@"file"]) {
        id<NSApplicationDelegate> delegate = NSApp.delegate;
        if (delegate && [delegate respondsToSelector:@selector(application:openURLs:)]) {
            [delegate application:NSApp openURLs:@[url]];
        } else if (url.path.length > 0) {
            zw_sys_enqueue(kZWSysEventOpenFile, url.path);
        }
    }
}
@end

static ZWServicesProvider *g_services_provider = nil;
static EventHandlerRef g_hotkey_handler = NULL;
static EventHotKeyRef g_hotkey_ref = NULL;
static BOOL g_sys_started = NO;

static OSStatus zw_sys_hotkey_callback(EventHandlerCallRef nextHandler, EventRef event, void *userData) {
    (void)nextHandler;
    (void)userData;
    EventHotKeyID hotKeyID;
    OSStatus status = GetEventParameter(
        event,
        kEventParamDirectObject,
        typeEventHotKeyID,
        NULL,
        sizeof(hotKeyID),
        NULL,
        &hotKeyID
    );
    if (status == noErr &&
        hotKeyID.signature == kZWSysHotKeySignature &&
        hotKeyID.id == kZWSysHotKeyScratchpadId)
    {
        zw_sys_enqueue(kZWSysEventToggleScratchpad, @"");
        return noErr;
    }
    return eventNotHandledErr;
}

bool zw_sys_start(void) {
    if (!NSThread.isMainThread) return false;
    [NSApplication sharedApplication];
    if (g_sys_started) return true;
    zw_sys_init_queue();

    ZWServicesProvider *provider = [ZWServicesProvider new];
    g_services_provider = provider;
    [NSApp setServicesProvider:provider];

    [NSAppleEventManager.sharedAppleEventManager setEventHandler:provider
                                                     andSelector:@selector(handleGetURLEvent:withReplyEvent:)
                                                   forEventClass:kInternetEventClass
                                                      andEventID:kAEGetURL];

    EventTypeSpec eventType;
    eventType.eventClass = kEventClassKeyboard;
    eventType.eventKind = kEventHotKeyPressed;
    if (InstallApplicationEventHandler(&zw_sys_hotkey_callback, 1, &eventType, NULL, &g_hotkey_handler) == noErr) {
        EventHotKeyID hotKeyID;
        hotKeyID.signature = kZWSysHotKeySignature;
        hotKeyID.id = kZWSysHotKeyScratchpadId;
        // Option + Shift + N
        if (RegisterEventHotKey(
                kVK_ANSI_N,
                optionKey | shiftKey,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &g_hotkey_ref) != noErr)
        {
            g_hotkey_ref = NULL;
            RemoveEventHandler(g_hotkey_handler);
            g_hotkey_handler = NULL;
        }
    } else {
        g_hotkey_handler = NULL;
    }
    g_sys_started = YES;
    return true;
}

void zw_sys_stop(void) {
    if (!NSThread.isMainThread || !g_sys_started) return;
    if (g_hotkey_ref) {
        UnregisterEventHotKey(g_hotkey_ref);
        g_hotkey_ref = NULL;
    }
    if (g_hotkey_handler) {
        RemoveEventHandler(g_hotkey_handler);
        g_hotkey_handler = NULL;
    }
    [NSAppleEventManager.sharedAppleEventManager removeEventHandlerForEventClass:kInternetEventClass
                                                                      andEventID:kAEGetURL];
    if (NSApp.servicesProvider == g_services_provider) {
        [NSApp setServicesProvider:nil];
    }
    if (g_sys_queue_lock) {
        @synchronized (g_sys_queue_lock) {
            [g_sys_events removeAllObjects];
        }
    }
    g_services_provider = nil;
    g_sys_started = NO;
}

bool zw_sys_poll_event(int *kind_out, uint8_t *buf, size_t cap, size_t *len_out) {
    if (!kind_out || !len_out) return false;
    *len_out = 0;
    if (!g_sys_queue_lock) return false;
    ZWSysEvent *ev = nil;
    @synchronized (g_sys_queue_lock) {
        if (!g_sys_events.count) return false;
        ev = g_sys_events.firstObject;
        if (ev.payload.length > cap) {
            *kind_out = ev.kind;
            *len_out = ev.payload.length;
            return false;
        }
        [g_sys_events removeObjectAtIndex:0];
    }
    *kind_out = ev.kind;
    *len_out = ev.payload.length;
    if (ev.payload.length > 0 && buf) {
        memcpy(buf, ev.payload.bytes, ev.payload.length);
    }
    return true;
}

void zw_sys_activate_app(void) {
    if (!NSThread.isMainThread || !NSApp) return;
    [NSApp activateIgnoringOtherApps:YES];
    NSWindow *window = NSApp.mainWindow;
    if (!window) {
        for (NSWindow *candidate in NSApp.windows) {
            if (candidate.canBecomeMainWindow) {
                window = candidate;
                break;
            }
        }
    }
    [window deminiaturize:nil];
    [window makeKeyAndOrderFront:nil];
}

bool zw_sys_reveal_in_finder(const uint8_t *path_bytes, size_t path_len) {
    if (!NSThread.isMainThread || !path_bytes || !path_len) return false;
    NSString *path = [[NSString alloc] initWithBytes:path_bytes length:path_len encoding:NSUTF8StringEncoding];
    if (!path.length) return false;
    NSURL *url = [NSURL fileURLWithPath:path];
    if (!url) return false;
    [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
    return true;
}

bool zw_sys_open_file(const uint8_t *path_bytes, size_t path_len) {
    if (!NSThread.isMainThread || !path_bytes || !path_len) return false;
    NSString *path = [[NSString alloc] initWithBytes:path_bytes length:path_len encoding:NSUTF8StringEncoding];
    if (!path.length) return false;
    NSURL *url = [NSURL fileURLWithPath:path];
    if (!url) return false;
    return [NSWorkspace.sharedWorkspace openURL:url];
}

static NSString *zw_sys_cli_script_content(void) {
    return
        @"#!/bin/sh\n"
        @"# ZeroWork-Managed-CLI: v1\n"
        @"set -eu\n"
        @"percent_encode() {\n"
        @"  LC_ALL=C printf '%s' \"$1\" | /usr/bin/od -An -tx1 -v | /usr/bin/awk '\n"
        @"    BEGIN { split(\"0123456789ABCDEF\", hex, \"\"); }\n"
        @"    { for (i = 1; i <= NF; i++) {\n"
        @"        h = toupper($i);\n"
        @"        hi = index(\"0123456789ABCDEF\", substr(h, 1, 1)) - 1;\n"
        @"        lo = index(\"0123456789ABCDEF\", substr(h, 2, 1)) - 1;\n"
        @"        val = hi * 16 + lo;\n"
        @"        if ((val >= 48 && val <= 57) || (val >= 65 && val <= 90) || (val >= 97 && val <= 122) || val == 45 || val == 46 || val == 95 || val == 126) printf \"%c\", val;\n"
        @"        else printf \"%%%s\", h;\n"
        @"      } }'\n"
        @"}\n"
        @"resolve_path() {\n"
        @"  p=\"$1\"\n"
        @"  if [ -d \"$p\" ]; then\n"
        @"    (CDPATH= cd -- \"$p\" && pwd -P)\n"
        @"  else\n"
        @"    dir=$(dirname -- \"$p\")\n"
        @"    base=$(basename -- \"$p\")\n"
        @"    abs_dir=$(CDPATH= cd -- \"$dir\" 2>/dev/null && pwd -P || printf '%s' \"$dir\")\n"
        @"    if [ \"$abs_dir\" = \"/\" ]; then printf '/%s\\n' \"$base\"; else printf '%s/%s\\n' \"$abs_dir\" \"$base\"; fi\n"
        @"  fi\n"
        @"}\n"
        @"if [ \"$#\" -eq 0 ]; then\n"
        @"  exec /usr/bin/open -a ZeroWork\n"
        @"fi\n"
        @"case \"$1\" in\n"
        @"  -h|--help)\n"
        @"    printf 'Usage: zw [dir | file.md | zerowork://... | --scratchpad [0..4]]\\n'\n"
        @"    exit 0 ;;\n"
        @"  --scratchpad)\n"
        @"    if [ \"$#\" -ge 2 ]; then\n"
        @"      case \"$2\" in\n"
        @"        0|1|2|3|4) exec /usr/bin/open \"zerowork://scratchpad?slot=$2\" ;;\n"
        @"        *) printf 'zw: invalid scratchpad slot (expected 0..4)\\n' >&2; exit 2 ;;\n"
        @"      esac\n"
        @"    fi\n"
        @"    exec /usr/bin/open \"zerowork://scratchpad\" ;;\n"
        @"  zerowork://*)\n"
        @"    exec /usr/bin/open \"$1\" ;;\n"
        @"esac\n"
        @"FULL=$(resolve_path \"$1\")\n"
        @"KEY=file\n"
        @"if [ -d \"$FULL\" ]; then KEY=cwd; fi\n"
        @"ENC=$(percent_encode \"$FULL\")\n"
        @"exec /usr/bin/open \"zerowork://open?${KEY}=${ENC}\"\n";
}

static BOOL zw_sys_write_cli_script(NSString *targetPath) {
    NSString *parent = targetPath.stringByDeletingLastPathComponent;
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:parent]) {
        if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil]) {
            return NO;
        }
    }
    NSData *data = [zw_sys_cli_script_content() dataUsingEncoding:NSUTF8StringEncoding];
    NSString *tmpPath = [parent stringByAppendingPathComponent:[NSString stringWithFormat:@".zw.tmp.%d.%@", getpid(), NSUUID.UUID.UUIDString]];
    const char *tmpC = tmpPath.fileSystemRepresentation;
    const char *dstC = targetPath.fileSystemRepresentation;
    int fd = open(tmpC, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0755);
    if (fd < 0) return NO;
    BOOL ok = YES;
    size_t written = 0;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    while (written < data.length) {
        ssize_t n = write(fd, bytes + written, data.length - written);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        written += (size_t)n;
    }
    if (ok && fchmod(fd, 0755) != 0) ok = NO;
    if (ok && fsync(fd) != 0) ok = NO;
    close(fd);
    if (ok && rename(tmpC, dstC) != 0) ok = NO;
    if (!ok) unlink(tmpC);
    return ok;
}

static NSString *zw_sys_local_cli_path(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".local/bin/zw"];
}

static NSString *const kZWSysRegFingerprintKey = @"ZWSystemIntegrationRegisteredFingerprint";
static NSString *const kZWSysCliUninstalledKey = @"ZWCliUserUninstalled";

bool zw_sys_is_bundled_app(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    if (!bundle) return false;
    NSString *path = bundle.bundlePath ?: @"";
    NSString *bid = bundle.bundleIdentifier ?: @"";
    return [path hasSuffix:@".app"] && bid.length > 0;
}

static BOOL zw_sys_is_managed_cli(NSString *path) {
    if (!path.length) return NO;
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return NO;
    if (st.st_size <= 0 || st.st_size > 16384) return NO;
    if ((st.st_mode & 0111) == 0) return NO;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length == 0 || data.length > 16384) return NO;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return NO;
    if ([text containsString:@"# ZeroWork-Managed-CLI:"]) return YES;
    // Recognize legacy v0.9.0-v0.9.3 managed launcher so upgrades migrate cleanly.
    return [text containsString:@"zerowork://open?"] && [text containsString:@"urllib.parse.quote(full, safe='')"];
}

static BOOL zw_sys_copy_string(NSString *text, uint8_t *out, size_t cap, size_t *len_out) {
    NSData *utf8 = text.length ? [text dataUsingEncoding:NSUTF8StringEncoding] : [NSData data];
    if (len_out) *len_out = utf8.length;
    if (!out || utf8.length > cap) return NO;
    if (utf8.length > 0) memcpy(out, utf8.bytes, utf8.length);
    return YES;
}

bool zw_sys_install_cli(uint8_t *out_path, size_t cap, size_t *out_len) {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kZWSysCliUninstalledKey];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *candidates[2] = { @"/usr/local/bin/zw", zw_sys_local_cli_path() };
    NSString *installed = nil;
    for (int i = 0; i < 2; i++) {
        NSString *candidate = candidates[i];
        BOOL exists = [fm fileExistsAtPath:candidate];
        if (exists && !zw_sys_is_managed_cli(candidate)) continue;
        if (zw_sys_write_cli_script(candidate)) {
            installed = candidate;
            break;
        }
    }
    if (!installed) return false;
    return zw_sys_copy_string(installed, out_path, cap, out_len);
}

bool zw_sys_uninstall_cli(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *candidates[2] = { @"/usr/local/bin/zw", zw_sys_local_cli_path() };
    BOOL ok = YES;
    for (int i = 0; i < 2; i++) {
        NSString *candidate = candidates[i];
        if (zw_sys_is_managed_cli(candidate)) {
            NSError *err = nil;
            if (![fm removeItemAtPath:candidate error:&err]) ok = NO;
        }
    }
    if (ok) {
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:kZWSysCliUninstalledKey];
    }
    return ok;
}

int zw_sys_cli_status(uint8_t *path_out, size_t cap, size_t *len_out) {
    NSString *candidates[2] = { @"/usr/local/bin/zw", zw_sys_local_cli_path() };
    for (int i = 0; i < 2; i++) {
        if (zw_sys_is_managed_cli(candidates[i])) {
            zw_sys_copy_string(candidates[i], path_out, cap, len_out);
            return 1;
        }
    }
    if (len_out) *len_out = 0;
    return 0;
}

int zw_sys_markdown_default_status(uint8_t *name_out, size_t cap, size_t *len_out) {
    UTType *mdType = [UTType typeWithIdentifier:@"net.daringfireball.markdown"];
    if (!mdType) mdType = [UTType typeWithFilenameExtension:@"md"];
    if (!mdType) {
        if (len_out) *len_out = 0;
        return -1;
    }
    NSURL *appUrl = [NSWorkspace.sharedWorkspace URLForApplicationToOpenContentType:mdType];
    if (!appUrl) {
        if (len_out) *len_out = 0;
        return -1;
    }
    NSBundle *handlerBundle = [NSBundle bundleWithURL:appUrl];
    NSString *selfId = NSBundle.mainBundle.bundleIdentifier ?: @"com.zerowork.app";
    NSString *handlerId = handlerBundle.bundleIdentifier ?: @"";
    if (handlerId.length > 0 && [handlerId isEqualToString:selfId]) {
        zw_sys_copy_string(@"ZeroWork", name_out, cap, len_out);
        return 1;
    }
    NSString *name = [handlerBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (![name isKindOfClass:NSString.class] || !name.length) {
        name = [handlerBundle objectForInfoDictionaryKey:@"CFBundleName"];
    }
    if (![name isKindOfClass:NSString.class] || !name.length) {
        name = appUrl.URLByDeletingPathExtension.lastPathComponent ?: @"";
    }
    zw_sys_copy_string(name, name_out, cap, len_out);
    return 0;
}

bool zw_sys_set_default_markdown_app(void) {
    if (!NSThread.isMainThread || !zw_sys_is_bundled_app()) return false;
    NSURL *appUrl = NSBundle.mainBundle.bundleURL;
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier;
    if (!appUrl || !bundleId.length) return false;
    LSRegisterURL((__bridge CFURLRef)appUrl, true);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    OSStatus status = LSSetDefaultRoleHandlerForContentType(
        CFSTR("net.daringfireball.markdown"),
        kLSRolesEditor | kLSRolesViewer,
        (__bridge CFStringRef)bundleId
    );
#pragma clang diagnostic pop
    UTType *mdType = [UTType typeWithIdentifier:@"net.daringfireball.markdown"];
    if (mdType) {
        [NSWorkspace.sharedWorkspace setDefaultApplicationAtURL:appUrl
                                            toOpenContentType:mdType
                                            completionHandler:nil];
    }
    return status == noErr;
}

bool zw_sys_refresh_services(void) {
    if (!NSThread.isMainThread) return false;
    if (zw_sys_is_bundled_app() && NSBundle.mainBundle.bundleURL) {
        LSRegisterURL((__bridge CFURLRef)NSBundle.mainBundle.bundleURL, true);
    }
    NSUpdateDynamicServices();
    return true;
}

bool zw_sys_open_services_settings(void) {
    if (!NSThread.isMainThread) return false;
    NSURL *primary = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.Keyboard-Settings.extension"];
    if (primary && [NSWorkspace.sharedWorkspace openURL:primary]) return true;
    NSURL *fallback = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts"];
    return fallback && [NSWorkspace.sharedWorkspace openURL:fallback];
}

static void zw_sys_refresh_cli_if_needed(NSString *targetPath) {
    NSData *desired = [zw_sys_cli_script_content() dataUsingEncoding:NSUTF8StringEncoding];
    NSData *existing = [NSData dataWithContentsOfFile:targetPath];
    if (existing && [existing isEqualToData:desired]) return;
    (void)zw_sys_write_cli_script(targetPath);
}

void zw_sys_bootstrap_integration(void) {
    if (!NSThread.isMainThread) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (zw_sys_is_bundled_app()) {
        NSBundle *bundle = NSBundle.mainBundle;
        NSString *ver = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"";
        NSString *rel = [bundle objectForInfoDictionaryKey:@"ZeroWorkReleaseVersion"] ?: @"";
        NSString *fp = [NSString stringWithFormat:@"%@|%@|%@", bundle.bundlePath ?: @"", ver, rel];
        NSString *saved = [defaults stringForKey:kZWSysRegFingerprintKey];
        if (!saved || ![saved isEqualToString:fp]) {
            LSRegisterURL((__bridge CFURLRef)bundle.bundleURL, true);
            NSUpdateDynamicServices();
            [defaults setObject:fp forKey:kZWSysRegFingerprintKey];
        }
    }
    if (![defaults boolForKey:kZWSysCliUninstalledKey]) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *sysPath = @"/usr/local/bin/zw";
        NSString *localPath = zw_sys_local_cli_path();
        BOOL sysExists = [fm fileExistsAtPath:sysPath];
        BOOL localExists = [fm fileExistsAtPath:localPath];
        if (sysExists && zw_sys_is_managed_cli(sysPath)) {
            zw_sys_refresh_cli_if_needed(sysPath);
        } else if (localExists && zw_sys_is_managed_cli(localPath)) {
            zw_sys_refresh_cli_if_needed(localPath);
        } else if (!sysExists && !localExists) {
            (void)zw_sys_write_cli_script(localPath);
        }
    }
}
