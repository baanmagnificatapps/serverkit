#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitHTTP/SKHTTPRequest.h>
#import "ServerKitHTTP/Parser/SKHTTPRequestParser.h"
#import "ServerKitHTTP/Parser/SKHTTPWirePolicy.h"

@interface SKTestAddressContent : NSObject <SKContent>
@property (nonatomic, copy) NSString *street;
@property (nonatomic, copy) NSString *postalCode;
@end

@implementation SKTestAddressContent
+ (NSDictionary<NSString *, SKContentField *> *)contentFields {
    return @{
        @"street": [SKContentField requiredString],
        @"postal_code": [[SKContentField requiredString] mappedToProperty:@"postalCode"]
    };
}
@end

@interface SKTestChildContent : NSObject <SKContent>
@property (nonatomic, copy) NSString *name;
@end

@implementation SKTestChildContent
+ (NSDictionary<NSString *, SKContentField *> *)contentFields {
    return @{ @"name": [SKContentField requiredString] };
}
@end

@interface SKTestCreateUserContent : NSObject <SKContent>
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, strong) NSDate *createdAt;
@property (nonatomic, strong) SKTestAddressContent *address;
@property (nonatomic, copy) NSArray<NSString *> *tags;
@property (nonatomic, copy) NSArray<SKTestChildContent *> *children;
@property (nonatomic, strong) NSNumber *score;
@property (nonatomic, strong) NSNumber *active;
@end


@implementation SKTestCreateUserContent
+ (NSDictionary<NSString *, SKContentField *> *)contentFields {
    return @{
        @"display_name": [[SKContentField requiredString] mappedToProperty:@"displayName"],
        @"created_at": [[SKContentField requiredISO8601Date] mappedToProperty:@"createdAt"],
        @"address": [SKContentField requiredObjectOfClass:[SKTestAddressContent class]],
        @"tags": [SKContentField requiredArrayOfField:[SKContentField requiredString]],
        @"children": [SKContentField requiredArrayOfField:
            [SKContentField requiredObjectOfClass:[SKTestChildContent class]]],
        @"score": [SKContentField requiredNumber],
        @"active": [SKContentField requiredBoolean]
    };
}
@end

@interface SKHeaderCountingRequest : SKRequest
@property (nonatomic) NSUInteger headerReads;
@end

@implementation SKHeaderCountingRequest
- (NSString *)headerValueForName:(NSString *)name {
    self.headerReads++;
    return [super headerValueForName:name];
}
@end

@interface SKRequestTests : XCTestCase
@end

@implementation SKRequestTests

- (void)testCachedWireHeaderIsReleasedWithItsSnapshot {
    __weak NSString *cached = nil;
    @autoreleasepool {
        SKHTTPRequestParser *parser = [[SKHTTPRequestParser alloc]
            initWithLimits:(SKHTTPRequestParserLimits){8192, 8256, 32768, 100, 128, 8192}
            allowedMethods:[NSSet setWithObject:@"GET"] remoteAddress:@"127.0.0.1"];
        NSData *wire = [@"GET / HTTP/1.1\r\nHost: a-long-hostname-for-the-lifetime-test.example.org\r\n\r\n"
            dataUsingEncoding:NSUTF8StringEncoding];
        [parser consumeBytes:wire.bytes length:wire.length];
        cached = SKHTTPHeaderValue(parser.requestHead.headers, @"Host");
        XCTAssertNotNil(cached);
        XCTAssertTrue(cached == SKHTTPHeaderValue(parser.requestHead.headers, @"host"));
    }
    XCTAssertNil(cached);
}

- (void)testWireHeadersSupportFastEnumerationAfterParsing {
    NSDictionary *headers;
    @autoreleasepool {
        SKHTTPRequestParser *parser = [[SKHTTPRequestParser alloc]
            initWithLimits:(SKHTTPRequestParserLimits){8192, 8256, 32768, 100, 128, 8192}
            allowedMethods:[NSSet setWithObject:@"GET"] remoteAddress:@"127.0.0.1"];
        NSData *wire = [@"GET / HTTP/1.1\r\nhOsT: example.org\r\nX-Test: ok\r\n\r\n"
            dataUsingEncoding:NSUTF8StringEncoding];
        [parser consumeBytes:wire.bytes length:wire.length];
        headers = parser.requestHead.headers;
    }

    NSMutableDictionary *seen = [NSMutableDictionary dictionary];
    for (NSString *key in headers) {
        seen[key] = headers[key];
    }
    XCTAssertEqualObjects(seen, (@{@"Host": @"example.org", @"X-Test": @"ok"}));
}

- (void)testWireHeadersShareValuesAcrossConcurrentLookupsAndEnumeration {
    NSDictionary *headers;
    @autoreleasepool {
        SKHTTPRequestParser *parser = [[SKHTTPRequestParser alloc]
            initWithLimits:(SKHTTPRequestParserLimits){8192, 8256, 32768, 100, 128, 8192}
            allowedMethods:[NSSet setWithObject:@"GET"] remoteAddress:@"127.0.0.1"];
        NSData *wire = [@"GET / HTTP/1.1\r\nAccept: */*\r\nX-A: a\r\nX-B: b\r\nX-Test: ok\r\nhOsT: api.long-example.org:8080\r\n\r\n"
            dataUsingEncoding:NSUTF8StringEncoding];
        [parser consumeBytes:wire.bytes length:wire.length];
        headers = parser.requestHead.headers;
    }

    NSString *values[16] = {nil};
    NSString *__strong *slots = values;
    dispatch_apply(16, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) {
        @autoreleasepool {
            slots[i] = i % 2 ? SKHTTPHeaderValue(headers, @"HOST") : headers[@"Host"];
        }
    });
    XCTAssertEqualObjects(values[0], @"api.long-example.org:8080");
    for (NSUInteger i = 1; i < 16; i++) XCTAssertTrue(values[i] == values[0]);
    XCTAssertEqualObjects(SKHTTPHeaderValue(headers, @"x-test"), @"ok");
    XCTAssertNil(SKHTTPHeaderValue(headers, @"Missing"));
    XCTAssertNil(SKHTTPHeaderValue(headers, @"Host\0invalid"));
}

- (void)testCookiesAndJSONOnlyReadHeadersOnceOnDemand {
    SKHeaderCountingRequest *request = [[SKHeaderCountingRequest alloc]
        initWithMethod:@"POST" path:@"/" pathParameters:@{} queryParameters:@{}
        headers:@{@"Cookie": @"id=one", @"Content-Type": @"application/json"}
        body:[@"{" dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqual(request.headerReads, 0u);
    XCTAssertEqualObjects(request.cookies[@"id"], @"one");
    XCTAssertEqualObjects(request.cookies[@"id"], @"one");
    XCTAssertEqual(request.headerReads, 1u);
    XCTAssertNotNil(request.jsonBodyError);
    XCTAssertNil(request.jsonBody);
    XCTAssertEqual(request.headerReads, 2u);
}

- (void)testRequestCopiesPathQueryHeadersAndBody {
    NSData *body = [@"plain" dataUsingEncoding:NSUTF8StringEncoding];
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"post"
                                                      path:@"/submit"
                                            pathParameters:@{ @"id": @"7" }
                                           queryParameters:@{ @"q": @"hello" }
                                                   headers:@{ @"Content-Type": @"text/plain" }
                                                      body:body];

    XCTAssertEqualObjects(request.method, @"POST");
    XCTAssertEqualObjects(request.path, @"/submit");
    XCTAssertEqualObjects(request.pathParameters[@"id"], @"7");
    XCTAssertEqualObjects(request.queryParameters[@"q"], @"hello");
    XCTAssertEqualObjects(request.headers[@"Content-Type"], @"text/plain");
    XCTAssertEqualObjects(request.body, body);
}

- (void)testParsesJSONBodyWhenContentTypeIsJSON {
    NSData *body = [@"{\"name\":\"Stephen\"}" dataUsingEncoding:NSUTF8StringEncoding];
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"POST"
                                                      path:@"/json"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{ @"content-type": @"application/json; charset=utf-8" }
                                                      body:body];

    XCTAssertNil(request.jsonBodyError);
    XCTAssertEqualObjects(request.jsonBody[@"name"], @"Stephen");
}

- (void)testInvalidJSONBodyStoresParseError {
    NSData *body = [@"{" dataUsingEncoding:NSUTF8StringEncoding];
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"POST"
                                                      path:@"/json"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{ @"Content-Type": @"application/json" }
                                                      body:body];

    XCTAssertNil(request.jsonBody);
    XCTAssertNotNil(request.jsonBodyError);
    XCTAssertNil(request.JSONBodyObject);
}

- (void)testHeaderLookupIsCaseInsensitiveAndMissingHeadersReturnEmptyString {
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET"
                                                      path:@"/"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{ @"x-REQUEST-id": @"request-42" }
                                                      body:[NSData data]];

    XCTAssertEqualObjects([request headerValueForName:@"X-Request-ID"], @"request-42");
    XCTAssertEqualObjects([request headerValueForName:@"Missing"], @"");
}

- (void)testParsesCookiesWithoutDecodingTheirValues {
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET"
                                                      path:@"/"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{
        @"Cookie": @"theme=dark; oauth_state=a%2Fb; quoted=\"value\""
    }
                                                      body:[NSData data]];

    XCTAssertEqualObjects(request.cookies[@"theme"], @"dark");
    XCTAssertEqualObjects(request.cookies[@"oauth_state"], @"a%2Fb");
    XCTAssertEqualObjects(request.cookies[@"quoted"], @"value");
}

- (void)testCookieParserOmitsMalformedAndAmbiguousDuplicateNames {
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET"
                                                      path:@"/"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{
        @"Cookie": @"safe=one; duplicate=first; malformed; duplicate=second; bad name=x"
    }
                                                      body:[NSData data]];

    XCTAssertEqualObjects(request.cookies[@"safe"], @"one");
    XCTAssertNil(request.cookies[@"duplicate"]);
    XCTAssertNil(request.cookies[@"malformed"]);
    XCTAssertNil(request.cookies[@"bad name"]);
}

- (void)testBearerTokenRequiresExactSchemeNonemptyTokenAndNoWhitespace {
    NSArray<NSArray<NSString *> *> *cases = @[
        @[ @"Bearer abc.def-123", @"abc.def-123" ],
        @[ @"bearer abc", @"" ],
        @[ @"Bearer ", @"" ],
        @[ @"Bearer two tokens", @"" ],
        @[ @"Bearer token\nvalue", @"" ]
    ];

    for (NSArray<NSString *> *testCase in cases) {
        SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET"
                                                          path:@"/"
                                                pathParameters:@{}
                                               queryParameters:@{}
                                                       headers:@{ @"authorization": testCase[0] }
                                                          body:[NSData data]];
        NSString *expected = testCase[1];
        if (expected.length == 0) {
            XCTAssertNil(request.bearerToken);
        } else {
            XCTAssertEqualObjects(request.bearerToken, expected);
        }
    }
}

- (void)testJSONBodyHelpersRequireObjectAndExpectedValueClass {
    NSData *objectData = [@"{\"title\":\"Hello\",\"count\":2}"
        dataUsingEncoding:NSUTF8StringEncoding];
    SKRequest *objectRequest = [[SKRequest alloc] initWithMethod:@"POST"
                                                            path:@"/"
                                                  pathParameters:@{}
                                                 queryParameters:@{}
                                                         headers:@{ @"Content-Type": @"application/json" }
                                                            body:objectData];

    XCTAssertEqualObjects(objectRequest.JSONBodyObject[@"title"], @"Hello");
    XCTAssertEqualObjects([objectRequest JSONBodyValueForKey:@"title"
                                              expectedClass:[NSString class]], @"Hello");
    XCTAssertEqualObjects([objectRequest JSONBodyValueForKey:@"count"
                                              expectedClass:[NSNumber class]], @2);
    XCTAssertNil([objectRequest JSONBodyValueForKey:@"title" expectedClass:[NSNumber class]]);
    XCTAssertNil([objectRequest JSONBodyValueForKey:@"missing" expectedClass:[NSString class]]);

    NSData *arrayData = [@"[1,2]" dataUsingEncoding:NSUTF8StringEncoding];
    SKRequest *arrayRequest = [[SKRequest alloc] initWithMethod:@"POST"
                                                           path:@"/"
                                                 pathParameters:@{}
                                                queryParameters:@{}
                                                        headers:@{ @"Content-Type": @"application/json" }
                                                           body:arrayData];
    XCTAssertNil(arrayRequest.JSONBodyObject);
    XCTAssertNil([arrayRequest JSONBodyValueForKey:@"title" expectedClass:[NSString class]]);
}

- (void)testDecodesMappedNestedTypedContentFromRequestJSON {
    NSString *JSON = @"{\"display_name\":\"Stephen\","
                      @"\"created_at\":\"2026-09-10T12:30:15.125Z\","
                      @"\"address\":{\"street\":\"Main\",\"postal_code\":\"10110\"},"
                      @"\"tags\":[\"objc\",\"web\"],"
                      @"\"children\":[{\"name\":\"One\"},{\"name\":\"Two\"}],"
                      @"\"score\":42.5,\"active\":true}";
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"POST"
                                                      path:@"/users"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{ @"content-type": @"application/json" }
                                                      body:[JSON dataUsingEncoding:NSUTF8StringEncoding]];

    NSError *error = nil;
    SKTestCreateUserContent *content =
        [request decodeJSONBodyAsClass:[SKTestCreateUserContent class] error:&error];

    XCTAssertNil(error);
    XCTAssertEqualObjects(content.displayName, @"Stephen");
    XCTAssertNotNil(content.createdAt);
    XCTAssertEqualObjects(content.address.street, @"Main");
    XCTAssertEqualObjects(content.address.postalCode, @"10110");
    XCTAssertEqualObjects(content.tags, (@[ @"objc", @"web" ]));
    XCTAssertEqualObjects(content.children[1].name, @"Two");
    XCTAssertEqualObjects(content.score, @42.5);
    XCTAssertEqualObjects(content.active, @YES);
}

- (void)testContentDecoderRejectsUnknownMissingAndIncorrectFieldsWithPaths {
    NSDictionary *validObject = @{
        @"display_name": @"Stephen",
        @"created_at": @"2026-09-10T12:30:15Z",
        @"address": @{ @"street": @"Main", @"postal_code": @"10110" },
        @"tags": @[ @"objc" ],
        @"children": @[ @{ @"name": @"One" } ],
        @"score": @42,
        @"active": @YES
    };
    SKContentDecoder *decoder = [[SKContentDecoder alloc] init];

    NSMutableDictionary *unknown = [validObject mutableCopy];
    unknown[@"administrator"] = @YES;
    NSError *error = nil;
    XCTAssertNil([decoder decodeObjectOfClass:[SKTestCreateUserContent class]
                               fromJSONObject:unknown
                                        error:&error]);
    XCTAssertEqual(error.code, SKContentErrorUnknownField);
    XCTAssertEqualObjects(error.userInfo[SKContentErrorPathKey], @"$.administrator");

    NSMutableDictionary *missing = [validObject mutableCopy];
    [missing removeObjectForKey:@"display_name"];
    error = nil;
    XCTAssertNil([decoder decodeObjectOfClass:[SKTestCreateUserContent class]
                               fromJSONObject:missing
                                        error:&error]);
    XCTAssertEqual(error.code, SKContentErrorMissingRequiredField);
    XCTAssertEqualObjects(error.userInfo[SKContentErrorPathKey], @"$.display_name");

    NSMutableDictionary *incorrect = [validObject mutableCopy];
    incorrect[@"address"] = @{ @"street": @"Main", @"postal_code": @42 };
    error = nil;
    XCTAssertNil([decoder decodeObjectOfClass:[SKTestCreateUserContent class]
                               fromJSONObject:incorrect
                                        error:&error]);
    XCTAssertEqual(error.code, SKContentErrorTypeMismatch);
    XCTAssertEqualObjects(error.userInfo[SKContentErrorPathKey], @"$.address.postal_code");
}

- (void)testContentDecoderRejectsInvalidDatesBooleanNumberConfusionAndLimits {
    NSMutableDictionary *object = [@{
        @"display_name": @"Stephen",
        @"created_at": @"not-a-date",
        @"address": @{ @"street": @"Main", @"postal_code": @"10110" },
        @"tags": @[ @"objc", @"web" ],
        @"children": @[ @{ @"name": @"One" } ],
        @"score": @42,
        @"active": @YES
    } mutableCopy];
    SKContentDecoder *decoder = [[SKContentDecoder alloc] init];

    NSError *error = nil;
    XCTAssertNil([decoder decodeObjectOfClass:[SKTestCreateUserContent class]
                               fromJSONObject:object
                                        error:&error]);
    XCTAssertEqual(error.code, SKContentErrorInvalidDate);

    object[@"created_at"] = @"2026-09-10T12:30:15Z";
    object[@"score"] = @YES;
    error = nil;
    XCTAssertNil([decoder decodeObjectOfClass:[SKTestCreateUserContent class]
                               fromJSONObject:object
                                        error:&error]);
    XCTAssertEqual(error.code, SKContentErrorTypeMismatch);

    object[@"score"] = @42;
    decoder.maximumArrayElements = 1;
    error = nil;
    XCTAssertNil([decoder decodeObjectOfClass:[SKTestCreateUserContent class]
                               fromJSONObject:object
                                        error:&error]);
    XCTAssertEqual(error.code, SKContentErrorLimitExceeded);
    XCTAssertEqualObjects(error.userInfo[SKContentErrorPathKey], @"$.tags");
}

- (void)testRequestContentDecodingWrapsMalformedJSONError {
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"POST"
                                                      path:@"/users"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{ @"Content-Type": @"application/json" }
                                                      body:[@"{" dataUsingEncoding:NSUTF8StringEncoding]];
    NSError *error = nil;
    XCTAssertNil([request decodeJSONBodyAsClass:[SKTestCreateUserContent class] error:&error]);
    XCTAssertEqualObjects(error.domain, SKContentErrorDomain);
    XCTAssertEqual(error.code, SKContentErrorMalformedJSON);
    XCTAssertNotNil(error.userInfo[NSUnderlyingErrorKey]);
}

- (void)testRequestTracksDeadlineExpiration {
    SKRequest *expired = [[SKRequest alloc] initWithMethod:@"GET"
                                                      path:@"/"
                                            pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:@{}
                                                      body:[NSData data]
                                                  deadline:[NSDate dateWithTimeIntervalSinceNow:-1.0]];
    SKRequest *active = [[SKRequest alloc] initWithMethod:@"GET"
                                                     path:@"/"
                                           pathParameters:@{}
                                          queryParameters:@{}
                                                  headers:@{}
                                                     body:[NSData data]
                                                 deadline:[NSDate dateWithTimeIntervalSinceNow:60.0]];

    XCTAssertTrue(expired.isExpired);
    XCTAssertFalse(active.isExpired);
}

- (void)testStreamingRequestExposesMetadataButRejectsBodyAccessAndJSONParsing {
    SKRequest *request = [[SKRequest alloc] initStreamingWithMethod:@"POST"
        path:@"/upload" pathParameters:@{} queryParameters:@{}
        headers:@{ @"Content-Type": @"application/octet-stream", @"Content-Length": @"42" }
        host:@"localhost" remoteAddress:@"127.0.0.1" clientAddress:@"127.0.0.1"
        scheme:@"http" declaredBodyLength:42 deadline:[NSDate distantFuture]];
    XCTAssertEqual(request.bodyMode, SKRequestBodyModeStreaming);
    XCTAssertEqual(request.declaredBodyLength, 42ULL);
    XCTAssertNil(request.jsonBody);
    XCTAssertNil(request.jsonBodyError);
    XCTAssertFalse(request.isCancelled);
    XCTAssertThrowsSpecificNamed((void)request.body, NSException, NSInternalInconsistencyException);
}

@end
