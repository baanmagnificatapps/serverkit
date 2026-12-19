#import "SKHTTPRequestParser.h"

#import "SKHTTPRequest.h"
#import "SKHTTPWirePolicy.h"

@implementation SKHTTPRequestParser {
    sk_parser *_core;
    const sk_message *_msg;
    NSSet<NSString *> *_allowedMethods;
    NSString *_remoteAddress;
    NSString *_externalFailure;
}

static bool SKMethodAllowed(void *context, const char *method) {
    return [(__bridge NSSet *)context containsObject:@(method)];
}

- (instancetype)initWithLimits:(SKHTTPRequestParserLimits)limits
                allowedMethods:(NSSet<NSString *> *)allowedMethods
                 remoteAddress:(NSString *)remoteAddress {
    if ((self = [super init])) {
        _core = sk_parser_new(limits);
        if (!_core) return nil;
        _msg = sk_parser_message(_core);
        _allowedMethods = [allowedMethods copy];
        sk_parser_method_policy(_core, SKMethodAllowed, (__bridge void *)_allowedMethods);
        _remoteAddress = [remoteAddress copy];
        _offeredSubprotocols = @[];
    }
    return self;
}

- (void)dealloc { sk_parser_free(_core); }
- (SKHTTPRequestParserState)state { return (SKHTTPRequestParserState)_msg->state; }
- (NSInteger)failureStatus { return _msg->status; }
- (NSString *)failureReason { return _externalFailure ?: (_msg->error ? @(_msg->error) : nil); }
- (NSUInteger)headBytes { return _msg->head_bytes; }
- (BOOL)receivedAnyBytes { return _msg->received; }
- (BOOL)hasContentLength { return _msg->has_length; }
- (unsigned long long)declaredBodyLength { return _msg->content_length; }
- (void)resumeBody { sk_resume(_core); }
- (void)finishInput { sk_finish(_core); }
- (void)failWithStatus:(NSInteger)status reason:(NSString *)reason {
    if (_msg->state == SK_FAILED) return;
    _externalFailure = [reason copy];
    sk_reject(_core, (int)status, "Request rejected by transport.");
}

static int SKDeliverBody(void *context, const uint8_t *bytes, size_t n) {
    SKHTTPRequestParser *parser = (__bridge SKHTTPRequestParser *)context;
    SKHTTPRequestParserBodyHandler handler = parser.bodyHandler;
    return handler ? (int)handler(bytes, n) : 0;
}

- (NSUInteger)consumeBytes:(const uint8_t *)bytes length:(NSUInteger)length {
    size_t consumed = sk_parse(_core, bytes, length, SKDeliverBody, (__bridge void *)self);
    if (_requestHead || (_msg->state != SK_ADMIT && _msg->state != SK_UPGRADE)) return consumed;
    NSString *method = @(_msg->method);
    NSString *target = @(_msg->target);
    if (strchr(_msg->target, '%') && ![SKHTTPRequest isValidRequestTarget:target method:method]) {
        sk_reject(_core, 400, "Invalid request target.");
        return consumed;
    }
    NSDictionary *headers = SKTakeHTTPHeaders(_core);
    if (_msg->state == SK_UPGRADE) {
        _webSocketKey = headers[@"Sec-WebSocket-Key"];
        _offeredSubprotocols = [SKHTTPHeaderListMembers(headers[@"Sec-WebSocket-Protocol"]) copy];
    }
    _requestHead = [[SKHTTPRequest alloc] initStreamingWithMethod:method
                                                          target:target
                                                         headers:headers
                                              declaredBodyLength:_msg->content_length
                                                HTTPMajorVersion:_msg->major
                                                HTTPMinorVersion:_msg->minor
                                                   remoteAddress:_remoteAddress];
    return consumed;
}

@end
