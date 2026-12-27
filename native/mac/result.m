#import <Foundation/Foundation.h>
#include "bridge.h"

static NSMutableDictionary<NSNumber *, NSData *> *held(void) {
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary new]; });
    return d;
}

uint64_t branchline_result_keep(const void *bytes, size_t len) {
    static uint64_t next = 1;
    NSData *data = [NSData dataWithBytes:bytes length:len];
    NSMutableDictionary *d = held();
    @synchronized(d) { uint64_t t = next++; d[@(t)] = data; return t; }
}

size_t branchline_result_copy(uint64_t token, uint8_t *out, size_t cap) {
    NSMutableDictionary *d = held();
    NSData *data;
    @synchronized(d) { data = d[@(token)]; }
    if (!data || data.length > cap) return 0;
    if (data.length) memcpy(out, data.bytes, data.length);
    return data.length;
}

void branchline_result_free(uint64_t token) {
    NSMutableDictionary *d = held();
    @synchronized(d) { [d removeObjectForKey:@(token)]; }
}
