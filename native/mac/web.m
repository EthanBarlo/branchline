#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include "bridge.h"

void *blood_mac_nswindow(uint64_t host);

/* mac/web_check.m builds this file with BRANCHLINE_WEB_TEST to serve pages from 127.0.0.1 and to
 * answer questions without showing them. The app is never built that way. */
#ifdef BRANCHLINE_WEB_TEST
extern int branchline_web_test_answer, branchline_web_test_asked;
#endif

static NSString *text(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p ?: (const uint8_t *)"" length:p ? n : 0 encoding:NSUTF8StringEncoding];
}

static bool allowed(NSURL *u) {
#ifdef BRANCHLINE_WEB_TEST
    if ([u.scheme isEqualToString:@"http"] && [u.host isEqualToString:@"127.0.0.1"]) return true;
#endif
    return [u.scheme.lowercaseString isEqualToString:@"https"] && u.host.length && !u.user && !u.password;
}

uint32_t branchline_web_allowed(const uint8_t *url, size_t len) {
    @autoreleasepool {
        NSString *s = text(url, len);
        NSURL *u = s.length ? [NSURL URLWithString:s encodingInvalidCharacters:NO] : nil;
        return u && allowed(u) ? 1 : 0;
    }
}

/* Asks over the window without stopping it; without `yes` it only tells. The first button is the safe one, and Return presses it. */
static void ask(NSWindow *w, NSString *title, NSString *detail, NSString *no, NSString *yes, void (^done)(BOOL)) {
#ifdef BRANCHLINE_WEB_TEST
    (void)w; (void)title; (void)detail; (void)no; (void)yes;
    branchline_web_test_asked++;
    BOOL go = branchline_web_test_answer != 0;
    dispatch_async(dispatch_get_main_queue(), ^{ done(go); });
#else
    NSAlert *a = [NSAlert new];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = title;
    a.informativeText = detail;
    [a addButtonWithTitle:no];
    if (yes) [a addButtonWithTitle:yes].keyEquivalent = @"";
    [a beginSheetModalForWindow:w completionHandler:^(NSModalResponse r) { done(r == NSAlertSecondButtonReturn); }];
#endif
}

@interface BLWebView : WKWebView
@end

@implementation BLWebView
/* The app's own shortcuts come before the page's, all but the Edit menu's, which the page needs. */
- (BOOL)performKeyEquivalent:(NSEvent *)e {
    if (e.modifierFlags & NSEventModifierFlagCommand)
        for (NSMenuItem *top in NSApp.mainMenu.itemArray)
            if (top.submenu && [top.submenu indexOfItemWithTarget:nil andAction:@selector(paste:)] < 0 && [top.submenu performKeyEquivalent:e]) return YES;
    return [super performKeyEquivalent:e];
}
@end

typedef enum { OPEN, CLOSING, CLOSED } Phase;

@interface BLPage : NSObject <WKNavigationDelegate, WKUIDelegate>
@property uint64_t ident;
@property NSString *store;
@property NSURL *home;
@property BLWebView *view;
@property (weak) NSWindow *window;
@property NSString *error, *message;
@property Phase phase;
@property BOOL asking;
@end

static BLPage *g_page;

static void changed(void) { branchline_shell_post(BL_PAGE, NULL); }

static WKWebsiteDataStore *data_store(NSString *ident) {
    NSUUID *u = [[NSUUID alloc] initWithUUIDString:ident];
    return u ? [WKWebsiteDataStore dataStoreForIdentifier:u] : nil;
}

static void forget(NSString *ident, void (^done)(void)) {
    [data_store(ident) removeDataOfTypes:WKWebsiteDataStore.allWebsiteDataTypes modifiedSince:NSDate.distantPast completionHandler:done];
}

@implementation BLPage

- (WKWebView *)makeView {
    WKWebViewConfiguration *c = [WKWebViewConfiguration new];
    c.websiteDataStore = data_store(self.store);
    c.preferences.javaScriptCanOpenWindowsAutomatically = NO;
    // Without a browser's name Atlassian shows its "unsupported browser" page.
    NSInteger os = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    c.applicationNameForUserAgent = [NSString stringWithFormat:@"Version/%ld.0 Safari/605.1.15", (long)(os >= 26 ? os : 18)];
    BLWebView *v = [[BLWebView alloc] initWithFrame:NSZeroRect configuration:c];
    v.navigationDelegate = self;
    v.UIDelegate = self;
    v.allowsBackForwardNavigationGestures = YES;
    v.allowsLinkPreview = NO;
    v.hidden = YES;
    return v;
}

- (void)start {
    self.view = (BLWebView *)[self makeView];
    for (NSString *k in @[@"loading", @"title", @"URL", @"canGoBack", @"canGoForward", @"estimatedProgress"])
        [self.view addObserver:self forKeyPath:k options:0 context:NULL];
    [self.window.contentView addSubview:self.view];
    [self.view loadRequest:[NSURLRequest requestWithURL:self.home]];
}

- (void)stop {
    if (!self.view) return;
    for (NSString *k in @[@"loading", @"title", @"URL", @"canGoBack", @"canGoForward", @"estimatedProgress"])
        [self.view removeObserver:self forKeyPath:k];
    self.view.navigationDelegate = nil;
    self.view.UIDelegate = nil;
    [self.view stopLoading];
    if ([self hasFocus]) [self focusApp];
    [self.view removeFromSuperview];
    self.view = nil;
}

- (BOOL)hasFocus {
    NSResponder *r = self.window.firstResponder;
    return self.view && [r isKindOfClass:NSView.class] && [(NSView *)r isDescendantOf:self.view];
}

/* Blood draws in one view and takes typing there. */
- (void)focusApp {
    for (NSView *v in self.window.contentView.subviews)
        if ([v isKindOfClass:NSClassFromString(@"UiMetalView")] && [self.window makeFirstResponder:v]) return;
    [self.window makeFirstResponder:nil];
}

- (void)observeValueForKeyPath:(NSString *)k ofObject:(id)o change:(NSDictionary *)c context:(void *)x {
    (void)k; (void)o; (void)c; (void)x;
    changed();
}

- (void)refuse:(NSString *)why {
    self.error = why;
    changed();
}

// ---- What may load ----

- (void)webView:(WKWebView *)v decidePolicyForNavigationAction:(WKNavigationAction *)a decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    (void)v;
    if (a.shouldPerformDownload) { [self noDownloads]; decide(WKNavigationActionPolicyCancel); return; }
    // No target frame means a new window, which createWebView below turns down with a reason.
    if (a.targetFrame && a.targetFrame.isMainFrame && !allowed(a.request.URL)) {
        [self refuse:@"That link cannot open here. This preview only supports HTTPS websites. Use Open in browser if sign-in requires another app."];
        decide(WKNavigationActionPolicyCancel);
        return;
    }
    decide(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)v decidePolicyForNavigationResponse:(WKNavigationResponse *)r decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    (void)v;
    NSString *how = [r.response isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)r.response valueForHTTPHeaderField:@"Content-Disposition"] : nil;
    if (!r.canShowMIMEType || [how.lowercaseString hasPrefix:@"attachment"]) { [self noDownloads]; decide(WKNavigationResponsePolicyCancel); return; }
    decide(WKNavigationResponsePolicyAllow);
}

- (void)noDownloads {
    self.message = @"To download attachments, choose Open in browser. Downloads are disabled in this preview.";
    changed();
}

- (WKWebView *)webView:(WKWebView *)v createWebViewWithConfiguration:(WKWebViewConfiguration *)c forNavigationAction:(WKNavigationAction *)a windowFeatures:(WKWindowFeatures *)f {
    (void)v; (void)c; (void)f;
    // A link the user clicked goes to their browser; a window the page opens by itself goes nowhere.
    if (a.navigationType == WKNavigationTypeLinkActivated && allowed(a.request.URL))
        branchline_shell_post(BL_LINK, a.request.URL.absoluteString.UTF8String);
    else
        [self refuse:@"This sign-in popup cannot open here. Choose Open in browser to continue in your normal browser."];
    return nil;
}

- (void)webView:(WKWebView *)v requestMediaCapturePermissionForOrigin:(WKSecurityOrigin *)o initiatedByFrame:(WKFrameInfo *)f type:(WKMediaCaptureType)t decisionHandler:(void (^)(WKPermissionDecision))decide {
    (void)v; (void)o; (void)f; (void)t;
    decide(WKPermissionDecisionDeny);
}

// ---- Loading ----

- (void)webView:(WKWebView *)v didStartProvisionalNavigation:(WKNavigation *)n { (void)v; (void)n; self.error = @""; self.message = @""; changed(); }
- (void)webView:(WKWebView *)v didFinishNavigation:(WKNavigation *)n { (void)v; (void)n; changed(); }
- (void)webView:(WKWebView *)v didFailNavigation:(WKNavigation *)n withError:(NSError *)e { (void)v; (void)n; [self failed:e]; }
- (void)webView:(WKWebView *)v didFailProvisionalNavigation:(WKNavigation *)n withError:(NSError *)e { (void)v; (void)n; [self failed:e]; }
- (void)failed:(NSError *)e {
    // Cancelled by another navigation, or refused above with a better reason.
    if (([e.domain isEqualToString:NSURLErrorDomain] && e.code == NSURLErrorCancelled) || ([e.domain isEqualToString:@"WebKitErrorDomain"] && e.code == 102)) return;
    NSString *why = [e.localizedDescription stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@". "]];
    [self refuse:[NSString stringWithFormat:@"Jira could not load (%@). Reload, or choose Open in browser.", why]];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)v {
    (void)v;
    [self refuse:@"The Jira page stopped responding. Reload, or choose Open in browser."];
}

// ---- What the page may ask ----

- (void)webView:(WKWebView *)v runJavaScriptAlertPanelWithMessage:(NSString *)m initiatedByFrame:(WKFrameInfo *)f completionHandler:(void (^)(void))done {
    (void)v;
    ask(self.window, f.securityOrigin.host, m, @"OK", nil, ^(BOOL y) { (void)y; done(); });
}
- (void)webView:(WKWebView *)v runJavaScriptConfirmPanelWithMessage:(NSString *)m initiatedByFrame:(WKFrameInfo *)f completionHandler:(void (^)(BOOL))done {
    (void)v;
    ask(self.window, f.securityOrigin.host, m, @"Cancel", @"OK", done);
}
#ifndef BRANCHLINE_WEB_TEST
- (void)webView:(WKWebView *)v runOpenPanelWithParameters:(WKOpenPanelParameters *)p initiatedByFrame:(WKFrameInfo *)f completionHandler:(void (^)(NSArray<NSURL *> *))done {
    (void)v; (void)f;
    NSOpenPanel *o = [NSOpenPanel openPanel];
    o.allowsMultipleSelection = p.allowsMultipleSelection;
    o.canChooseDirectories = p.allowsDirectories;
    [o beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) { done(r == NSModalResponseOK ? o.URLs : nil); }];
}
#endif
/* WebKit calls this before leaving a page with unsaved edits. It isn't in the public headers; if a
 * later macOS stops calling it, only links inside the page stop asking. */
- (void)_webView:(WKWebView *)v runBeforeUnloadConfirmPanelWithMessage:(NSString *)m initiatedByFrame:(WKFrameInfo *)f completionHandler:(void (^)(BOOL))done {
    (void)v; (void)m; (void)f;
    [self askToLeave:done];
}

- (void)askToLeave:(void (^)(BOOL))done {
    ask(self.window, @"Leave Jira?", @"Jira may have unsaved changes. Stay to finish editing, or leave and discard any unsaved changes.", @"Stay", @"Leave", done);
}

/* Runs `then(YES)` once nothing would be lost, asking first when the page has unsaved edits. */
- (void)whenSafe:(void (^)(BOOL))then {
    if (!self.view || !self.view.URL) { then(YES); return; }
    __block BOOL answered = NO;
    void (^settle)(BOOL) = ^(BOOL unsaved) {
        if (answered) return;
        answered = YES;
        if (unsaved) [self askToLeave:then]; else then(YES);
    };
    // The page's own handlers say whether they would stop it, as they do when a tab is closed.
    NSString *probe = @"(() => { const e = document.createEvent('BeforeUnloadEvent'); e.initEvent('beforeunload', false, true);"
                       "window.dispatchEvent(e); return e.defaultPrevented || (typeof e.returnValue === 'string' && e.returnValue !== ''); })()";
    [self.view evaluateJavaScript:probe inFrame:nil inContentWorld:WKContentWorld.defaultClientWorld completionHandler:^(id value, NSError *e) {
        settle(!e && [value isKindOfClass:NSNumber.class] && [value boolValue]);
    }];
    // A page too busy to answer may be holding edits too.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ settle(YES); });
}

/* One question at a time: a second Close while the first is being asked is ignored. */
- (void)leave:(void (^)(void))then otherwise:(void (^)(void))stay {
    if (self.asking) { if (stay) stay(); return; }
    self.asking = YES;
    self.phase = CLOSING;
    changed();
    [self whenSafe:^(BOOL go) {
        self.asking = NO;
        if (self.phase != CLOSING) return;
        if (go) { then(); return; }
        self.phase = OPEN;
        changed();
        if (stay) stay();
    }];
}

- (void)close {
    self.phase = CLOSED;
    [self stop];
    changed();
}

- (void)reload {
    self.error = @"";
    if (self.view.URL) [self.view reload]; else [self.view loadRequest:[NSURLRequest requestWithURL:self.home]];
    changed();
}

- (void)reset {
    ask(self.window, @"Close this Jira page and clear this connection’s website sign-in?",
        @"Your API token and saved reviews stay unchanged. You will need to sign in to Jira again.", @"Cancel", @"Reset sign-in", ^(BOOL yes) {
        if (!yes || self.phase != OPEN) return;
        [self leave:^{
            NSRect place = self.view.frame;
            BOOL hidden = self.view.hidden;
            [self stop];
            forget(self.store, ^{
                if (self.phase != CLOSING) return;
                self.phase = OPEN;
                [self start];
                self.view.frame = place;
                self.view.hidden = hidden;
                changed();
            });
        } otherwise:nil];
    });
}
@end

// ---- The bridge ----

static BLPage *page(uint64_t ident) { return g_page && g_page.ident == ident ? g_page : nil; }

uint64_t branchline_web_open(uint64_t host, const uint8_t *store, size_t store_len, const uint8_t *url, size_t url_len) {
    static uint64_t next = 1;
    @autoreleasepool {
        NSWindow *w = (__bridge NSWindow *)blood_mac_nswindow(host);
        NSString *ident = text(store, store_len), *address = text(url, url_len);
        NSURL *u = address.length ? [NSURL URLWithString:address encodingInvalidCharacters:NO] : nil;
        if (!w || !u || !allowed(u) || !data_store(ident) || (g_page && g_page.phase != CLOSED)) return 0;
        BLPage *p = [BLPage new];
        p.ident = next++;
        p.store = ident;
        p.home = u;
        p.window = w;
        p.error = p.message = @"";
        g_page = p;
        [p start];
        return p.ident;
    }
}

void branchline_web_place(uint64_t ident, double x, double y, double w, double h, uint32_t shown) {
    BLPage *p = page(ident);
    NSView *v = p.view, *in = v.superview;
    if (!in || !isfinite(x) || !isfinite(y) || !isfinite(w) || !isfinite(h) || w < 1 || h < 1) return;
    NSSize room = in.bounds.size;
    x = MIN(MAX(x, 0), room.width);
    y = MIN(MAX(y, 0), room.height);
    w = MIN(w, room.width - x);
    h = MIN(h, room.height - y);
    NSRect r = NSMakeRect(x, in.isFlipped ? y : room.height - y - h, w, h);
    if (!NSEqualRects(r, v.frame)) v.frame = r;
    if (v.hidden != !shown) {
        if (!shown && [p hasFocus]) [p focusApp];
        v.hidden = !shown;
    }
}

void branchline_web_act(uint64_t ident, uint32_t what) {
    BLPage *p = page(ident);
    if (!p || p.phase == CLOSED) return;
    if (what == 7) { [p close]; return; }
    if (p.phase != OPEN) return;
    if (what == 1) [p.view goBack];
    if (what == 2) [p.view goForward];
    if (what == 3) [p reload];
    if (what == 4 && !p.view.hidden) [p.window makeFirstResponder:p.view];
    if (what == 5) [p focusApp];
    if (what == 6) [p leave:^{ [p close]; } otherwise:nil];
    if (what == 8) [p reset];
}

uint64_t branchline_web_state(uint64_t ident, uint64_t *len) {
    @autoreleasepool {
        *len = 0;
        BLPage *p = page(ident);
        if (!p) return 0;
        NSURL *u = p.view.URL;
        NSString *origin = u.host.length ? [NSString stringWithFormat:@"%@://%@%@", u.scheme, u.host, u.port ? [NSString stringWithFormat:@":%@", u.port] : @""] : @"";
        NSDictionary *d = @{
            @"phase": p.phase == OPEN ? @"open" : p.phase == CLOSING ? @"closing" : @"closed",
            @"url": u.absoluteString ?: @"", @"origin": origin, @"title": p.view.title ?: @"",
            @"loading": @(p.view.isLoading), @"progress": @((int)(p.view.estimatedProgress * 100)),
            @"back": @(p.view.canGoBack), @"forward": @(p.view.canGoForward), @"focused": @([p hasFocus]),
            @"error": p.error, @"message": p.message,
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
        *len = json.length;
        return branchline_result_keep(json.bytes, json.length);
    }
}

void branchline_web_clear(const uint8_t *store, size_t store_len) {
    @autoreleasepool {
        NSString *ident = text(store, store_len);
        if (!data_store(ident)) { branchline_shell_post(BL_KEPT, ident.UTF8String); return; }
        void (^clear)(void) = ^{ forget(ident, ^{ branchline_shell_post(BL_CLEARED, ident.UTF8String); }); };
        BLPage *p = g_page;
        if (p && p.phase != CLOSED && [p.store isEqualToString:ident])
            [p leave:^{ [p close]; clear(); } otherwise:^{ branchline_shell_post(BL_KEPT, ident.UTF8String); }];
        else
            clear();
    }
}
