#import <AppKit/AppKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <objc/runtime.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <sys/file.h>
#include <sys/stat.h>
#include "bridge.h"

/* Blood's own shell, linked into the same program. */
void *blood_mac_nswindow(uint64_t host);
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

extern char **environ;

static NSString *text(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p ?: (const uint8_t *)"" length:p ? n : 0 encoding:NSUTF8StringEncoding];
}

static uint64_t keep(NSString *s, uint64_t *len) {
    NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
    if (len) *len = d.length;
    return branchline_result_keep(d.bytes, d.length);
}

// ---- The queue ----

@interface BLEvent : NSObject
@property uint32_t kind;
@property NSString *text;
@end
@implementation BLEvent
@end

static NSMutableArray<BLEvent *> *g_events;
static _Atomic uint64_t g_host;

static NSMutableArray<BLEvent *> *events(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ g_events = [NSMutableArray new]; });
    return g_events;
}

void branchline_shell_post(uint32_t kind, const char *utf8) {
    BLEvent *e = [BLEvent new];
    e.kind = kind;
    e.text = utf8 ? @(utf8) ?: @"" : @"";
    NSMutableArray *q = events();
    @synchronized(q) {
        // These say "look again", so one waiting is enough.
        if (kind == BL_WINDOW || kind == BL_MOVED || kind == BL_APPEARANCE || kind == BL_PAGE)
            for (BLEvent *old in q) if (old.kind == kind) return;
        [q addObject:e];
    }
    uint64_t host = g_host;
    if (host) blood_ui_post_event(host, 0x4010, 0, 0, 0);
}

uint32_t branchline_shell_next(uint64_t *token, uint64_t *len) {
    *token = 0;
    *len = 0;
    BLEvent *e;
    NSMutableArray *q = events();
    @synchronized(q) {
        e = q.firstObject;
        if (!e) return 0;
        [q removeObjectAtIndex:0];
    }
    if (e.text.length) *token = keep(e.text, len);
    return e.kind;
}

// ---- One copy per data folder ----

static int g_lock = -1;
static CFMessagePortRef g_port;

static NSString *port_name(NSString *dir) {
    char real[PATH_MAX];
    const char *p = realpath(dir.fileSystemRepresentation, real) ? real : dir.fileSystemRepresentation;
    unsigned char h[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(p, (CC_LONG)strlen(p), h);
    NSMutableString *s = [@"dev.branchline.native." mutableCopy];
    for (int i = 0; i < 12; i++) [s appendFormat:@"%02x", h[i]];
    return s;
}

void branchline_shell_forward(uint64_t host) {
    NSWindow *w = host ? (__bridge NSWindow *)blood_mac_nswindow(host) : nil;
    if (!w) return;
    if (w.isMiniaturized) [w deminiaturize:nil];
    // A window the app closed comes back through BL_REOPEN, so Blood knows about it.
    if (!w.isVisible) return;
    [w makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

static CFDataRef hand_over(CFMessagePortRef port, SInt32 id, CFDataRef data, void *info) {
    (void)port; (void)id; (void)info;
    NSString *path = data ? [[NSString alloc] initWithData:(__bridge NSData *)data encoding:NSUTF8StringEncoding] : nil;
    branchline_shell_post(BL_REOPEN, NULL);
    if (path.length && path.isAbsolutePath) branchline_shell_post(BL_OPEN, path.UTF8String);
    dispatch_async(dispatch_get_main_queue(), ^{ branchline_shell_forward(g_host); });
    return CFBridgingRetain([NSData dataWithBytes:"ok" length:2]);
}

static bool deliver(NSString *name, NSString *path) {
    for (int i = 0; i < 20; i++) {
        CFMessagePortRef to = CFMessagePortCreateRemote(NULL, (__bridge CFStringRef)name);
        if (to) {
            CFDataRef reply = NULL;
            NSData *data = [path dataUsingEncoding:NSUTF8StringEncoding];
            SInt32 r = CFMessagePortSendRequest(to, 1, (__bridge CFDataRef)data, 3, 3, kCFRunLoopDefaultMode, &reply);
            if (reply) CFRelease(reply);
            CFRelease(to);
            return r == kCFMessagePortSuccess;
        }
        usleep(100000); // It has the folder but isn't listening yet.
    }
    return false;
}

int32_t branchline_shell_claim(const uint8_t *dir_, size_t dir_len, const uint8_t *path_, size_t path_len) {
    @autoreleasepool {
        NSString *dir = text(dir_, dir_len), *path = text(path_, path_len) ?: @"";
        if (!dir.length || g_lock >= 0) return -2;
        if (path.length && !path.isAbsolutePath)
            path = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:path].stringByStandardizingPath;
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                                 attributes:@{NSFilePosixPermissions: @0700} error:nil];
        int fd = open([dir stringByAppendingPathComponent:@"running.lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (fd < 0) return -2;
        NSString *name = port_name(dir);
        if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
            bool taken = errno == EWOULDBLOCK;
            close(fd);
            return !taken ? -2 : deliver(name, path) ? 0 : -1;
        }
        g_lock = fd;
        // The lock keeps the data safe; without the port a second launch only fails to come forward.
        g_port = CFMessagePortCreateLocal(NULL, (__bridge CFStringRef)name, hand_over, NULL, NULL);
        if (g_port) CFMessagePortSetDispatchQueue(g_port, dispatch_queue_create("branchline.handover", DISPATCH_QUEUE_SERIAL));
        return 1;
    }
}

void branchline_shell_release(void) {
    if (g_port) { CFMessagePortInvalidate(g_port); CFRelease(g_port); g_port = NULL; }
    if (g_lock >= 0) { close(g_lock); g_lock = -1; }
}

// ---- Menus and window ----

static uint32_t g_menu_bits = 4;

@interface BLShell : NSObject
@end

static BLShell *shell(void) {
    static BLShell *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [BLShell new]; });
    return s;
}

@implementation BLShell
- (void)pick:(NSMenuItem *)item { branchline_shell_post((uint32_t)item.tag, NULL); }
- (void)about:(id)sender {
    (void)sender;
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionApplicationName: @"Branchline"}];
    [NSApp activateIgnoringOtherApps:YES];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    uint32_t b = g_menu_bits;
    if (item.action != @selector(pick:)) return YES;
    if (item.tag == BL_REVIEW) item.state = b & 8 ? NSControlStateValueOff : NSControlStateValueOn;
    if (item.tag == BL_GIT) item.state = b & 8 ? NSControlStateValueOn : NSControlStateValueOff;
    // Nothing behind a question may change while it is being asked.
    NSWindow *w = g_host ? (__bridge NSWindow *)blood_mac_nswindow(g_host) : nil;
    if ((b & 16) || w.attachedSheet) return NO;
    if (item.tag == BL_BACK) return (b & 1) != 0;
    if (item.tag == BL_FORWARD) return (b & 2) != 0;
    if (item.tag == BL_RELOAD) return (b & 4) != 0;
    return YES;
}
- (void)windowChanged:(NSNotification *)n { (void)n; branchline_shell_post(BL_WINDOW, NULL); }
- (void)windowMoved:(NSNotification *)n { (void)n; branchline_shell_post(BL_MOVED, NULL); }
- (void)returned:(NSNotification *)n { (void)n; branchline_shell_post(BL_RETURNED, NULL); }
- (void)observeValueForKeyPath:(NSString *)key ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    (void)key; (void)object; (void)change; (void)context;
    branchline_shell_post(BL_APPEARANCE, NULL);
}
@end

static NSMenuItem *entry(NSString *title, uint32_t kind, NSString *key) {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:@selector(pick:) keyEquivalent:key];
    i.target = shell();
    i.tag = kind;
    return i;
}

static NSMenu *add_menu(NSMenu *bar, NSInteger at, NSString *title) {
    NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    top.submenu = [[NSMenu alloc] initWithTitle:title];
    [bar insertItem:top atIndex:MIN(at, bar.numberOfItems)];
    return top.submenu;
}

static void insert(NSMenu *menu, NSArray<NSMenuItem *> *items) {
    NSInteger at = 0;
    for (NSMenuItem *i in items) [menu insertItem:i atIndex:at++];
}

/* Adds to the App, Edit, View and Window menus Blood's shell makes. */
static void build_menus(void) {
    static NSMenu *done;
    NSMenu *bar = NSApp.mainMenu;
    if (!bar || bar == done || !bar.numberOfItems) return;
    done = bar;
    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"About Branchline" action:@selector(about:) keyEquivalent:@""];
    about.target = shell();
    insert(bar.itemArray[0].submenu, @[
        about, NSMenuItem.separatorItem, entry(@"Settings…", BL_SETTINGS, @","),
        entry(@"Check for Updates…", BL_UPDATES, @""), NSMenuItem.separatorItem,
    ]);
    insert(add_menu(bar, 1, @"File"), @[entry(@"New Review", BL_NEW_REVIEW, @"n"), entry(@"Add Project…", BL_ADD_PROJECT, @"o")]);
    NSMenuItem *view = [bar itemWithTitle:@""];
    for (NSMenuItem *top in bar.itemArray) if ([top.submenu.title isEqualToString:@"View"]) view = top;
    NSMenu *views = view.submenu ?: add_menu(bar, bar.numberOfItems, @"View");
    insert(views, @[
        entry(@"Review", BL_REVIEW, @""), entry(@"Git", BL_GIT, @""), NSMenuItem.separatorItem,
        entry(@"Reload", BL_RELOAD, @"r"), NSMenuItem.separatorItem,
    ]);
    NSInteger after = [bar indexOfItemWithSubmenu:views] + 1;
    insert(add_menu(bar, after, @"Go"), @[entry(@"Back", BL_BACK, @"["), entry(@"Forward", BL_FORWARD, @"]")]);
    NSMenu *help = add_menu(bar, bar.numberOfItems, @"Help");
    insert(help, @[entry(@"Branchline Help", BL_HELP, @"")]);
    NSApp.helpMenu = help;
}

/* Blood's app delegate has no word for opened folders, reopening or quitting apart from closing. */
static BOOL (*g_reopen)(id, SEL, NSApplication *, BOOL);
static NSApplicationTerminateReply (*g_terminate)(id, SEL, NSApplication *);
static void (*g_quit)(id, SEL, id);

static BOOL on_reopen(id self, SEL cmd, NSApplication *app, BOOL visible) {
    branchline_shell_post(BL_REOPEN, NULL);
    return g_reopen ? g_reopen(self, cmd, app, visible) : YES;
}
static NSApplicationTerminateReply on_terminate(id self, SEL cmd, NSApplication *app) {
    branchline_shell_post(BL_QUIT, NULL);
    return g_terminate ? g_terminate(self, cmd, app) : NSTerminateCancel;
}
static void on_quit(id self, SEL cmd, id sender) {
    branchline_shell_post(BL_QUIT, NULL);
    if (g_quit) g_quit(self, cmd, sender);
}
static void on_open(id self, SEL cmd, NSApplication *app, NSArray<NSURL *> *urls) {
    (void)self; (void)cmd; (void)app;
    for (NSURL *u in urls) if (u.isFileURL && u.path.length) branchline_shell_post(BL_OPEN, u.path.UTF8String);
}

void branchline_shell_prepare(void) {
    static bool done;
    Class c = objc_getClass("UiAppDelegate");
    if (done || !c) return;
    done = true;
    Method m = class_getInstanceMethod(c, @selector(applicationShouldHandleReopen:hasVisibleWindows:));
    if (m) g_reopen = (void *)method_setImplementation(m, (IMP)on_reopen);
    m = class_getInstanceMethod(c, @selector(applicationShouldTerminate:));
    if (m) g_terminate = (void *)method_setImplementation(m, (IMP)on_terminate);
    m = class_getInstanceMethod(c, sel_registerName("cmdQuit:"));
    if (m) g_quit = (void *)method_setImplementation(m, (IMP)on_quit);
    class_addMethod(c, @selector(application:openURLs:), (IMP)on_open, "v@:@@");
}

/* Blood's window host passes on left presses only. This hands it right presses on its own drawing;
 * those on Jira's page stay with the page. */
static void pass_right_clicks(void) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown | NSEventMaskRightMouseUp handler:^NSEvent *(NSEvent *e) {
        NSWindow *w = g_host ? (__bridge NSWindow *)blood_mac_nswindow(g_host) : nil;
        if (!w || e.window != w || w.attachedSheet) return e;
        NSView *root = w.contentView, *hit = [root hitTest:[root.superview convertPoint:e.locationInWindow fromView:nil]];
        if (![NSStringFromClass(hit.class) isEqualToString:@"UiMetalView"]) return e;
        NSPoint at = [root convertPoint:e.locationInWindow fromView:nil];
        double y = root.isFlipped ? at.y : root.bounds.size.height - at.y;
        NSEventModifierFlags f = e.modifierFlags;
        uint64_t mods = (f & NSEventModifierFlagCommand ? 1u : 0) | (f & NSEventModifierFlagShift ? 2u : 0) | (f & NSEventModifierFlagOption ? 4u : 0) | (f & NSEventModifierFlagControl ? 8u : 0) | (1u << 16);
        blood_ui_post_event(g_host, e.type == NSEventTypeRightMouseDown ? 4 : 5, mods, lround(at.x * 16), lround(y * 16));
        return nil;
    }];
}

uint32_t branchline_shell_attach(uint64_t host) {
    static uint64_t attached;
    if (!host) return 0;
    if (host == attached) return 1;
    NSWindow *w = (__bridge NSWindow *)blood_mac_nswindow(host);
    if (!w || !NSApp) return 0;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (!attached) {
        pass_right_clicks();
        [NSApp addObserver:shell() forKeyPath:@"effectiveAppearance" options:0 context:NULL];
        [nc addObserver:shell() selector:@selector(returned:) name:NSApplicationDidBecomeActiveNotification object:NSApp];
    }
    attached = host;
    g_host = host;
    build_menus();
    for (NSNotificationName n in @[NSWindowDidChangeOcclusionStateNotification, NSWindowDidBecomeKeyNotification,
                                   NSWindowDidResignKeyNotification, NSWindowDidEnterFullScreenNotification, NSWindowDidExitFullScreenNotification])
        [nc addObserver:shell() selector:@selector(windowChanged:) name:n object:w];
    [nc addObserver:shell() selector:@selector(windowMoved:) name:NSWindowDidMoveNotification object:w];
    [nc addObserver:shell() selector:@selector(windowMoved:) name:NSWindowDidEndLiveResizeNotification object:w];
    // A place saved on a display that has gone must still leave the title bar within reach.
    NSScreen *screen = w.screen ?: NSScreen.mainScreen;
    if (screen && !(w.styleMask & NSWindowStyleMaskFullScreen)) {
        NSRect room = screen.visibleFrame, f = w.frame;
        f.size.width = MIN(f.size.width, room.size.width);
        f.size.height = MIN(f.size.height, room.size.height);
        f.origin.x = MIN(MAX(f.origin.x, NSMinX(room) - f.size.width + 120), NSMaxX(room) - 120);
        f.origin.y = MIN(MAX(f.origin.y, NSMinY(room) - f.size.height + 60), NSMaxY(room) - f.size.height);
        if (!NSEqualRects(f, w.frame)) [w setFrame:f display:YES];
    }
    return 1;
}

void branchline_shell_menu(uint32_t bits) { g_menu_bits = bits; }

static bool is_dark(void) {
    // Before there is an app, ask the setting itself rather than create one for a command-line run.
    if (!NSApp) return [[NSUserDefaults.standardUserDefaults stringForKey:@"AppleInterfaceStyle"] isEqualToString:@"Dark"];
    NSAppearanceName best = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]];
    return [best isEqualToString:NSAppearanceNameDarkAqua];
}

uint32_t branchline_shell_look(uint64_t host) {
    uint32_t bits = is_dark() ? 4 : 0;
    NSWindow *w = host ? (__bridge NSWindow *)blood_mac_nswindow(host) : nil;
    if (!w) return bits;
    if (w.isVisible && !w.isMiniaturized && (w.occlusionState & NSWindowOcclusionStateVisible)) bits |= 1;
    if (w.isKeyWindow && NSApp.isActive) bits |= 2;
    if (w.styleMask & NSWindowStyleMaskFullScreen) bits |= 8;
    if (!w.isVisible && !w.isMiniaturized && !NSApp.isHidden) bits |= 16;
    return bits;
}

uint32_t branchline_shell_frame(uint64_t host, double *out, size_t n) {
    NSWindow *w = host ? (__bridge NSWindow *)blood_mac_nswindow(host) : nil;
    if (!w || n < 4 || w.isMiniaturized || (w.styleMask & NSWindowStyleMaskFullScreen)) return 0;
    NSSize inside = [w contentRectForFrameRect:w.frame].size;
    out[0] = w.frame.origin.x;
    out[1] = w.frame.origin.y;
    out[2] = inside.width;
    out[3] = inside.height;
    return 1;
}

// ---- Updates ----

static NSDictionary *signing(SecStaticCodeRef code) {
    CFDictionaryRef info = NULL;
    if (SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) != errSecSuccess) return nil;
    return CFBridgingRelease(info);
}

uint64_t branchline_update_self(uint64_t *len) {
    @autoreleasepool {
        NSBundle *b = NSBundle.mainBundle;
        bool bundled = [b.bundlePath.pathExtension isEqualToString:@"app"];
        NSString *team = @"";
        SecCodeRef me = NULL;
        SecStaticCodeRef code = NULL;
        if (SecCodeCopySelf(kSecCSDefaultFlags, &me) == errSecSuccess && SecCodeCopyStaticCode(me, kSecCSDefaultFlags, &code) == errSecSuccess)
            team = signing(code)[(__bridge NSString *)kSecCodeInfoTeamIdentifier] ?: @"";
        if (code) CFRelease(code);
        if (me) CFRelease(me);
        NSDictionary *d = @{
            @"path": bundled ? b.bundlePath : @"", @"id": bundled ? b.bundleIdentifier ?: @"" : @"",
            @"version": bundled ? [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"" : @"", @"team": team,
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
        *len = json.length;
        return branchline_result_keep(json.bytes, json.length);
    }
}

/* Only letters, digits, dots and dashes may go into a code requirement. */
static bool plain(NSString *s) {
    static NSCharacterSet *other;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        other = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-"].invertedSet;
    });
    return s.length && [s rangeOfCharacterFromSet:other].location == NSNotFound;
}

static NSString *verify(NSString *path, NSString *ident, NSString *team, NSString *version) {
    if (!plain(ident) || !plain(team) || !path.length) return @"signature: this copy isn't signed";
    SecStaticCodeRef code = NULL;
    SecRequirementRef need = NULL;
    NSString *rule = [NSString stringWithFormat:@"anchor apple generic and identifier \"%@\" and certificate leaf[subject.OU] = \"%@\"", ident, team];
    OSStatus s = SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code);
    if (s == errSecSuccess) s = SecRequirementCreateWithString((__bridge CFStringRef)rule, kSecCSDefaultFlags, &need);
    if (s == errSecSuccess)
        s = SecStaticCodeCheckValidity(code, kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode, need);
    if (need) CFRelease(need);
    if (code) CFRelease(code);
    if (s != errSecSuccess) return [NSString stringWithFormat:@"signature: check failed (%d)", (int)s];
    // Read from disk: NSBundle would answer from its cache.
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Contents/Info.plist"]];
    if (![info[@"CFBundleIdentifier"] isEqual:ident]) return @"signature: a different app";
    if (![info[@"CFBundleShortVersionString"] isEqual:version]) return @"signature: a different version";
    return nil;
}

uint64_t branchline_update_verify(const uint8_t *path, size_t path_len, const uint8_t *ident, size_t id_len,
                                  const uint8_t *team, size_t team_len, const uint8_t *version, size_t version_len, uint64_t *len) {
    @autoreleasepool {
        *len = 0;
        NSString *why = verify(text(path, path_len), text(ident, id_len), text(team, team_len), text(version, version_len));
        return why ? keep(why, len) : 0;
    }
}

uint64_t branchline_update_folder(const uint8_t *path, size_t path_len, uint64_t *len) {
    @autoreleasepool {
        *len = 0;
        NSURL *near = [NSURL fileURLWithPath:text(path, path_len) ?: @"/"];
        NSURL *dir = [NSFileManager.defaultManager URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                                                 appropriateForURL:near create:YES error:nil];
        return dir.path ? keep(dir.path, len) : 0;
    }
}

int32_t branchline_update_swap(const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len) {
    @autoreleasepool {
        const char *from = text(a, a_len).fileSystemRepresentation, *to = text(b, b_len).fileSystemRepresentation;
        if (!from || !to) return EINVAL;
        return renamex_np(from, to, RENAME_SWAP) == 0 ? 0 : errno;
    }
}

/* A copy that opens and stays open is left alone even if it is slow to clear the mark. */
static const char *const HELPER =
    "n=0; while kill -0 \"$1\" 2>/dev/null; do n=$((n+1)); [ $n -gt 3000 ] && exit 0; sleep 0.2; done\n"
    "\"$5\" -n \"$2\"\n"
    "n=0; while [ -e \"$4\" ] && [ $n -lt ${6:-120} ]; do n=$((n+1)); sleep 0.5; done\n"
    "[ -e \"$4\" ] || exit 0\n"
    "/bin/ps -axo comm= | /usr/bin/grep -qF \"$2/Contents/MacOS/\" && exit 0\n"
    "[ -d \"$3\" ] || exit 0\n"
    "mv \"$2\" \"$3.failed\" && mv \"$3\" \"$2\" && mv \"$4\" \"$4.failed\" && rm -rf \"$3.failed\"\n"
    "\"$5\" -n \"$2\"\n";

int32_t branchline_update_relaunch(const uint8_t *app, size_t app_len, const uint8_t *old, size_t old_len,
                                   const uint8_t *mark, size_t mark_len, const uint8_t *opener, size_t opener_len) {
    @autoreleasepool {
        NSString *pid = [NSString stringWithFormat:@"%d", getpid()];
        NSString *wait = NSProcessInfo.processInfo.environment[@"BRANCHLINE_TEST_RELAUNCH_WAIT"] ?: @"120";
        const char *argv[] = {"/bin/sh", "-c", HELPER, "branchline-update", pid.UTF8String, text(app, app_len).UTF8String,
                              text(old, old_len).UTF8String, text(mark, mark_len).UTF8String, text(opener, opener_len).UTF8String,
                              wait.UTF8String, NULL};
        for (int i = 0; i < 10; i++) if (!argv[i]) return EINVAL;
        posix_spawnattr_t attr;
        posix_spawn_file_actions_t files;
        posix_spawnattr_init(&attr);
        posix_spawn_file_actions_init(&files);
        // Its own session and no shared files, so it outlives this process and holds nothing of it.
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
        for (int fd = 0; fd < 3; fd++) posix_spawn_file_actions_addopen(&files, fd, "/dev/null", fd ? O_WRONLY : O_RDONLY, 0);
        pid_t child;
        int r = posix_spawn(&child, "/bin/sh", &files, &attr, (char *const *)argv, environ);
        posix_spawn_file_actions_destroy(&files);
        posix_spawnattr_destroy(&attr);
        return r;
    }
}
