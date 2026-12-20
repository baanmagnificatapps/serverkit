// Fuzz target for SKHTTPRequestParser (llhttp plus the ServerKit request policy).
//
// Input layout: byte 0 selects the feed step, byte 1 selects limits; the rest
// is the client byte stream. Checked invariants (any violation aborts):
//   - consumeBytes never reports more bytes than it was given;
//   - any accepted head satisfies the transport policy: allowed method,
//     strictly valid origin-form target, HTTP/1.0 or HTTP/1.1, unique visible
//     ASCII headers within the configured limits, a valid Host (required for
//     HTTP/1.1), no Transfer-Encoding or Expect, and a well-formed WebSocket
//     handshake for upgrades;
//   - body bytes never exceed the declared Content-Length and equal it when
//     the message completes;
//   - the outcome is identical whether the stream arrives whole, in chunks,
//     or one byte at a time. One divergence is allowed: when a request is both
//     malformed (llhttp's 400) and over a per-field limit (414/431), which one
//     is reported can depend on where llhttp's span boundaries fall, because
//     llhttp does not deliver a pending span when it stops on an error.

#import <Foundation/Foundation.h>

#import "SKHTTPRequest.h"
#import "SKHTTPRequestParser.h"
#import "SKHTTPWirePolicy.h"

#include <stdio.h>
#include <stdlib.h>

#define CHECK(condition)                                                              \
    do {                                                                              \
        if (!(condition)) {                                                           \
            fprintf(stderr, "CHECK failed: %s (%s:%d)\n", #condition, __FILE__, __LINE__); \
            abort();                                                                  \
        }                                                                             \
    } while (0)

typedef struct {
    SKHTTPRequestParserState state;
    NSInteger failureStatus;
    unsigned long long bodyBytes;
    NSUInteger consumedTotal;
    BOOL hadHead;
} SKFuzzOutcome;

static NSSet<NSString *> *SKFuzzMethods(void) {
    static NSSet<NSString *> *methods;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        methods = [NSSet setWithArray:@[ @"GET", @"HEAD", @"POST", @"PUT", @"PATCH", @"DELETE", @"OPTIONS" ]];
    });
    return methods;
}

static void SKFuzzCheckHead(SKHTTPRequestParser *parser, SKHTTPRequestParserLimits limits) {
    SKHTTPRequest *head = parser.requestHead;
    CHECK(head != nil);
    CHECK([SKFuzzMethods() containsObject:head.method]);
    CHECK(![head.target isEqualToString:@"*"]);
    CHECK([SKHTTPRequest isValidRequestTarget:head.target method:head.method]);
    CHECK(head.target.length <= limits.maxRequestTargetBytes);
    CHECK(head.HTTPMajorVersion == 1 && head.HTTPMinorVersion <= 1);
    CHECK(head.headers.count <= limits.maxRequestHeaderCount);
    CHECK(parser.headBytes <= limits.maxRequestHeaderBytes);
    NSMutableSet<NSString *> *names = [NSMutableSet set];
    for (NSString *name in head.headers) {
        NSString *value = head.headers[name];
        CHECK(SKHTTPTokenIsValid(name));
        CHECK(name.length <= limits.maxRequestHeaderNameBytes);
        CHECK(value.length <= limits.maxRequestHeaderValueBytes);
        NSData *bytes = [value dataUsingEncoding:NSASCIIStringEncoding];
        CHECK(bytes != nil && SKHTTPHeaderValueBytesAreValid(bytes.bytes, bytes.length));
        CHECK(![names containsObject:name.lowercaseString]);
        [names addObject:name.lowercaseString];
    }
    CHECK(SKHTTPHeaderValue(head.headers, @"Transfer-Encoding") == nil);
    CHECK(SKHTTPHeaderValue(head.headers, @"Expect") == nil);
    NSString *host = SKHTTPHeaderValue(head.headers, @"Host");
    if (head.HTTPMinorVersion == 1) CHECK(host.length > 0);
    if (host != nil) CHECK(SKHTTPHostIsValid(host));
    if (parser.state == SKHTTPRequestParserStateUpgrade) {
        CHECK([head.method isEqualToString:@"GET"] && head.HTTPMinorVersion == 1);
        CHECK(parser.webSocketKey.length == 24);
        CHECK([SKHTTPHeaderValue(head.headers, @"Sec-WebSocket-Version") isEqualToString:@"13"]);
        CHECK(!parser.hasContentLength || parser.declaredBodyLength == 0);
    }
}

static SKFuzzOutcome SKFuzzParse(const uint8_t *bytes, NSUInteger length, NSUInteger step,
                                 SKHTTPRequestParserLimits limits) {
    SKFuzzOutcome outcome = { SKHTTPRequestParserStateHead, 0, 0, 0, NO };
    SKHTTPRequestParser *parser = [[SKHTTPRequestParser alloc] initWithLimits:limits
                                                               allowedMethods:SKFuzzMethods()
                                                                remoteAddress:@"127.0.0.1"];
    // Compare one fresh parser with one previously used for an authenticated
    // request. A second request must be independent of all prior state.
    if (step == 1) {
        const char *seed = "POST /prior?secret=1 HTTP/1.1\r\nHost: a\r\nAuthorization: old\r\nContent-Length: 1\r\n\r\n";
        CHECK([parser consumeBytes:(const uint8_t *)seed length:strlen(seed)] == strlen(seed));
        [parser resumeBody];
        CHECK([parser consumeBytes:(const uint8_t *)"x" length:1] == 1);
        CHECK([parser resetForNextRequest]);
        CHECK(!parser.receivedAnyBytes && !parser.requestHead && !parser.hasContentLength);
    }
    __block unsigned long long bodyBytes = 0;
    parser.bodyHandler = ^NSInteger(const uint8_t *body, NSUInteger bodyLength) {
        (void)body;
        bodyBytes += bodyLength;
        return 0;
    };
    NSUInteger offset = 0;
    for (NSUInteger guard = 0; guard < length + 8 && offset < length; guard++) {
        SKHTTPRequestParserState state = parser.state;
        if (state == SKHTTPRequestParserStateHeadersComplete) {
            SKFuzzCheckHead(parser, limits);
            outcome.hadHead = YES;
            [parser resumeBody];
            continue;
        }
        if (state != SKHTTPRequestParserStateHead && state != SKHTTPRequestParserStateBody) break;
        NSUInteger available = MIN(step, length - offset);
        NSUInteger consumed = [parser consumeBytes:bytes + offset length:available];
        CHECK(consumed <= available);
        offset += consumed;
        if (consumed == 0 && parser.state == state) break;
    }
    if (parser.state == SKHTTPRequestParserStateHeadersComplete) {
        SKFuzzCheckHead(parser, limits);
        outcome.hadHead = YES;
        [parser resumeBody];
    }
    if (parser.state == SKHTTPRequestParserStateUpgrade) {
        SKFuzzCheckHead(parser, limits);
        outcome.hadHead = YES;
    }
    if (parser.state == SKHTTPRequestParserStateHead || parser.state == SKHTTPRequestParserStateBody)
        [parser finishInput];
    if (parser.hasContentLength) CHECK(bodyBytes <= parser.declaredBodyLength);
    if (parser.state == SKHTTPRequestParserStateComplete) {
        CHECK(outcome.hadHead);
        CHECK(bodyBytes == (parser.hasContentLength ? parser.declaredBodyLength : 0));
    }
    if (parser.state == SKHTTPRequestParserStateFailed) {
        CHECK(parser.failureStatus >= 400 && parser.failureStatus <= 599);
        CHECK(parser.failureReason.length > 0);
    }
    outcome.state = parser.state;
    outcome.failureStatus = parser.failureStatus;
    outcome.bodyBytes = bodyBytes;
    outcome.consumedTotal = offset;
    return outcome;
}

static BOOL SKFuzzIsLimitStatus(NSInteger status) {
    return status == 414 || status == 431;
}

/// Equal statuses, or the one permitted malformed-versus-limit divergence.
static BOOL SKFuzzStatusesAgree(NSInteger a, NSInteger b) {
    if (a == b) return YES;
    return (a == 400 && SKFuzzIsLimitStatus(b)) || (b == 400 && SKFuzzIsLimitStatus(a));
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size < 2) return 0;
    @autoreleasepool {
        NSUInteger step = 1 + data[0] % 48;
        uint8_t selector = data[1];
        SKHTTPRequestParserLimits limits = {
            .maxRequestTargetBytes = (selector & 1) ? 64 : 8 * 1024,
            .maxRequestLineBytes = (selector & 1) ? 96 : 8 * 1024 + 64,
            .maxRequestHeaderBytes = (selector & 2) ? 256 : 32 * 1024,
            .maxRequestHeaderCount = (selector & 4) ? 4 : 100,
            .maxRequestHeaderNameBytes = (selector & 8) ? 16 : 128,
            .maxRequestHeaderValueBytes = (selector & 16) ? 32 : 8 * 1024
        };
        if (limits.maxRequestHeaderBytes < limits.maxRequestTargetBytes)
            limits.maxRequestHeaderBytes = limits.maxRequestTargetBytes;
        const uint8_t *stream = data + 2;
        NSUInteger length = size - 2;

        SKFuzzOutcome chunked = SKFuzzParse(stream, length, step, limits);
        SKFuzzOutcome whole = SKFuzzParse(stream, length, length ? length : 1, limits);
        SKFuzzOutcome bytewise = SKFuzzParse(stream, length, 1, limits);
        if (!(chunked.state == whole.state && whole.state == bytewise.state)) {
            fprintf(stderr, "state differs: chunked %ld, whole %ld, bytewise %ld\n", (long)chunked.state,
                    (long)whole.state, (long)bytewise.state);
            abort();
        }
        if (!SKFuzzStatusesAgree(chunked.failureStatus, whole.failureStatus) ||
            !SKFuzzStatusesAgree(whole.failureStatus, bytewise.failureStatus) ||
            !SKFuzzStatusesAgree(chunked.failureStatus, bytewise.failureStatus)) {
            fprintf(stderr, "status differs: chunked %ld, whole %ld, bytewise %ld\n", (long)chunked.failureStatus,
                    (long)whole.failureStatus, (long)bytewise.failureStatus);
            abort();
        }
        CHECK(chunked.bodyBytes == whole.bodyBytes && whole.bodyBytes == bytewise.bodyBytes);
        CHECK(chunked.hadHead == whole.hadHead && whole.hadHead == bytewise.hadHead);
        if (whole.state == SKHTTPRequestParserStateComplete || whole.state == SKHTTPRequestParserStateUpgrade)
            CHECK(chunked.consumedTotal == whole.consumedTotal && whole.consumedTotal == bytewise.consumedTotal);
    }
    return 0;
}
