#import "../Platform/SKJSON.h"
#import "SKRequest.h"
#import "ServerKitHTTP/SKHTTPRequest+Internal.h"
#import "ServerKitHTTP/Parser/SKHTTPWirePolicy.h"

#import "SKContent.h"
#import "SKRoute+Internal.h"

static NSDictionary<NSString *, NSString *> *SKCookiesFromHeader(NSString *header);
static BOOL SKIncomingCookieNameIsValid(NSString *name);
static BOOL SKIncomingCookieValueIsValid(NSString *value);

static NSString *SKURLDecodeFormComponent(NSString *value) {
    NSString *plusDecoded = [value stringByReplacingOccurrencesOfString:@"+" withString:@" "];
    return [plusDecoded stringByRemovingPercentEncoding] ?: plusDecoded;
}

static NSDictionary *SKQueryParameters(NSString *query) {
    if (query.length == 0) {
        return @{};
    }
    NSMutableDictionary<NSString *, NSString *> *parameters = [NSMutableDictionary dictionary];
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        if (pair.length == 0) {
            continue;
        }
        NSRange separator = [pair rangeOfString:@"="];
        NSString *rawName = separator.location == NSNotFound
                              ? pair
                              : [pair substringToIndex:separator.location];
        NSString *rawValue = separator.location == NSNotFound
                               ? @""
                               : [pair substringFromIndex:separator.location + 1];
        NSString *name = SKURLDecodeFormComponent(rawName);
        if (name.length > 0) {
            parameters[name] = SKURLDecodeFormComponent(rawValue);
        }
    }
    return [parameters copy];
}

@implementation SKRequest

{
    SKHTTPVerb _verb;
    BOOL _secure;
    NSString *_customMethod, *_customScheme;
    NSTimeInterval _deadlineTime;
    NSDate *_deadline;
    NSData *_storedBody;
    SKRequestPathCapture _pathCapture;
    NSString *_rawQuery;
    NSDictionary *_pathParameters, *_queryParameters, *_cookies;
    id _jsonBody;
    NSError *_jsonBodyError;
    BOOL _parsedJSON;
}

- (void)sk_setMethod:(NSString *)method scheme:(NSString *)scheme {
    _verb = SKVerbForName(method);
    if (!_verb) _customMethod = [[method uppercaseString] copy];
    _secure = [scheme isEqualToString:@"https"];
    if (!_secure && scheme.length && ![scheme isEqualToString:@"http"])
        _customScheme = [scheme.lowercaseString copy];
}

- (NSString *)method { return SKVerbName(_verb) ?: _customMethod; }
- (NSString *)scheme { return _customScheme ?: (_secure ? @"https" : @"http"); }

// Set once before publishing a buffered request to middleware or a handler.
- (void)sk_setDeadlineTime:(NSTimeInterval)time {
    _deadlineTime = time;
    _deadline = nil;
}

- (NSDate *)deadline {
    @synchronized (self) {
        if (!_deadline) _deadline = [NSDate dateWithTimeIntervalSinceReferenceDate:_deadlineTime];
        return _deadline;
    }
}

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters {
    return [self initWithMethod:method
                           path:path
                 pathParameters:pathParameters
                queryParameters:@{}
                        headers:@{}
                           body:[NSData data]];
}

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
               queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                       headers:(NSDictionary<NSString *, NSString *> *)headers
                          body:(NSData *)body {
    return [self initWithMethod:method
                           path:path
                 pathParameters:pathParameters
                queryParameters:queryParameters
                        headers:headers
                           body:body
                       deadline:[NSDate distantFuture]];
}

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
               queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                       headers:(NSDictionary<NSString *, NSString *> *)headers
                          body:(NSData *)body
                      deadline:(NSDate *)deadline {
    return [self initWithMethod:method
                           path:path
                 pathParameters:pathParameters
                queryParameters:queryParameters
                        headers:headers
                           host:@""
                  remoteAddress:@""
                  clientAddress:@""
                         scheme:@"http"
                           body:body
                       deadline:deadline];
}

- (instancetype)initWithMethod:(NSString *)method
                          path:(NSString *)path
                pathParameters:(NSDictionary<NSString *, NSString *> *)pathParameters
               queryParameters:(NSDictionary<NSString *, NSString *> *)queryParameters
                       headers:(NSDictionary<NSString *, NSString *> *)headers
                          host:(NSString *)host
                 remoteAddress:(NSString *)remoteAddress
                 clientAddress:(NSString *)clientAddress
                         scheme:(NSString *)scheme
                          body:(NSData *)body
                      deadline:(NSDate *)deadline {
    self = [super init];
    if (self) {
        [self sk_setMethod:method scheme:scheme];
        _path = [path copy] ?: @"/";
        _pathParameters = [pathParameters copy] ?: @{};
        _queryParameters = [queryParameters copy] ?: @{};
        _headers = [headers copy] ?: @{};
        _host = [host copy] ?: @"";
        _remoteAddress = [remoteAddress copy] ?: @"";
        _clientAddress = clientAddress.length > 0 ? [clientAddress copy] : _remoteAddress;
        _storedBody = [body copy] ?: [NSData data];
        _bodyMode = SKRequestBodyModeBuffered;
        _declaredBodyLength = _storedBody.length;
        _deadline = deadline ?: [NSDate distantFuture];
        _deadlineTime = _deadline.timeIntervalSinceReferenceDate;
    }
    return self;
}

- (instancetype)initStreamingWithMethod:(NSString *)method
                                    path:(NSString *)path
                          pathParameters:(NSDictionary<NSString *,NSString *> *)pathParameters
                         queryParameters:(NSDictionary<NSString *,NSString *> *)queryParameters
                                 headers:(NSDictionary<NSString *,NSString *> *)headers
                                    host:(NSString *)host
                           remoteAddress:(NSString *)remoteAddress
                           clientAddress:(NSString *)clientAddress
                                  scheme:(NSString *)scheme
                      declaredBodyLength:(unsigned long long)declaredBodyLength
                                deadline:(NSDate *)deadline {
    self = [super init];
    if (self) {
        [self sk_setMethod:method scheme:scheme];
        _path = [path copy] ?: @"/";
        _pathParameters = [pathParameters copy] ?: @{};
        _queryParameters = [queryParameters copy] ?: @{};
        _headers = [headers copy] ?: @{};
        _host = [host copy] ?: @"";
        _remoteAddress = [remoteAddress copy] ?: @"";
        _clientAddress = clientAddress.length > 0 ? [clientAddress copy] : _remoteAddress;
        _bodyMode = SKRequestBodyModeStreaming;
        _declaredBodyLength = declaredBodyLength;
        _deadline = deadline ?: [NSDate distantFuture];
        _deadlineTime = _deadline.timeIntervalSinceReferenceDate;
    }
    return self;
}

// Called before publication to middleware. Retain only immutable inputs.
- (void)sk_prepareParametersForRoute:(SKRoute *)route query:(NSString *)query {
    _pathCapture = route.requestPathCapture;
    if (_pathCapture) {
        _pathParameters = nil;
    }
    if (query.length) {
        _rawQuery = [query copy];
        _queryParameters = nil;
    }
}

- (NSDictionary *)pathParameters {
    if (!_pathCapture) return _pathParameters;
    @synchronized (self) {
        if (!_pathParameters) {
            _pathParameters = _pathCapture(_path);
        }
        return _pathParameters;
    }
}

- (NSDictionary *)queryParameters {
    if (!_rawQuery) return _queryParameters;
    @synchronized (self) {
        if (!_queryParameters) _queryParameters = SKQueryParameters(_rawQuery);
        return _queryParameters;
    }
}

- (NSDictionary *)cookies {
    @synchronized (self) {
        if (!_cookies) _cookies = SKCookiesFromHeader([self headerValueForName:@"Cookie"]);
        return _cookies;
    }
}

- (void)parseJSONIfNeeded {
    if (!_storedBody.length) return;
    @synchronized (self) {
        if (_parsedJSON) return;
        NSString *type = [self headerValueForName:@"Content-Type"];
        if ([type rangeOfString:@"application/json" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            NSError *error = nil;
            _jsonBody = SKJSONObjectWithData(_storedBody, &error);
            _jsonBodyError = error;
        }
        _parsedJSON = YES;
    }
}

- (id)jsonBody {
    [self parseJSONIfNeeded];
    return _jsonBody;
}

- (NSError *)jsonBodyError {
    [self parseJSONIfNeeded];
    return _jsonBodyError;
}

- (NSData *)body {
    if (self.bodyMode == SKRequestBodyModeStreaming) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Streaming request bodies are available only through SKUploadReceiver."];
    }
    return _storedBody ?: [NSData data];
}

- (void)sk_markCancelled {
    _cancelled = YES;
}

- (NSString *)headerValueForName:(NSString *)name {
    if (name.length == 0) {
        return @"";
    }
    NSString *value = SKHTTPHeaderValue(self.headers, name);
    return [value isKindOfClass:NSString.class] ? value : @"";
}

- (NSString *)bearerToken {
    NSString *header = [self headerValueForName:@"Authorization"];
    if (![header hasPrefix:@"Bearer "]) {
        return nil;
    }

    NSString *token = [header substringFromIndex:@"Bearer ".length];
    if (token.length == 0) {
        return nil;
    }
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    return [token rangeOfCharacterFromSet:whitespace].location == NSNotFound ? token : nil;
}

- (NSDictionary *)params { return self.pathParameters; }
- (NSDictionary *)query { return self.queryParameters; }
- (NSDictionary *)json { return [self JSONBodyObject]; }

- (NSDictionary<NSString *, id> *)JSONBodyObject {
    if (self.jsonBodyError != nil || ![self.jsonBody isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    return self.jsonBody;
}

- (id)JSONBodyValueForKey:(NSString *)key expectedClass:(Class)expectedClass {
    if (key.length == 0 || expectedClass == Nil) {
        return nil;
    }
    id value = [self JSONBodyObject][key];
    return [value isKindOfClass:expectedClass] ? value : nil;
}

- (id)decodeJSONBodyAsClass:(Class<SKContent>)contentClass error:(NSError **)error {
    if (self.jsonBodyError != nil) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:SKContentErrorDomain
                                        code:SKContentErrorMalformedJSON
                                    userInfo:@{
                NSLocalizedDescriptionKey: @"Request body contains malformed JSON.",
                NSUnderlyingErrorKey: self.jsonBodyError,
                SKContentErrorPathKey: @"$"
            }];
        }
        return nil;
    }
    SKContentDecoder *decoder = [[SKContentDecoder alloc] init];
    return [decoder decodeObjectOfClass:contentClass fromJSONObject:self.jsonBody error:error];
}

- (BOOL)isExpired {
    return [NSDate timeIntervalSinceReferenceDate] >= _deadlineTime;
}

- (void)sk_attachSession:(SKSession *)session {
    _session = session;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@ %p> %@ %@ params=%@ query=%@",
                                      NSStringFromClass(self.class), self,
                                      self.method, self.path,
                                      self.pathParameters, self.queryParameters];
}

@end

static NSDictionary<NSString *, NSString *> *SKCookiesFromHeader(NSString *header) {
    if (header.length == 0) {
        return @{};
    }
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceCharacterSet];
    NSMutableDictionary<NSString *, NSString *> *cookies = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *duplicates = [NSMutableSet set];
    for (NSString *rawPair in [header componentsSeparatedByString:@";"]) {
        NSString *pair = [rawPair stringByTrimmingCharactersInSet:whitespace];
        NSRange separator = [pair rangeOfString:@"="];
        if (separator.location == NSNotFound) {
            continue;
        }
        NSString *name = [[pair substringToIndex:separator.location]
                          stringByTrimmingCharactersInSet:whitespace];
        NSString *value = [[pair substringFromIndex:separator.location + 1]
                           stringByTrimmingCharactersInSet:whitespace];
        if (value.length >= 2 && [value hasPrefix:@"\""] && [value hasSuffix:@"\""]) {
            value = [value substringWithRange:NSMakeRange(1, value.length - 2)];
        }
        if (!SKIncomingCookieNameIsValid(name) || !SKIncomingCookieValueIsValid(value)) {
            continue;
        }
        if (cookies[name] != nil || [duplicates containsObject:name]) {
            [cookies removeObjectForKey:name];
            [duplicates addObject:name];
            continue;
        }
        cookies[name] = value;
    }
    return [cookies copy];
}

static BOOL SKIncomingCookieNameIsValid(NSString *name) {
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

static BOOL SKIncomingCookieValueIsValid(NSString *value) {
    if (value == nil || ![value canBeConvertedToEncoding:NSASCIIStringEncoding]) {
        return NO;
    }
    for (NSUInteger index = 0; index < value.length; index += 1) {
        unichar character = [value characterAtIndex:index];
        BOOL valid = character == 0x21 ||
                     (character >= 0x23 && character <= 0x2b) ||
                     (character >= 0x2d && character <= 0x3a) ||
                     (character >= 0x3c && character <= 0x5b) ||
                     (character >= 0x5d && character <= 0x7e);
        if (!valid) {
            return NO;
        }
    }
    return YES;
}
