#import "SKHTTPResponse.h"

static BOOL SKHTTPHeaderNameIsValid(NSString *name);
static BOOL SKHTTPHeaderValueIsValid(NSString *value);

@implementation SKHTTPResponseStream

- (instancetype)initWithNextChunk:(SKHTTPChunkProducer)nextChunk onClose:(void (^)(BOOL))onClose {
    if (!nextChunk) [NSException raise:NSInvalidArgumentException format:@"Missing chunk producer."];
    if ((self = [super init])) {
        _nextChunk = [nextChunk copy];
        _onClose = [onClose copy];
    }
    return self;
}
@end

@implementation SKHTTPResponse

- (instancetype)initWithStatusCode:(NSInteger)statusCode
                            headers:(NSDictionary<NSString *, NSString *> *)headers
              setCookieHeaderValues:(NSArray<NSString *> *)setCookieHeaderValues
                             stream:(SKHTTPResponseStream *)stream {
    self = [self initWithStatusCode:statusCode headers:headers
             setCookieHeaderValues:setCookieHeaderValues body:NSData.data];
    if (self) _stream = stream;
    return self;
}

- (instancetype)initWithStatusCode:(NSInteger)statusCode
                            headers:(NSDictionary<NSString *, NSString *> *)headers
                               body:(NSData *)body {
    return [self initWithStatusCode:statusCode
                            headers:headers
              setCookieHeaderValues:@[]
                               body:body];
}

- (instancetype)initWithStatusCode:(NSInteger)statusCode
                            headers:(NSDictionary<NSString *, NSString *> *)headers
              setCookieHeaderValues:(NSArray<NSString *> *)setCookieHeaderValues
                               body:(NSData *)body {
    self = [super init];
    if (self) {
        if (![setCookieHeaderValues isKindOfClass:[NSArray class]]) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Set-Cookie response values must be an array."];
        }
        if (statusCode < 200 || statusCode > 599) {
            [NSException raise:NSInvalidArgumentException format:@"Invalid HTTP status code: %ld", (long)statusCode];
        }
        if (headers.count + setCookieHeaderValues.count > 100) {
            [NSException raise:NSInvalidArgumentException format:@"Too many HTTP response headers."];
        }

        NSUInteger encodedBytes = 0;
        NSMutableDictionary<NSString *, NSString *> *immutableHeaders =
            [NSMutableDictionary dictionaryWithCapacity:headers.count];
        NSMutableSet<NSString *> *lowercaseHeaderNames = [NSMutableSet set];
        for (id rawName in headers) {
            id rawValue = headers[rawName];
            if (![rawName isKindOfClass:[NSString class]] ||
                ![rawValue isKindOfClass:[NSString class]]) {
                [NSException raise:NSInvalidArgumentException
                            format:@"HTTP response header names and values must be strings."];
            }
            NSString *name = [(NSString *)rawName copy];
            NSString *value = [(NSString *)rawValue copy];
            NSString *lowercaseName = name.lowercaseString;
            if (!SKHTTPHeaderNameIsValid(name) ||
                !SKHTTPHeaderValueIsValid(value) ||
                [lowercaseHeaderNames containsObject:lowercaseName] ||
                [lowercaseName isEqualToString:@"connection"] ||
                [lowercaseName isEqualToString:@"content-length"] ||
                [lowercaseName isEqualToString:@"transfer-encoding"] ||
                [lowercaseName isEqualToString:@"set-cookie"]) {
                [NSException raise:NSInvalidArgumentException format:@"Invalid HTTP response header: %@", name];
            }
            [lowercaseHeaderNames addObject:lowercaseName];
            immutableHeaders[name] = value;
            encodedBytes += [name lengthOfBytesUsingEncoding:NSASCIIStringEncoding];
            encodedBytes += [value lengthOfBytesUsingEncoding:NSASCIIStringEncoding] + 4;
        }
        NSMutableArray<NSString *> *immutableSetCookies =
            [NSMutableArray arrayWithCapacity:setCookieHeaderValues.count];
        for (id rawValue in setCookieHeaderValues) {
            if (![rawValue isKindOfClass:[NSString class]] ||
                !SKHTTPHeaderValueIsValid(rawValue)) {
                [NSException raise:NSInvalidArgumentException
                            format:@"Invalid Set-Cookie response header value."];
            }
            NSString *value = [(NSString *)rawValue copy];
            [immutableSetCookies addObject:value];
            encodedBytes += [@"Set-Cookie" lengthOfBytesUsingEncoding:NSASCIIStringEncoding];
            encodedBytes += [value lengthOfBytesUsingEncoding:NSASCIIStringEncoding] + 4;
        }
        if (encodedBytes > 32 * 1024) {
            [NSException raise:NSInvalidArgumentException format:@"HTTP response headers exceed 32 KiB."];
        }

        _statusCode = statusCode;
        _headers = [immutableHeaders copy];
        _setCookieHeaderValues = [immutableSetCookies copy];
        _body = [body copy] ?: [NSData data];
    }
    return self;
}

+ (instancetype)text:(NSString *)text statusCode:(NSInteger)statusCode {
    NSData *body = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    return [[self alloc] initWithStatusCode:statusCode
                                   headers:@{ @"Content-Type": @"text/plain; charset=utf-8" }
                                      body:body];
}

@end

static BOOL SKHTTPHeaderNameIsValid(NSString *name) {
    if (name.length == 0 || ![name canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    static NSCharacterSet *nonTokenCharacters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        nonTokenCharacters = [[NSCharacterSet characterSetWithCharactersInString:
            @"!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"] invertedSet];
    });
    return [name rangeOfCharacterFromSet:nonTokenCharacters].location == NSNotFound;
}

static BOOL SKHTTPHeaderValueIsValid(NSString *value) {
    if (value == nil || ![value canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    for (NSUInteger index = 0; index < value.length; index++) {
        unichar character = [value characterAtIndex:index];
        if (character != '\t' && (character < 0x20 || character > 0x7e)) {
            return NO;
        }
    }
    return YES;
}
