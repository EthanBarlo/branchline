/* Drives mac/shell.m with a window that is never shown. Run by mac/check.sh. */
#import <AppKit/AppKit.h>
#include <sys/wait.h>
#include "bridge.h"

static NSWindow *g_window;
static int g_failed, g_passed, g_wakes;

void *blood_mac_nswindow(uint64_t host) { return host == 1 ? (__bridge void *)g_window : NULL; }
uint64_t blood_ui_post_event(uint64_t h, uint64_t k, uint64_t m, int64_t a, int64_t b) { (void)k; (void)m; (void)a; (void)b; if (h == 1) g_wakes++; return 1; }

/* Stands in for the delegate Blood's shell installs. */
@interface UiAppDelegate : NSObject <NSApplicationDelegate>
@property int quits;
@end
@implementation UiAppDelegate
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)s { (void)s; self.quits++; return NSTerminateCancel; }
- (BOOL)applicationShouldHandleReopen:(NSApplication *)s hasVisibleWindows:(BOOL)f { (void)s; (void)f; return YES; }
- (void)cmdQuit:(id)s { (void)s; self.quits++; }
@end

static void check(BOOL ok, NSString *what) {
    if (ok) { g_passed++; return; }
    g_failed++;
    printf("FAIL %s\n", what.UTF8String);
}
static uint32_t next(NSString **said) {
    uint64_t t, len;
    uint32_t k = branchline_shell_next(&t, &len);
    NSMutableData *d = [NSMutableData dataWithLength:len];
    if (t) { branchline_result_copy(t, d.mutableBytes, len); branchline_result_free(t); }
    if (said) *said = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    return k;
}
static void drain(void) { while (next(NULL)) {} }
static NSMenuItem *item(NSString *title) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) { NSMenuItem *i = [top.submenu itemWithTitle:title]; if (i) return i; }
    return nil;
}
static void press(NSString *title) { NSMenuItem *i = item(title); [i.menu update]; if (i.isEnabled) [i.menu performActionForItemAtIndex:[i.menu indexOfItem:i]]; }
static NSString *run(NSString *tool, NSArray *args) {
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:tool];
    t.arguments = args;
    NSPipe *p = [NSPipe pipe];
    t.standardOutput = p;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    [t launchAndReturnError:nil];
    NSData *d = [p.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    return t.terminationStatus ? nil : [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
#define S(s) (const uint8_t *)(s).UTF8String, strlen((s).UTF8String)

static NSString *verify(NSString *path, NSString *ident, NSString *team, NSString *version) {
    uint64_t len, t = branchline_update_verify(S(path), S(ident), S(team), S(version), &len);
    if (!t) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:len];
    branchline_result_copy(t, d.mutableBytes, len);
    branchline_result_free(t);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

/* An app bundle that is a shell script, whose `opened` file records each launch. */
static NSString *fake_app(NSString *at, NSString *word, BOOL works, NSString *mark) {
    NSString *bin = [at stringByAppendingPathComponent:@"Contents/MacOS"];
    [NSFileManager.defaultManager createDirectoryAtPath:bin withIntermediateDirectories:YES attributes:nil error:nil];
    [word writeToFile:[at stringByAppendingPathComponent:@"word"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [(works ? [NSString stringWithFormat:@"rm -f '%@'\n", mark] : @"exit 1\n") writeToFile:[bin stringByAppendingPathComponent:@"run"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return at;
}
static NSString *word(NSString *app) { return [NSString stringWithContentsOfFile:[app stringByAppendingPathComponent:@"word"] encoding:NSUTF8StringEncoding error:nil]; }
static BOOL until(BOOL (^done)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:8];
    while (!done() && end.timeIntervalSinceNow > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    return done();
}

static void one_copy(NSString *dir, const char *me) {
    NSString *data = [dir stringByAppendingPathComponent:@"data folder"];
    check(branchline_shell_claim(S(data), S(@"")) == 1, @"the first copy takes the folder");
    drain();
    // A second copy of this program, started for the same folder with a repository.
    NSString *said = run(@(me), @[dir, @"second", data, @"/tmp/some repo"]);
    check([said isEqual:@"0"], @"a second copy hands over and stops");
    NSString *path = nil;
    check(next(NULL) == BL_REOPEN && next(&path) == BL_OPEN && [path isEqual:@"/tmp/some repo"], @"the first is told, with the repository");
    run(@(me), @[dir, @"second", data, @"here/.."]);
    check(next(NULL) == BL_REOPEN && next(&path) == BL_OPEN && [path isEqual:NSFileManager.defaultManager.currentDirectoryPath.stringByStandardizingPath], @"a relative path is made whole");
    check([run(@(me), @[dir, @"second", [dir stringByAppendingPathComponent:@"other"], @""]) isEqual:@"1"], @"another folder is another copy");
    branchline_shell_release();
    check([run(@(me), @[dir, @"second", data, @""]) isEqual:@"1"], @"the folder is free again afterwards");
}

static void menus(void) {
    UiAppDelegate *d = [UiAppDelegate new];
    branchline_shell_prepare();
    NSApp.delegate = d;
    NSMenu *bar = [NSMenu new];
    for (NSString *t in @[@"Branchline", @"Edit", @"View", @"Window"]) {
        NSMenuItem *top = [bar addItemWithTitle:@"" action:nil keyEquivalent:@""];
        top.submenu = [[NSMenu alloc] initWithTitle:t];
        [top.submenu addItemWithTitle:[@"Own " stringByAppendingString:t] action:nil keyEquivalent:@""];
    }
    NSApp.mainMenu = bar;
    check(branchline_shell_attach(2) == 0 && branchline_shell_attach(1) == 1, @"attaches to a real window only");
    branchline_shell_attach(1);
    drain();
    NSArray *titles = [[bar.itemArray valueForKey:@"submenu"] valueForKey:@"title"];
    check([titles isEqual:@[@"Branchline", @"File", @"Edit", @"View", @"Go", @"Window", @"Help"]], [@"menus: " stringByAppendingString:[titles componentsJoinedByString:@","]]);
    check(item(@"Own Branchline") && item(@"Own View"), @"Blood's own items stay");
    g_wakes = 0;
    NSDictionary *kinds = @{@"Settings…": @(BL_SETTINGS), @"Check for Updates…": @(BL_UPDATES), @"New Review": @(BL_NEW_REVIEW), @"Add Project…": @(BL_ADD_PROJECT),
                            @"Review": @(BL_REVIEW), @"Git": @(BL_GIT), @"Reload": @(BL_RELOAD), @"Branchline Help": @(BL_HELP)};
    for (NSString *t in kinds) { press(t); check(next(NULL) == [kinds[t] unsignedIntValue], [@"menu " stringByAppendingString:t]); }
    check(g_wakes == (int)kinds.count, @"each wakes the window");
    press(@"Back");
    check(next(NULL) == 0, @"Back is off with nowhere to go");
    branchline_shell_menu(1 | 2 | 8);
    press(@"Back"); press(@"Forward"); press(@"Reload");
    check(next(NULL) == BL_BACK && next(NULL) == BL_FORWARD && next(NULL) == 0, @"menu state is followed");
    check(item(@"Git").state == NSControlStateValueOn && item(@"Review").state == NSControlStateValueOff, @"the shown tab is ticked");
    branchline_shell_menu(1 | 4 | 16);
    press(@"Back"); press(@"Reload"); press(@"New Review");
    check(next(NULL) == 0, @"everything is off while updating");
    branchline_shell_menu(4);
    NSEvent *key = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:0
                                     context:nil characters:@"," charactersIgnoringModifiers:@"," isARepeat:NO keyCode:43];
    check([bar.itemArray[0].submenu performKeyEquivalent:key] && next(NULL) == BL_SETTINGS, @"Command-comma");

    check([d applicationShouldHandleReopen:NSApp hasVisibleWindows:NO] && next(NULL) == BL_REOPEN, @"the Dock icon reopens");
    check([d applicationShouldTerminate:NSApp] == NSTerminateCancel && next(NULL) == BL_QUIT && d.quits == 1, @"quitting is told apart from closing");
    [d cmdQuit:nil];
    check(next(NULL) == BL_QUIT && d.quits == 2, @"so is Command-Q");
    [(id)d application:NSApp openURLs:@[[NSURL fileURLWithPath:@"/tmp/a b"], [NSURL URLWithString:@"https://example.test"]]];
    NSString *path = nil;
    check(next(&path) == BL_OPEN && [path isEqual:@"/tmp/a b"] && next(NULL) == 0, @"opened folders arrive, other addresses don't");
}

static void window(void) {
    double f[4];
    NSRect was = g_window.frame;
    check(branchline_shell_frame(1, f, 4) && f[0] == was.origin.x && f[2] == 700 && f[3] == 500, @"frame in content size");
    check(!branchline_shell_frame(2, f, 4) && !branchline_shell_frame(1, f, 3), @"no window, no frame");
    drain();
    [g_window setFrameOrigin:NSMakePoint(30, 40)];
    [g_window setFrameOrigin:NSMakePoint(31, 41)];
    check(next(NULL) == BL_MOVED && next(NULL) == 0, @"moves are told once");
    uint32_t before = branchline_shell_look(1);
    check((before & 19) == 16, @"a closed window is neither visible nor focused");
    NSApp.appearance = [NSAppearance appearanceNamed:before & 4 ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
    check(until(^{ return (BOOL)((branchline_shell_look(1) & 4) != (before & 4)); }) && next(NULL) == BL_APPEARANCE, @"appearance changes are told");
    NSApp.appearance = nil;
}

static void updates(NSString *dir) {
    uint64_t len, t = branchline_update_self(&len);
    NSMutableData *d = [NSMutableData dataWithLength:len];
    branchline_result_copy(t, d.mutableBytes, len);
    NSDictionary *me = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    check([me[@"path"] isEqual:@""] && [me[@"team"] isEqual:@""], @"a loose program is no bundle and has no team");

    // Any app from an identified developer will do; it is only read.
    NSString *app = nil, *ident = nil, *team = nil, *version = nil;
    for (NSString *n in [NSFileManager.defaultManager contentsOfDirectoryAtPath:@"/Applications" error:nil]) {
        NSString *p = [@"/Applications" stringByAppendingPathComponent:n];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[p stringByAppendingPathComponent:@"Contents/Info.plist"]];
        NSURL *u = [NSURL fileURLWithPath:p];
        SecStaticCodeRef code = NULL;
        CFDictionaryRef got = NULL;
        if (!info || SecStaticCodeCreateWithPath((__bridge CFURLRef)u, 0, &code)) continue;
        SecCodeCopySigningInformation(code, kSecCSSigningInformation, &got);
        CFRelease(code);
        NSDictionary *g = CFBridgingRelease(got);
        NSString *mine = g[(__bridge NSString *)kSecCodeInfoTeamIdentifier], *v = info[@"CFBundleShortVersionString"];
        if (!mine.length || !v.length || !info[@"CFBundleIdentifier"] || verify(p, info[@"CFBundleIdentifier"], mine, v)) continue;
        app = p; ident = info[@"CFBundleIdentifier"]; team = mine; version = v;
        break;
    }
    if (!app) printf("note: no signed app here to check the accepting case with\n");
    else {
        check(!verify(app, ident, team, version), @"the same app, team and version is accepted");
        check([verify(app, ident, @"ABCDE12345", version) hasPrefix:@"signature"], @"another team is refused");
        check([verify(app, @"dev.branchline.native", team, version) hasPrefix:@"signature"], @"another app is refused");
        check([verify(app, ident, team, @"0.0.0") hasPrefix:@"signature"], @"another version is refused");
        check([verify(app, ident, @"\" or anchor apple", version) hasPrefix:@"signature"], @"a rule can't be smuggled in");
    }

    // Swap and hand over, with a fake opener that runs the fake app.
    NSString *home = [dir stringByAppendingPathComponent:@"with space"], *mark = [home stringByAppendingPathComponent:@"update.json"], *opener = [home stringByAppendingPathComponent:@"open"];
    [NSFileManager.defaultManager removeItemAtPath:home error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:home withIntermediateDirectories:YES attributes:nil error:nil];
    [@"#!/bin/sh\necho x >> \"$(dirname \"$0\")/opens\"\nsh \"$2/Contents/MacOS/run\"\n" writeToFile:opener atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:opener error:nil];
    setenv("BRANCHLINE_TEST_RELAUNCH_WAIT", "2", 1);
    for (int works = 1; works >= 0; works--) {
        NSString *here = [home stringByAppendingFormat:@"/%d.app", works], *spare = [home stringByAppendingFormat:@"/%d.new", works];
        fake_app(here, @"old", YES, mark);
        fake_app(spare, @"new", works, mark);
        check(branchline_update_swap(S(spare), S(here)) == 0 && [word(here) isEqual:@"new"] && [word(spare) isEqual:@"old"], @"swapped whole");
        [@"{}" writeToFile:mark atomically:YES encoding:NSUTF8StringEncoding error:nil];
        // The helper waits for its parent, so give it one that ends at once.
        pid_t child = fork();
        if (!child) _exit(branchline_update_relaunch(S(here), S(spare), S(mark), S(opener)));
        int st;
        waitpid(child, &st, 0);
        check(st == 0, @"the helper starts");
        if (works) {
            check(until(^{ return (BOOL)![NSFileManager.defaultManager fileExistsAtPath:mark]; }) && [word(here) isEqual:@"new"], @"a copy that starts stays");
        } else {
            check(until(^{ return [word(here) isEqual:@"old"]; }), @"a copy that doesn't start is replaced by the old one");
            check(until(^{ return [NSFileManager.defaultManager fileExistsAtPath:[mark stringByAppendingString:@".failed"]]; }), @"and that is written down");
        }
    }
    check(branchline_update_swap(S(@"/tmp/bl/none"), S(home)) != 0, @"a failed swap says so");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        NSString *dir = @(argv[1]);
        if (argc == 5) { // the second copy
            printf("%d", branchline_shell_claim(S(@(argv[3])), S(@(argv[4]))));
            return 0;
        }
        one_copy(dir, argv[0]);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        g_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(20, 60, 700, 500) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:YES];
        g_window.releasedWhenClosed = NO;
        menus();
        window();
        updates(dir);
        printf("shell: %d passed, %d failed\n", g_passed, g_failed);
        return g_failed ? 1 : 0;
    }
}
