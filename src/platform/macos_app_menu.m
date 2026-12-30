#import <AppKit/AppKit.h>

extern void zw_update_open(void);
extern const char *zw_update_current_version(void);
extern bool zw_sys_install_cli(uint8_t *out_path, size_t cap, size_t *out_len);
static NSString *versionMetadata;
static NSString *updateMenuTitle;
static void applyMenuBranding(void);
static char mainMenuObservation;
static BOOL observingMainMenu;
@interface ZWUpdateMenuAction : NSObject
- (void)check:(id)sender;
- (void)installCli:(id)sender;
- (void)about:(id)sender;
@end
@implementation ZWUpdateMenuAction
- (void)check:(id)sender { zw_update_open(); }
- (void)installCli:(id)sender {
    (void)sender;
    uint8_t buf[1024];
    size_t len = 0;
    NSAlert *alert = [NSAlert new];
    if (zw_sys_install_cli(buf, sizeof(buf), &len) && len <= sizeof(buf)) {
        NSString *path = [[NSString alloc] initWithBytes:buf length:len encoding:NSUTF8StringEncoding];
        alert.messageText = @"已安装命令行工具 zw";
        BOOL inLocal = [path containsString:@"/.local/bin/"];
        alert.informativeText = inLocal
            ? [NSString stringWithFormat:@"安装位置：%@\n\n如需直接调用，请确认 ~/.local/bin 已加入 PATH。", path]
            : [NSString stringWithFormat:@"安装位置：%@\n\n现在可以在终端中使用 zw .、zw <文件.md> 或 zw --scratchpad。", path];
    } else {
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = @"无法安装命令行工具 zw";
        alert.informativeText = @"没有写入 /usr/local/bin 或 ~/.local/bin 的权限。";
    }
    [alert addButtonWithTitle:@"好"];
    [alert runModal];
}
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context == &mainMenuObservation) {
        applyMenuBranding();
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}
- (void)about:(id)sender {
    NSString *version = [NSString stringWithFormat:@"%s · %@", zw_update_current_version(), versionMetadata];
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        NSAboutPanelOptionApplicationName: @"ZeroWork",
        NSAboutPanelOptionApplicationVersion: version,
        NSAboutPanelOptionVersion: @"",
        NSAboutPanelOptionCredits: [[NSAttributedString alloc] initWithString:@""]
    }];
}
@end
static ZWUpdateMenuAction *updateMenuAction;

static BOOL isLegacyZenitMenuAction(SEL action) {
    if (!action) return NO;
    return action == NSSelectorFromString(@"zenitNewFileDialog:") ||
           action == NSSelectorFromString(@"zenitNewWindow:") ||
           action == NSSelectorFromString(@"zenitOpenFile:") ||
           action == NSSelectorFromString(@"zenitOpenFolder:") ||
           action == NSSelectorFromString(@"zenitSaveAs:") ||
           action == NSSelectorFromString(@"zenitCloseWindow:") ||
           action == NSSelectorFromString(@"zenitInstallCli:");
}

static BOOL menuContainsAction(NSMenu *menu, SEL action) {
    if (!menu || !action) return NO;
    for (NSMenuItem *item in menu.itemArray) {
        if (item.action == action) return YES;
    }
    return NO;
}

static void stripLegacyZenitMenuItems(NSMenu *menu) {
    if (!menu) return;
    for (NSMenuItem *item in menu.itemArray.copy) {
        if (isLegacyZenitMenuAction(item.action)) {
            [menu removeItem:item];
        } else if (item.submenu) {
            stripLegacyZenitMenuItems(item.submenu);
        }
    }
    // Removing legacy items can leave leading, trailing, or consecutive separators.
    for (NSInteger i = menu.numberOfItems - 1; i > 0; --i) {
        if ([menu itemAtIndex:i].isSeparatorItem && [menu itemAtIndex:i - 1].isSeparatorItem) {
            [menu removeItemAtIndex:i];
        }
    }
    while (menu.numberOfItems > 0 && [menu itemAtIndex:0].isSeparatorItem) {
        [menu removeItemAtIndex:0];
    }
    while (menu.numberOfItems > 0 && [menu itemAtIndex:menu.numberOfItems - 1].isSeparatorItem) {
        [menu removeItemAtIndex:menu.numberOfItems - 1];
    }
}

// AppKit caches the top-level item separately from its submenu title.
// Keep native actions and shortcuts, but do not expose the framework's CLI or
// legacy ZDoc menu items backed by the unconsumed g_menu_actions queue.
static void applyMenuBranding(void) {
    if (![NSThread isMainThread] || !NSApp) return;
    NSProcessInfo.processInfo.processName = @"ZeroWork";
    NSMenu *mainMenu = NSApp.mainMenu;
    NSMenuItem *appMenuItem = mainMenu.itemArray.firstObject;
    NSMenu *appMenu = appMenuItem.submenu;
    if (!appMenu) return;
    appMenuItem.title = @"ZeroWork";
    appMenu.title = @"ZeroWork";
    if (![appMenu itemWithTag:59301]) {
        NSMenuItem *update = [[NSMenuItem alloc] initWithTitle:updateMenuTitle ?: @"检查更新…" action:@selector(check:) keyEquivalent:@""];
        update.target = updateMenuAction; update.tag = 59301; [appMenu insertItem:update atIndex:MIN(1, appMenu.numberOfItems)];
    } else if (updateMenuTitle) {
        [appMenu itemWithTag:59301].title = updateMenuTitle;
    }
    if (![appMenu itemWithTag:59302]) {
        NSMenuItem *cli = [[NSMenuItem alloc] initWithTitle:@"安装命令行工具 (zw)…" action:@selector(installCli:) keyEquivalent:@""];
        cli.target = updateMenuAction; cli.tag = 59302;
        [appMenu insertItem:cli atIndex:MIN(2, appMenu.numberOfItems)];
    }
    stripLegacyZenitMenuItems(appMenu);
    for (NSMenuItem *topItem in mainMenu.itemArray.copy) {
        if (topItem == appMenuItem || !topItem.submenu) continue;
        NSMenu *sub = topItem.submenu;
        BOOL isLegacyFileMenu = [sub.title isEqualToString:@"File"] && (
            menuContainsAction(sub, NSSelectorFromString(@"zenitOpenFile:")) ||
            menuContainsAction(sub, NSSelectorFromString(@"zenitNewFileDialog:")) ||
            menuContainsAction(sub, NSSelectorFromString(@"zenitNewWindow:"))
        );
        if (isLegacyFileMenu) {
            [mainMenu removeItem:topItem];
        } else {
            stripLegacyZenitMenuItems(sub);
        }
    }
    for (NSMenuItem *item in appMenu.itemArray) {
        if (item.action == @selector(orderFrontStandardAboutPanel:) || item.action == @selector(about:)) {
            item.title = @"关于 ZeroWork";
            item.target = updateMenuAction;
            item.action = @selector(about:);
        } else if (item.action == @selector(hide:)) {
            item.title = @"隐藏 ZeroWork";
        } else if (item.action == @selector(hideOtherApplications:)) {
            item.title = @"隐藏其他";
        } else if (item.action == @selector(unhideAllApplications:)) {
            item.title = @"显示全部";
        } else if (item.action == @selector(terminate:)) {
            item.title = @"退出 ZeroWork";
        }
    }
}

// The framework replaces mainMenu again when AppKit finishes launching.
// Reapply branding to that menu and any later replacement, without polling.
void zw_app_menu_apply_branding(const char *metadata) {
    if (![NSThread isMainThread] || !NSApp) return;
    versionMetadata = [NSString stringWithUTF8String:metadata];
    if (!updateMenuAction) updateMenuAction = [ZWUpdateMenuAction new];
    if (!observingMainMenu) {
        [NSApp addObserver:updateMenuAction forKeyPath:@"mainMenu" options:0 context:&mainMenuObservation];
        observingMainMenu = YES;
    }
    applyMenuBranding();
}

void zw_app_menu_set_update_title(const char *title) {
    if (![NSThread isMainThread] || !NSApp) return;
    updateMenuTitle = title && title[0] ? [NSString stringWithUTF8String:title] : @"检查更新…";
    NSMenu *appMenu = NSApp.mainMenu.itemArray.firstObject.submenu;
    NSMenuItem *item = [appMenu itemWithTag:59301];
    if (item && ![item.title isEqualToString:updateMenuTitle]) item.title = updateMenuTitle;
}
