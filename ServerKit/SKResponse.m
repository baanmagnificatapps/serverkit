#import "SKResponse.h"

#import "SKCookie.h"
#import "../Platform/SKJSON.h"

NSString * const SKHTTPHeaderCacheControl = @"Cache-Control";
NSString * const SKHTTPHeaderLocation = @"Location";

NSString * const SKHTTPCacheControlNoStore = @"no-store";

NSString * const SKHTTPContentTypeHTMLUTF8 = @"text/html; charset=utf-8";
NSString * const SKHTTPContentTypeJSONUTF8 = @"application/json; charset=utf-8";
NSString * const SKHTTPContentTypeTextPlainUTF8 = @"text/plain; charset=utf-8";

static void SKValidateResponseContentType(NSString *contentType, NSInteger status);
static void SKValidateResponseHeaders(NSDictionary<NSString *, NSString *> *headers);
static BOOL SKHeaderValueContainsNewline(NSString *value);
static BOOL SKHeaderNameIsReserved(NSString *name);
static NSString *SKLogEscapedResponseValue(NSString *value);

@implementation SKResponse

- (instancetype)initWithStatus:(NSInteger)status
                          body:(NSData *)body
                   contentType:(NSString *)contentType
                       headers:(NSDictionary<NSString *, NSString *> *)headers
         setCookieHeaderValues:(NSArray<NSString *> *)setCookieHeaderValues {
    self = [super init];
    if (self) {
        SKValidateResponseContentType(contentType, status);
        // NSDictionary.copy alone retains mutable strings that the caller may reuse.
        _headers = headers.count ? [[NSDictionary alloc] initWithDictionary:headers copyItems:YES] : @{};
        SKValidateResponseHeaders(_headers);
        _statusCode = status;
        _body = [body copy];
        _contentType = [contentType copy] ?: @"";
        _setCookieHeaderValues = [setCookieHeaderValues copy] ?: @[];
    }
    return self;
}

+ (instancetype)responseWithStatus:(NSInteger)status
                              body:(NSData *)body
                       contentType:(NSString *)contentType {
    return [self responseWithStatus:status body:body contentType:contentType headers:@{}];
}

+ (instancetype)responseWithStatus:(NSInteger)status
                              body:(NSData *)body
                       contentType:(NSString *)contentType
                           headers:(NSDictionary<NSString *, NSString *> *)headers {
    return [[self alloc] initWithStatus:status
                                   body:body
                            contentType:contentType
                                headers:headers
                  setCookieHeaderValues:@[]];
}

+ (instancetype)streamWithStatus:(NSInteger)status
                     contentType:(NSString *)contentType
                         headers:(NSDictionary<NSString *, NSString *> *)headers
                       nextChunk:(SKHTTPChunkProducer)nextChunk
                         onClose:(void (^)(BOOL))onClose {
    if (status < 200 || status > 599 || status == 204 || status == 205 || status == 304)
        [NSException raise:NSInvalidArgumentException format:@"This status cannot stream a body."];
    SKResponse *response = [self responseWithStatus:status body:NSData.data contentType:contentType headers:headers];
    response->_stream = [[SKHTTPResponseStream alloc] initWithNextChunk:nextChunk onClose:onClose];
    return response;
}

+ (instancetype)eventStreamWithNextChunk:(SKHTTPChunkProducer)nextChunk onClose:(void (^)(BOOL))onClose {
    return [self streamWithStatus:200 contentType:@"text/event-stream; charset=utf-8"
                          headers:@{@"Cache-Control": @"no-cache, no-transform", @"X-Accel-Buffering": @"no"}
                        nextChunk:nextChunk onClose:onClose];
}

+ (NSData *)eventWithData:(NSString *)data name:(NSString *)name identifier:(NSString *)identifier {
    if (!data || (name && SKHeaderValueContainsNewline(name)) ||
        (identifier && SKHeaderValueContainsNewline(identifier)) ||
        (identifier && [identifier rangeOfString:@"\0"].location != NSNotFound))
        [NSException raise:NSInvalidArgumentException format:@"Invalid SSE field."];
    NSMutableString *event = [NSMutableString string];
    if (identifier) [event appendFormat:@"id: %@\n", identifier];
    if (name) [event appendFormat:@"event: %@\n", name];
    NSString *lines = [[data stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                        stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    for (NSString *line in [lines componentsSeparatedByString:@"\n"])
        [event appendFormat:@"data: %@\n", line];
    [event appendString:@"\n"];
    return [event dataUsingEncoding:NSUTF8StringEncoding];
}

- (instancetype)responseBySettingCookie:(SKCookie *)cookie {
    if (cookie == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Cookie cannot be nil."];
    }
    NSMutableArray<NSString *> *values = [self.setCookieHeaderValues mutableCopy];
    [values addObject:cookie.serializedHeaderValue];
    SKResponse *copy = [[SKResponse alloc] initWithStatus:self.statusCode
                                                     body:self.body
                                              contentType:self.contentType
                                                  headers:self.headers
                                    setCookieHeaderValues:values];
    copy->_stream = self.stream;
    return copy;
}

- (instancetype)responseByDeletingCookieNamed:(NSString *)name {
    return [self responseBySettingCookie:[SKCookie deletionCookieWithName:name]];
}

+ (instancetype)created:(id)object {
    return [self json:object status:201];
}

+ (instancetype)noContent {
    return [self responseWithStatus:204 body:NSData.data contentType:@""];
}

+ (instancetype)redirectTo:(NSString *)location {
    return [self responseWithStatus:302 body:NSData.data contentType:SKHTTPContentTypeTextPlainUTF8
                              headers:@{SKHTTPHeaderLocation: location}];
}

+ (instancetype)badRequest:(NSString *)message {
    return [self text:message status:400];
}

+ (instancetype)unauthorized {
    return [self text:@"Unauthorized" status:401];
}

+ (instancetype)forbidden {
    return [self text:@"Forbidden" status:403];
}

+ (instancetype)notFound {
    return [self text:@"Not Found" status:404];
}

+ (instancetype)conflict:(NSString *)message {
    return [self text:message status:409];
}

+ (instancetype)unprocessableEntity:(id)errors {
    return [self json:errors status:422];
}

+ (instancetype)internalServerError {
    return [self text:@"Internal Server Error" status:500];
}

+ (instancetype)text:(NSString *)text {
    return [self text:text status:SKHTTPStatusOK];
}

+ (instancetype)text:(NSString *)text status:(NSInteger)status {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    return [self responseWithStatus:status body:data contentType:SKHTTPContentTypeTextPlainUTF8];
}

+ (instancetype)html:(NSString *)html {
    return [self html:html status:SKHTTPStatusOK];
}

+ (instancetype)html:(NSString *)html status:(NSInteger)status {
    return [self html:html status:status headers:@{}];
}

+ (instancetype)html:(NSString *)html
              status:(NSInteger)status
             headers:(NSDictionary<NSString *, NSString *> *)headers {
    NSData *data = [html dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    return [self responseWithStatus:status
                               body:data
                        contentType:SKHTTPContentTypeHTMLUTF8
                            headers:headers];
}

+ (instancetype)json:(id)object {
    return [self json:object status:SKHTTPStatusOK];
}

+ (instancetype)json:(id)object status:(NSInteger)status {
    NSError *error = nil;
    NSData *data = nil;
    @try {
        data = SKJSONDataWithObject(object, 0, &error);
    } @catch (NSException *exception) {
        NSLog(@"ServerKit event=response_serialization_failed exception=\"%@\" reason=\"%@\"",
              SKLogEscapedResponseValue(exception.name ?: @""),
              SKLogEscapedResponseValue(exception.reason ?: @""));
        return [self text:@"Internal Server Error" status:SKHTTPStatusInternalServerError];
    }
    if (data == nil) {
        NSLog(@"ServerKit event=response_serialization_failed reason=\"%@\"",
              SKLogEscapedResponseValue(error.localizedDescription ?: @"unknown error"));
        return [self text:@"Internal Server Error" status:SKHTTPStatusInternalServerError];
    }
    return [self responseWithStatus:status body:data contentType:SKHTTPContentTypeJSONUTF8];
}

@end

static void SKValidateResponseContentType(NSString *contentType, NSInteger status) {
    // Responses that carry no body (1xx, 204, 304) may leave the type out.
    BOOL bodiless = (status >= 100 && status < 200) || status == 204 || status == 304;
    if (contentType.length == 0 && bodiless) {
        return;
    }
    if (contentType.length == 0 || SKHeaderValueContainsNewline(contentType)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Invalid response content type."];
    }
}

static void SKValidateResponseHeaders(NSDictionary<NSString *, NSString *> *headers) {
    for (NSString *name in headers) {
        NSString *value = headers[name];
        if (name.length == 0 ||
            [name rangeOfString:@":"].location != NSNotFound ||
            SKHeaderValueContainsNewline(name) ||
            SKHeaderValueContainsNewline(value) ||
            SKHeaderNameIsReserved(name)) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Invalid response header: %@", name];
        }
    }
}

static BOOL SKHeaderValueContainsNewline(NSString *value) {
    NSCharacterSet *newlines = [NSCharacterSet newlineCharacterSet];
    return [value rangeOfCharacterFromSet:newlines].location != NSNotFound;
}

static BOOL SKHeaderNameIsReserved(NSString *name) {
    NSArray<NSString *> *reserved = @[ @"connection", @"content-length", @"content-type", @"set-cookie", @"transfer-encoding" ];
    return [reserved containsObject:name.lowercaseString];
}

static NSString *SKLogEscapedResponseValue(NSString *value) {
    NSString *escaped = [[(value ?: @"") stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                         stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    escaped = [[escaped stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"]
               stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return escaped;
}
