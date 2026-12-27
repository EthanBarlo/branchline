/* Drives mac/web.m against local pages in a window that is never shown. Run by mac/check.sh. */
#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include "bridge.h"

int branchline_web_test_answer, branchline_web_test_asked;
static NSWindow *g_window;
static NSString *g_base;
static int g_failed, g_passed;
static uint64_t g_ident;

void *blood_mac_nswindow(uint64_t host) { return host == 1 ? (__bridge void *)g_window : NULL; }
uint64_t blood_ui_post_event(uint64_t h, uint64_t k, uint64_t m, int64_t a, int64_t b) { (void)h; (void)k; (void)m; (void)a; (void)b; return 1; }

static void check(BOOL ok, NSString *what) {
    if (ok) { g_passed++; return; }
    g_failed++;
    printf("FAIL %s\n", what.UTF8String);
}
static BOOL until(BOOL (^done)(void)) {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:6];
    while (!done() && end.timeIntervalSinceNow > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    return done();
}
static NSDictionary *state(void) {
    uint64_t len, t = branchline_web_state(g_ident, &len);
    if (!t) return @{};
    NSMutableData *d = [NSMutableData dataWithLength:len];
    branchline_result_copy(t, d.mutableBytes, len);
    branchline_result_free(t);
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
}
static WKWebView *view(void) {
    for (NSView *v in g_window.contentView.subviews) if ([v isKindOfClass:WKWebView.class]) return (WKWebView *)v;
    return nil;
}
static BOOL is(NSString *key, id want) { return until(^{ return [state()[key] isEqual:want]; }); }
static id js(NSString *code) {
    __block id out = nil;
    __block BOOL done = NO;
    [view() evaluateJavaScript:code completionHandler:^(id v, NSError *e) { out = e ? e : v; done = YES; }];
    until(^{ return done; });
    return out;
}
static void go(NSString *path) { [view() loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:[g_base stringByAppendingString:path]]]]; }
static uint64_t open_page(NSString *store, NSString *path) {
    NSString *url = [path hasPrefix:@"http"] ? path : [g_base stringByAppendingString:path];
    return g_ident = branchline_web_open(1, (const uint8_t *)store.UTF8String, store.length, (const uint8_t *)url.UTF8String, url.length);
}
static NSString *next_event(uint32_t kind) {
    __block NSString *found = nil;
    until(^{
        uint64_t t, len;
        uint32_t k;
        while (!found && (k = branchline_shell_next(&t, &len))) {
            NSMutableData *d = [NSMutableData dataWithLength:len];
            if (t) { branchline_result_copy(t, d.mutableBytes, len); branchline_result_free(t); }
            if (k == kind) found = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        }
        return (BOOL)(found != nil);
    });
    return found;
}
static void close_now(void) { branchline_web_act(g_ident, 7); }

@interface Pressed : NSObject
@property BOOL yes;
@end
@implementation Pressed
- (void)press:(id)sender { (void)sender; self.yes = YES; }
@end

static void browsing(NSString *a);
static void closing(NSString *a);
static void signing_in(NSString *a, NSString *b);

/* web_check PORT browse|close|sign-in */
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) return 2;
        g_base = [@"http://127.0.0.1:" stringByAppendingFormat:@"%s", argv[1]];
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        g_window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 800, 600) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:YES];
        g_window.releasedWhenClosed = NO;
        NSString *a = NSUUID.UUID.UUIDString, *b = NSUUID.UUID.UUIDString;

        NSString *part = @(argv[2]);
        if ([part isEqual:@"browse"]) browsing(a);
        if ([part isEqual:@"close"]) closing(a);
        if ([part isEqual:@"sign-in"]) signing_in(a, b);
        close_now();

        // Leave nothing behind.
        __block int left = 2;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        for (NSString *s in @[a, b]) [WKWebsiteDataStore removeDataStoreForIdentifier:[[NSUUID alloc] initWithUUIDString:s] completionHandler:^(NSError *e) { (void)e; left--; }];
        until(^{ return (BOOL)(left == 0); });
        printf("web %s: %d passed, %d failed\n", argv[2], g_passed, g_failed);
        if (!g_passed) return 1;
        return g_failed ? 1 : 0;
    }
}

static void browsing(NSString *a) {
    check(open_page(a, @"http://localhost:1/x") == 0, @"a page outside the policy never opens");
    check(open_page(@"not-a-store", @"/plain") == 0, @"a page needs a store of its own");
    check(open_page(a, @"/plain") != 0 && is(@"title", @"Plain") && is(@"loading", @NO), @"a page loads and says its title");
    uint64_t first = g_ident;
    check(open_page(a, @"/two") == 0, @"only one page at a time");
    g_ident = first;
    check([state()[@"origin"] isEqual:g_base] && [state()[@"error"] isEqual:@""], @"origin, no error");
    check([js(@"navigator.userAgent") containsString:@"Safari/"], @"browser name");
    check([js(@"typeof window.webkit") isEqual:@"undefined"], @"the page gets no way to call the app");

    branchline_web_place(g_ident, 100, 50, 400, 300, 1);
    check(NSEqualRects(view().frame, NSMakeRect(100, 250, 400, 300)) && !view().hidden, @"placed from the top left");
    branchline_web_place(g_ident, 700, 50, 400, 900, 1);
    check(NSEqualRects(view().frame, NSMakeRect(700, 0, 100, 550)), @"kept inside the window");
    branchline_web_act(g_ident, 4);
    check([state()[@"focused"] isEqual:@YES], @"takes focus");
    branchline_web_place(g_ident, 0, 0, 400, 300, 0);
    check(view().hidden && [state()[@"focused"] isEqual:@NO], @"hiding gives focus back");
    branchline_web_place(g_ident, 0, 0, 400, 300, 1);

    go(@"/two");
    check(is(@"title", @"Two") && is(@"back", @YES), @"can go back");
    branchline_web_act(g_ident, 1);
    check(is(@"title", @"Plain") && is(@"forward", @YES), @"went back");
    branchline_web_act(g_ident, 2);
    check(is(@"title", @"Two"), @"went forward");

    go(@"/away");
    check(until(^{ return [state()[@"error"] hasPrefix:@"That link cannot open here"]; }), @"a redirect outside the policy is refused");
    go(@"/file");
    check(until(^{ return [state()[@"message"] hasPrefix:@"To download"]; }), @"files aren't downloaded");
    go(@"/attached");
    check(until(^{ return [state()[@"message"] hasPrefix:@"To download"]; }), @"attachments aren't downloaded");
    go(@"/links");
    check(is(@"title", @"Links"), @"links page");
    js(@"document.getElementById('away').click()");
    check(until(^{ return [state()[@"error"] hasPrefix:@"That link"]; }), @"a link outside the policy is refused");
    js(@"document.getElementById('blank').click()");
    check([next_event(BL_LINK) isEqual:[g_base stringByAppendingString:@"/two"]], @"a new-window link goes to the browser");
    go(@"/links");
    is(@"title", @"Links");
    check([js(@"String(window.open('/two'))") isEqual:@"null"] , @"no pop-ups");
    check([js(@"(async () => 0)() && String(!!(navigator.mediaDevices))") isKindOfClass:NSString.class], @"script still answers");
    __block NSString *media = nil;
    [view() callAsyncJavaScript:@"try { await navigator.mediaDevices.getUserMedia({audio: true}); return 'granted' } catch (e) { return e.name }" arguments:nil
                        inFrame:nil inContentWorld:WKContentWorld.pageWorld completionHandler:^(id v, NSError *e) { media = e ? @"error" : v; }];
    until(^{ return (BOOL)(media != nil); });
    check(media && ![media isEqual:@"granted"], @"the microphone is refused");

    // Shortcuts.
    NSMenu *bar = [NSMenu new];
    NSMenuItem *top = [bar addItemWithTitle:@"View" action:nil keyEquivalent:@""];
    top.submenu = [[NSMenu alloc] initWithTitle:@"View"];
    [NSApp setMainMenu:bar];
    Pressed *pressed = [Pressed new];
    [top.submenu addItemWithTitle:@"Reload" action:@selector(press:) keyEquivalent:@"r"].target = pressed;
    NSEvent *key = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:g_window.windowNumber
                                     context:nil characters:@"r" charactersIgnoringModifiers:@"r" isARepeat:NO keyCode:15];
    branchline_web_act(g_ident, 4);
    check([view() performKeyEquivalent:key] && pressed.yes, @"the app's shortcuts work inside the page");
}

static void closing(NSString *a) {
    open_page(a, @"/plain");
    is(@"title", @"Plain");
    branchline_web_test_asked = 0;
    branchline_web_act(g_ident, 6);
    check(is(@"phase", @"closed") && branchline_web_test_asked == 0 && !view(), @"closes without asking when nothing is unsaved");
    for (NSString *path in @[@"/edit", @"/edit-old"]) {
        open_page(a, path);
        is(@"loading", @NO);
        js(@"1");
        branchline_web_test_asked = 0;
        branchline_web_test_answer = 0;
        branchline_web_act(g_ident, 6);
        check(until(^{ return (BOOL)(branchline_web_test_asked == 1); }) && is(@"phase", @"open") && view(), [@"stays when told to: " stringByAppendingString:path]);
        branchline_web_test_answer = 1;
        branchline_web_act(g_ident, 6);
        check(is(@"phase", @"closed") && branchline_web_test_asked == 2 && !view(), [@"leaves when told to: " stringByAppendingString:path]);
    }
    open_page(a, @"/busy");
    is(@"title", @"Busy");
    branchline_web_test_asked = 0;
    branchline_web_act(g_ident, 6);
    check(is(@"phase", @"closed") && branchline_web_test_asked == 1, @"asks when the page doesn't answer");
}

static void signing_in(NSString *a, NSString *b) {
    open_page(a, @"/sign-in");
    is(@"title", @"Cookies");
    go(@"/who");
    until(^{ return [js(@"document.body.innerText") isEqual:@"who=me"]; });
    check([js(@"document.body.innerText") isEqual:@"who=me"], @"a sign-in is kept");
    close_now();
    open_page(b, @"/who");
    is(@"loading", @NO);
    check(until(^{ return [js(@"document.body.innerText") isEqual:@"none"]; }), @"another connection doesn't see it");
    close_now();
    open_page(a, @"/who");
    check(until(^{ return [js(@"document.body.innerText") isEqual:@"who=me"]; }), @"it is still there on return");
    branchline_web_test_answer = 1;
    branchline_web_place(g_ident, 10, 10, 200, 100, 1);
    branchline_web_act(g_ident, 8);
    check(until(^{ return [js(@"document.body.innerText") isEqual:@"none"]; }), @"reset forgets it and opens the ticket again");
    check(NSEqualRects(view().frame, NSMakeRect(10, 490, 200, 100)) && !view().hidden, @"in the same place");
    go(@"/sign-in");
    until(^{ return [state()[@"url"] hasSuffix:@"/sign-in"]; });
    is(@"loading", @NO);
    branchline_web_clear((const uint8_t *)a.UTF8String, a.length);
    check([next_event(BL_CLEARED) isEqual:a] && is(@"phase", @"closed"), @"clearing a connection closes its page");
    open_page(a, @"/who");
    check(until(^{ return [js(@"document.body.innerText") isEqual:@"none"]; }), @"and forgets it");
    go(@"/edit");
    is(@"title", @"Edit");
    branchline_web_test_answer = 0;
    branchline_web_clear((const uint8_t *)a.UTF8String, a.length);
    check([next_event(BL_KEPT) isEqual:a] && is(@"phase", @"open"), @"unsaved edits stop a clear");
    close_now();
    open_page(b, @"http://127.0.0.1:59999/x");
    check(until(^{ return [state()[@"error"] hasPrefix:@"Jira could not load"]; }), @"says when it can't load");
    close_now();
}
