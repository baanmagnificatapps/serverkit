#import "Platform/SKBridge.h"
#import "SKHTTPResponseSerializer.h"
#import "SKHTTPResponse.h"
#include "ServerKitCore/http.h"

static NSData *SKSerialized(sk_buffer *out, BOOL ok) {
    if (ok) return SKTakeBuffer(out);
    sk_dispose(out);
    return [NSData data];
}

@implementation SKHTTPResponseSerializer

+ (NSUInteger)transmittedBodyLengthForResponse:(SKHTTPResponse *)response
                                 requestMethod:(NSString *)requestMethod {
    if (sk_no_body((int)response.statusCode) || [requestMethod isEqualToString:@"HEAD"]) return 0;
    return response.body.length;
}

+ (NSData *)headForResponse:(SKHTTPResponse *)response
              requestMethod:(NSString *)requestMethod
                  keepAlive:(BOOL)keepAlive
           keepAliveTimeout:(NSUInteger)keepAliveTimeout
   remainingKeepAliveRequests:(NSUInteger)remainingKeepAliveRequests
               extraHeaders:(NSDictionary<NSString *, NSString *> *)extraHeaders {
    NSInteger status = response.statusCode;
    sk_buffer out = {0};
    BOOL hasType = NO;
    for (NSString *name in response.headers)
        if ([name caseInsensitiveCompare:@"Content-Type"] == NSOrderedSame) hasType = YES;
    BOOL ok = sk_response_head_framed(&out, (int)status, response.body.length, hasType, keepAlive,
                                      keepAliveTimeout, remainingKeepAliveRequests, response.stream != nil);
    for (NSString *name in [response.headers.allKeys sortedArrayUsingSelector:@selector(caseInsensitiveCompare:)])
        ok = ok && sk_header_line(&out, name.UTF8String, response.headers[name].UTF8String);
    for (NSString *value in response.setCookieHeaderValues)
        ok = ok && sk_header_line(&out, "Set-Cookie", value.UTF8String);
    for (NSString *name in [extraHeaders.allKeys sortedArrayUsingSelector:@selector(compare:)])
        ok = ok && sk_header_line(&out, name.UTF8String, extraHeaders[name].UTF8String);
    return SKSerialized(&out, ok && sk_end_headers(&out));
}

+ (NSData *)webSocketAcceptHeadWithAcceptValue:(NSString *)acceptValue subprotocol:(NSString *)subprotocol {
    sk_buffer out = {0};
    return SKSerialized(&out, sk_upgrade_head(&out, acceptValue.UTF8String, subprotocol.UTF8String));
}

+ (NSString *)reasonPhraseForStatus:(NSInteger)status { return @(sk_reason((int)status)); }

@end
