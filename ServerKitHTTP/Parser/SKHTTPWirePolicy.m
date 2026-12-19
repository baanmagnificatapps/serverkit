#import "Platform/SKBridge.h"
#import "SKHTTPWirePolicy.h"

#include "ServerKitCore/http.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <strings.h>

// Character sets are immutable and thread-safe; build each once.
static NSCharacterSet *SKHTTPSpaceAndTabCharacters(void) {
    static NSCharacterSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSCharacterSet characterSetWithCharactersInString:@" \t"]; });
    return set;
}

BOOL SKHTTPHostIsValid(NSString *host) {
    NSString *value = [host stringByTrimmingCharactersInSet:SKHTTPSpaceAndTabCharacters()];
    const char *s = value.UTF8String;
    return s && strlen(s) == [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] && sk_http_host(s);
}

BOOL SKHTTPTokenIsValid(NSString *token) {
    const char *s = token.UTF8String;
    return s && strlen(s) == [token lengthOfBytesUsingEncoding:NSUTF8StringEncoding] && sk_http_token(s);
}

BOOL SKHTTPHeaderValueBytesAreValid(const uint8_t *bytes, size_t length) {
    return sk_http_value(bytes, length);
}

NSArray<NSString *> *SKHTTPHeaderListMembers(NSString *value) {
    NSMutableArray<NSString *> *members = [NSMutableArray array];
    NSCharacterSet *whitespace = SKHTTPSpaceAndTabCharacters();
    for (NSString *component in [value ?: @"" componentsSeparatedByString:@","]) {
        NSString *member = [component stringByTrimmingCharactersInSet:whitespace];
        if (member.length > 0) [members addObject:member];
    }
    return members;
}

BOOL SKHTTPHeaderTokenListContains(NSString *value, NSString *token) {
    if (!value.length) return NO;
    for (NSString *member in SKHTTPHeaderListMembers(value)) {
        if ([member caseInsensitiveCompare:token] == NSOrderedSame) return YES;
    }
    return NO;
}

// An immutable snapshot can outlive both the connection and its parser.
// Host and connection policy need individual fields even on very short requests.
@interface SKHTTPFields : NSDictionary
- (instancetype)initWithParser:(sk_parser *)parser;
- (NSString *)valueForHeader:(NSString *)name;
@end

@implementation SKHTTPFields {
    sk_message _snapshot;
    NSDictionary *_materialized;
    // The immutable parser snapshot has at most one entry per header name.
    // Indexing by wire position also shares values across spelling variants.
    _Atomic(void *) _inlineValues[4];
    _Atomic(void *) *_values;
}

- (instancetype)initWithParser:(sk_parser *)parser {
    if ((self = [super init])) {
        _snapshot.headers = sk_take_headers(parser, &_snapshot.header_count);
        _values = _snapshot.header_count <= sizeof(_inlineValues) / sizeof(*_inlineValues)
            ? _inlineValues : calloc(_snapshot.header_count, sizeof(*_values));
    }
    return self;
}

- (void)dealloc {
    if (_values) {
        for (size_t i = 0; i < _snapshot.header_count; i++) {
            (void)(__bridge_transfer NSString *)atomic_load_explicit(&_values[i], memory_order_relaxed);
        }
        if (_values != _inlineValues) free(_values);
    }
    sk_free_headers(_snapshot.headers, _snapshot.header_count);
}
- (id)copyWithZone:(NSZone *)zone { return self; }
- (NSUInteger)count { return _snapshot.header_count; }

// Each slot owns one immutable string until the snapshot is destroyed.
// A racing first reader drops its extra copy and uses the published value.
- (NSString *)valueAtIndex:(size_t)index {
    if (!_values) return @(_snapshot.headers[index].value);
    void *cached = atomic_load_explicit(&_values[index], memory_order_acquire);
    if (!cached) {
        void *candidate = (__bridge_retained void *)@(_snapshot.headers[index].value);
        if (atomic_compare_exchange_strong_explicit(&_values[index], &cached, candidate,
                                                    memory_order_acq_rel, memory_order_acquire)) {
            cached = candidate;
        } else {
            (void)(__bridge_transfer NSString *)candidate;
        }
    }
    return (__bridge NSString *)cached;
}

- (NSString *)valueForHeader:(NSString *)name {
    const char *key = name.UTF8String;
    if (!key || strlen(key) != [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return nil;
    for (size_t i = 0; i < _snapshot.header_count; i++) {
        if (!strcasecmp(_snapshot.headers[i].name, key)) {
            return [self valueAtIndex:i];
        }
    }
    return nil;
}

- (NSDictionary *)materialized {
    @synchronized (self) {
        if (!_materialized) {
            NSMutableDictionary *fields = [NSMutableDictionary dictionaryWithCapacity:self.count];
            for (size_t i = 0; i < _snapshot.header_count; i++) {
                sk_header field = _snapshot.headers[i];
                fields[SKHTTPCanonicalHeaderName(@(field.name))] = [self valueAtIndex:i];
            }
            _materialized = [fields copy];
        }
        return _materialized;
    }
}

- (id)objectForKey:(id)key { return [[self materialized] objectForKey:key]; }
- (NSEnumerator *)keyEnumerator { return [[self materialized] keyEnumerator]; }
// GNUstep requires dictionary subclasses to implement fast enumeration explicitly.
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    return [[self materialized] countByEnumeratingWithState:state objects:objects count:count];
}
@end

NSDictionary *SKTakeHTTPHeaders(sk_parser *parser) {
    return [[SKHTTPFields alloc] initWithParser:parser];
}

NSString *SKHTTPHeaderValue(NSDictionary<NSString *, NSString *> *headers, NSString *name) {
    if ([headers isKindOfClass:SKHTTPFields.class]) return [(SKHTTPFields *)headers valueForHeader:name];
    NSString *exact = headers[name];
    if (exact != nil) return exact;
    for (NSString *key in headers) {
        if ([key caseInsensitiveCompare:name] == NSOrderedSame) return headers[key];
    }
    return nil;
}

NSString *SKHTTPCanonicalHeaderName(NSString *name) {
    static NSDictionary<NSString *, NSString *> *canonical;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *names = @[
            @"Host", @"Connection", @"Upgrade", @"Origin", @"Sec-WebSocket-Key",
            @"Sec-WebSocket-Protocol", @"Sec-WebSocket-Version", @"Sec-WebSocket-Extensions",
            @"Accept", @"Accept-Encoding", @"Accept-Language", @"Authorization", @"Cache-Control",
            @"Cookie", @"Content-Length", @"Content-Type", @"Expect", @"If-Match",
            @"If-Modified-Since", @"If-None-Match", @"Range", @"Referer", @"Transfer-Encoding",
            @"User-Agent", @"X-Real-IP", @"X-Forwarded-For", @"X-Forwarded-Proto",
            @"X-Forwarded-Host", @"Forwarded"
        ];
        NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary dictionary];
        for (NSString *entry in names) map[entry.lowercaseString] = entry;
        canonical = [map copy];
    });
    return canonical[name.lowercaseString] ?: name;
}

NSTimeInterval SKHTTPMonotonicTime(void) {
    return sk_now();
}
