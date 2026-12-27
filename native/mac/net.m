#import <Foundation/Foundation.h>
#include "bridge.h"
#include <fcntl.h>
#include <unistd.h>

enum { RUNNING, COMPLETE, TOO_LARGE, CUT_OFF, TIMED_OUT, CANCELLED, NO_ANSWER };

/* What an error answer may still send before its connection is dropped. Its body is never kept. */
static const uint64_t DRAIN = 65536;

/* One request. It is its own task delegate; the session's queue delivers one call at a time. */
@interface BranchlineCall : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) NSURLSessionDataTask *task;
@property(nonatomic) NSHTTPURLResponse *response;
@property(nonatomic) NSMutableData *body;
@property(nonatomic) uint64_t limit, received;
@property(nonatomic) NSTimeInterval deadline;
@property(nonatomic) int outcome;
@property(nonatomic) dispatch_group_t done;
/* A pipe. Closing the writing end is how a waiter hears that the request ended. */
@property(nonatomic) int reader, writer;
@end

@implementation BranchlineCall

/* The first ending wins; later ones are echoes of the cancel that followed it. */
- (void)end:(int)outcome {
    @synchronized(self) {
        if (self.outcome != RUNNING) return;
        self.outcome = outcome;
        if (self.writer >= 0) close(self.writer);
        self.writer = -1;
        dispatch_group_leave(self.done);
    }
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))reply {
    (void)session; (void)task;
    if (![response isKindOfClass:NSHTTPURLResponse.class]) {
        [self end:NO_ANSWER];
        reply(NSURLSessionResponseCancel);
        return;
    }
    self.response = (NSHTTPURLResponse *)response;
    // A refusal is known now. The rest is read only so the connection can be used again.
    if (self.response.statusCode >= 300) {
        [self end:COMPLETE];
    } else if (response.expectedContentLength > 0 && (uint64_t)response.expectedContentLength > self.limit) {
        [self end:TOO_LARGE];
        reply(NSURLSessionResponseCancel);
        return;
    }
    reply(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    self.received += data.length;
    if (self.response.statusCode >= 300) {
        if (self.received > DRAIN) [task cancel];
    } else if (self.received > self.limit) {
        [self end:TOO_LARGE];
        [task cancel];
    } else {
        @synchronized(self) { if (self.outcome == RUNNING) [self.body appendData:data]; }
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session; (void)task;
    if (!error) [self end:self.response ? COMPLETE : NO_ANSWER];
    else if (error.code == NSURLErrorTimedOut && !self.response) [self end:TIMED_OUT];
    else [self end:self.response ? CUT_OFF : NO_ANSWER];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))reply {
    (void)session; (void)task; (void)response; (void)request;
    reply(nil);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
      completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))reply {
    (void)session; (void)task;
    NSURLProtectionSpace *space = challenge.protectionSpace;
    // Certificates and the proxy keep the system's own checks.
    if (space.isProxy || [space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] ||
        [space.authenticationMethod isEqualToString:NSURLAuthenticationMethodClientCertificate]) {
        reply(NSURLSessionAuthChallengePerformDefaultHandling, nil);
        return;
    }
    // A server that asks for a login gets none. Every other reply makes macOS send the request
    // again, so its refusal is taken from here.
    if ([challenge.failureResponse isKindOfClass:NSHTTPURLResponse.class]) {
        self.response = (NSHTTPURLResponse *)challenge.failureResponse;
        [self end:COMPLETE];
    }
    reply(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}

@end

static NSURLSession *session(void) {
    static NSURLSession *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        c.HTTPCookieStorage = nil;
        c.HTTPShouldSetCookies = NO;
        c.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        c.URLCache = nil;
        c.URLCredentialStorage = nil;
        c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        c.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv12;
        c.HTTPMaximumConnectionsPerHost = 20;
        c.waitsForConnectivity = NO;
        // The defaults would name this app, the system version and the user's languages.
        c.HTTPAdditionalHeaders = @{@"User-Agent" : @"api-client/1.0", @"Accept-Language" : @"en"};
        NSOperationQueue *queue = [NSOperationQueue new];
        queue.maxConcurrentOperationCount = 1;
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
        shared = [NSURLSession sessionWithConfiguration:c delegate:nil delegateQueue:queue];
    });
    return shared;
}

static NSMutableDictionary<NSNumber *, BranchlineCall *> *calls(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary new]; });
    return d;
}

static BranchlineCall *find(uint64_t ticket) {
    NSMutableDictionary *d = calls();
    @synchronized(d) { return d[@(ticket)]; }
}

static NSString *text(const uint8_t *bytes, size_t len) {
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
}

uint64_t branchline_net_start(const uint8_t *method, size_t method_len, const uint8_t *url, size_t url_len,
                              const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len,
                              uint64_t limit, uint64_t timeout_ms, uint8_t loopback) {
    @autoreleasepool {
        NSString *address = text(url, url_len), *verb = text(method, method_len), *lines = text(headers, headers_len);
        NSURL *to = address ? [NSURL URLWithString:address] : nil;
        BOOL secure = [to.scheme isEqualToString:@"https"] && to.host.length;
        BOOL local = loopback && [to.scheme isEqualToString:@"http"] && [to.host isEqualToString:@"127.0.0.1"];
        if (!(secure || local) || to.user || to.password || !verb || !lines) return 0;
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:to];
        request.HTTPMethod = verb;
        request.timeoutInterval = timeout_ms / 1000.0;
        for (NSString *line in [lines componentsSeparatedByString:@"\n"]) {
            NSRange cut = [line rangeOfString:@": "];
            if (cut.location == NSNotFound) continue;
            [request setValue:[line substringFromIndex:NSMaxRange(cut)] forHTTPHeaderField:[line substringToIndex:cut.location]];
        }
        if (body_len) request.HTTPBody = [NSData dataWithBytes:body length:body_len];

        BranchlineCall *call = [BranchlineCall new];
        call.body = [NSMutableData new];
        call.limit = limit;
        call.deadline = NSProcessInfo.processInfo.systemUptime + timeout_ms / 1000.0;
        call.done = dispatch_group_create();
        dispatch_group_enter(call.done);
        call.reader = call.writer = -1;
        int ends[2];
        if (pipe(ends) == 0) {
            // A program started meanwhile must not hold the pipe open.
            fcntl(ends[0], F_SETFD, FD_CLOEXEC);
            fcntl(ends[1], F_SETFD, FD_CLOEXEC);
            call.reader = ends[0];
            call.writer = ends[1];
        }
        call.task = [session() dataTaskWithRequest:request];
        call.task.delegate = call;
        static uint64_t next = 1;
        uint64_t ticket;
        NSMutableDictionary *d = calls();
        @synchronized(d) { ticket = next++; d[@(ticket)] = call; }
        [call.task resume];
        return ticket;
    }
}

int32_t branchline_net_signal(uint64_t ticket) {
    @autoreleasepool {
        BranchlineCall *call = find(ticket);
        return call ? call.reader : -1;
    }
}

int32_t branchline_net_wait(uint64_t ticket, uint64_t ms) {
    @autoreleasepool {
        BranchlineCall *call = find(ticket);
        if (!call) return 1;
        double left = (call.deadline - NSProcessInfo.processInfo.systemUptime) * 1000;
        int64_t slice = left < (double)ms ? (left > 0 ? (int64_t)left + 1 : 0) : (int64_t)ms;
        if (dispatch_group_wait(call.done, dispatch_time(DISPATCH_TIME_NOW, slice * (int64_t)NSEC_PER_MSEC)) == 0) return 1;
        if (NSProcessInfo.processInfo.systemUptime < call.deadline) return 0;
        [call end:TIMED_OUT];
        [call.task cancel];
        return 1;
    }
}

void branchline_net_cancel(uint64_t ticket) {
    @autoreleasepool {
        BranchlineCall *call = find(ticket);
        [call end:CANCELLED];
        [call.task cancel];
    }
}

void branchline_net_finish(uint64_t ticket, uint64_t *out, size_t out_len) {
    if (out_len < 6) return;
    memset(out, 0, 6 * sizeof *out);
    @autoreleasepool {
        BranchlineCall *call = find(ticket);
        if (!call) { out[0] = CANCELLED; return; }
        NSMutableDictionary *d = calls();
        @synchronized(d) { [d removeObjectForKey:@(ticket)]; }
        if (call.outcome == RUNNING) { [call end:CANCELLED]; [call.task cancel]; }
        if (call.reader >= 0) close(call.reader);
        NSMutableString *lines = [NSMutableString new];
        [call.response.allHeaderFields enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSString *value, BOOL *stop) {
            (void)stop;
            NSString *line = [NSString stringWithFormat:@"%@: %@", key.lowercaseString, value];
            if ([line rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound) [lines appendFormat:@"%@\n", line];
        }];
        NSData *head = [lines dataUsingEncoding:NSUTF8StringEncoding];
        NSData *body;
        // Only a complete body is handed over: half a file must never look like a whole one.
        @synchronized(call) { body = call.outcome == COMPLETE ? call.body : nil; call.body = nil; }
        out[0] = (uint64_t)call.outcome;
        out[1] = (uint64_t)call.response.statusCode;
        out[2] = branchline_result_keep(head.bytes, head.length);
        out[3] = head.length;
        out[4] = branchline_result_keep(body.bytes, body.length);
        out[5] = body.length;
    }
}

/* From Blood's `ui.desktop`, which the app links. Its Blood service can't be used on worker threads. */
int32_t blood_ui_desktop_cred_get(const uint8_t *, uint64_t, const uint8_t *, uint64_t, uint8_t *, uint64_t, uint64_t *);
int32_t blood_ui_desktop_cred_set(const uint8_t *, uint64_t, const uint8_t *, uint64_t, const uint8_t *, uint64_t);
int32_t blood_ui_desktop_cred_delete(const uint8_t *, uint64_t, const uint8_t *, uint64_t);

int32_t branchline_key_get(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len,
                           uint8_t *out, size_t out_cap, uint64_t *out_len) {
    return blood_ui_desktop_cred_get(service, service_len, account, account_len, out, out_cap, out_len);
}

int32_t branchline_key_set(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len,
                           const uint8_t *secret, size_t secret_len) {
    return blood_ui_desktop_cred_set(service, service_len, account, account_len, secret, secret_len);
}

int32_t branchline_key_delete(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len) {
    return blood_ui_desktop_cred_delete(service, service_len, account, account_len);
}
