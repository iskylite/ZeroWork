// Linked only into the UI automation executable. Redirect every general-
// pasteboard request in *this process*, not just the Note editor's happy path,
// before any paste event can be driven. Other applications' boards are never
// read or modified. No path or arbitrary clipboard payload is accepted.
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSPasteboard *fixtureBoard;
static id fixturePasteboard(id receiver, SEL selector) {
    (void)receiver;
    (void)selector;
    return fixtureBoard;
}
static void releaseFixture(void) {
    @autoreleasepool {
        [fixtureBoard releaseGlobally];
        fixtureBoard = nil;
    }
}

@interface ZWNotesPasteFixture : NSObject
@end
@implementation ZWNotesPasteFixture
+ (void)load {
    const char *selected = getenv("ZW_TEST_NOTES_CLIPBOARD");
    if (!selected || strcmp(selected, "rich-table") != 0) return;
    @autoreleasepool {
        fixtureBoard = [NSPasteboard pasteboardWithUniqueName];
        Method getter = class_getClassMethod(NSPasteboard.class, @selector(generalPasteboard));
        if (!fixtureBoard || !getter) _Exit(72);
        method_setImplementation(getter, (IMP)fixturePasteboard);
        if (NSPasteboard.generalPasteboard != fixtureBoard) _Exit(72);
        if (atexit(releaseFixture) != 0) _Exit(72);

        NSPasteboardItem *item = [NSPasteboardItem new];
        NSString *html = @"<p><strong>节点🪶</strong></p><table><tr><th>项目</th><th>值</th></tr><tr><td>带宽</td><td>42</td></tr></table>";
        if (![item setData:[html dataUsingEncoding:NSUTF8StringEncoding] forType:NSPasteboardTypeHTML] ||
            ![item setString:@"ZW_TEST_PLAIN_ONLY" forType:NSPasteboardTypeString]) _Exit(72);
        [fixtureBoard clearContents];
        if (![fixtureBoard writeObjects:@[item]]) _Exit(72);
        fprintf(stderr, "ZW_TEST_NOTES_CLIPBOARD_PRIVATE\n");
    }
}
@end
