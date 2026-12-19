#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#include <string.h>

@interface SKMiddlewareTests : XCTestCase
@end

typedef SKResponse * _Nonnull (^SKTestMiddlewareDownstream)(SKRequest *request);

static SKResponse *SKRunMiddleware(id<SKMiddleware> middleware,
                                   SKRequest *request,
                                   SKTestMiddlewareDownstream downstream) {
    __block SKResponse *response = nil;
    [middleware interceptRequest:request
                       nextAsync:^(SKRequest *nextRequest, SKRouteCompletion completion) {
        completion(downstream(nextRequest));
    } completion:^(SKResponse *candidate) {
        response = candidate;
    }];
    return response;
}

@implementation SKMiddlewareTests

- (void)testBuiltInHeaderMiddlewareExplicitlySupportsStreamingAdmission {
    SKRateLimitMiddleware *limiter =
        [[SKRateLimitMiddleware alloc] initWithMaxRequests:1 perTimeInterval:1.0];
    SKCookieSessionMiddleware *sessions = [[SKCookieSessionMiddleware alloc]
                                            initWithSecret:[NSMutableData dataWithLength:32]];
    SKOriginPolicy *originPolicy =
        [SKOriginPolicy policyWithAllowedOrigins:[NSSet setWithObject:@"https://app.example.com"]];
    SKOriginPolicyMiddleware *origins =
        [[SKOriginPolicyMiddleware alloc] initWithOriginPolicy:originPolicy];
    SKCSRFMiddleware *csrf = [[SKCSRFMiddleware alloc] init];
    XCTAssertTrue([limiter supportsStreamingRequestBodies]);
    XCTAssertTrue([sessions supportsStreamingRequestBodies]);
    XCTAssertTrue([origins supportsStreamingRequestBodies]);
    XCTAssertTrue([csrf supportsStreamingRequestBodies]);
}

- (void)testRateLimiterReturns429WhenWindowIsExhausted {
    SKRateLimitMiddleware *limiter =
        [[SKRateLimitMiddleware alloc] initWithMaxRequests:2 perTimeInterval:60.0];
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET"
                                                      path:@"/limited"
                                            pathParameters:@{}];
    __block NSUInteger passedThrough = 0;
    SKTestMiddlewareDownstream next = ^SKResponse *(SKRequest *currentRequest) {
        passedThrough += 1;
        return [SKResponse text:@"ok"];
    };

    XCTAssertEqual(SKRunMiddleware(limiter, request, next).statusCode, 200);
    XCTAssertEqual(SKRunMiddleware(limiter, request, next).statusCode, 200);
    SKResponse *limited = SKRunMiddleware(limiter, request, next);

    XCTAssertEqual(limited.statusCode, 429);
    XCTAssertEqualObjects(limited.headers[@"Retry-After"], @"60");
    XCTAssertEqual(passedThrough, (NSUInteger)2);
}

- (void)testRateLimiterRejectsInvalidConfiguration {
    XCTAssertThrowsSpecificNamed([[SKRateLimitMiddleware alloc] initWithMaxRequests:0
                                                                  perTimeInterval:1.0],
                                 NSException,
                                 NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[SKRateLimitMiddleware alloc] initWithMaxRequests:1
                                                                  perTimeInterval:0],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testCookieSessionRoundTripsEncryptedValues {
    NSMutableData *secret = [NSMutableData dataWithLength:32];
    memset(secret.mutableBytes, 0x5a, secret.length);
    SKCookieSessionMiddleware *sessions =
        [[SKCookieSessionMiddleware alloc] initWithSecret:secret];
    SKRequest *first = [[SKRequest alloc] initWithMethod:@"GET"
                                                    path:@"/oauth/start"
                                          pathParameters:@{}];
    SKResponse *firstResponse = SKRunMiddleware(sessions, first, ^SKResponse *(SKRequest *request) {
        request.session[@"oauth_state"] = @"state-123";
        request.session[@"user_id"] = @42;
        return [SKResponse text:@"redirect"];
    });

    NSString *setCookie = firstResponse.setCookieHeaderValues.firstObject;
    XCTAssertNotNil(setCookie);
    XCTAssertTrue([setCookie containsString:@"; Secure; HttpOnly; SameSite=Strict"]);
    XCTAssertFalse([setCookie containsString:@"state-123"]);
    NSString *cookiePair = [setCookie componentsSeparatedByString:@";"].firstObject;

    SKRequest *second = [[SKRequest alloc] initWithMethod:@"GET"
                                                     path:@"/oauth/callback"
                                           pathParameters:@{}
                                          queryParameters:@{}
                                                  headers:@{ @"Cookie": cookiePair }
                                                     body:[NSData data]];
    __block BOOL readSession = NO;
    SKResponse *secondResponse = SKRunMiddleware(sessions, second, ^SKResponse *(SKRequest *request) {
        readSession = [request.session[@"oauth_state"] isEqual:@"state-123"] &&
                      [request.session[@"user_id"] isEqual:@42];
        return [SKResponse text:@"ok"];
    });

    XCTAssertTrue(readSession);
    XCTAssertEqual(secondResponse.setCookieHeaderValues.count, (NSUInteger)0);
}

- (void)testCookieSessionRejectsTamperingAndExpiresTheCookie {
    NSMutableData *secret = [NSMutableData dataWithLength:32];
    memset(secret.mutableBytes, 0x6b, secret.length);
    SKCookieSessionMiddleware *sessions =
        [[SKCookieSessionMiddleware alloc] initWithSecret:secret];
    SKRequest *first = [[SKRequest alloc] initWithMethod:@"GET" path:@"/" pathParameters:@{}];
    SKResponse *created = SKRunMiddleware(sessions, first, ^SKResponse *(SKRequest *request) {
        request.session[@"trusted"] = @YES;
        return [SKResponse text:@"ok"];
    });
    NSString *pair = [created.setCookieHeaderValues.firstObject
                      componentsSeparatedByString:@";"].firstObject;
    NSMutableString *tampered = [pair mutableCopy];
    unichar finalCharacter = [tampered characterAtIndex:tampered.length - 1];
    [tampered replaceCharactersInRange:NSMakeRange(tampered.length - 1, 1)
                            withString:finalCharacter == 'A' ? @"B" : @"A"];

    SKRequest *second = [[SKRequest alloc] initWithMethod:@"GET"
                                                     path:@"/"
                                           pathParameters:@{}
                                          queryParameters:@{}
                                                  headers:@{ @"Cookie": tampered }
                                                     body:[NSData data]];
    __block id untrustedValue = @"not-called";
    SKResponse *result = SKRunMiddleware(sessions, second, ^SKResponse *(SKRequest *request) {
        untrustedValue = request.session[@"trusted"];
        return [SKResponse text:@"ok"];
    });

    XCTAssertNil(untrustedValue);
    XCTAssertTrue([result.setCookieHeaderValues.firstObject containsString:@"Max-Age=0"]);
}

- (void)testCookieSessionCanBeInvalidatedAndLaxMustBeExplicit {
    NSMutableData *secret = [NSMutableData dataWithLength:32];
    memset(secret.mutableBytes, 0x7c, secret.length);
    SKCookieSessionMiddleware *sessions =
        [[SKCookieSessionMiddleware alloc] initWithSecret:secret];
    sessions.sameSitePolicy = SKCookieSameSitePolicyLax;
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"POST" path:@"/logout" pathParameters:@{}];
    SKResponse *response = SKRunMiddleware(sessions, request, ^SKResponse *(SKRequest *current) {
        [current.session invalidate];
        return [SKResponse text:@"ok"];
    });

    NSString *header = response.setCookieHeaderValues.firstObject;
    XCTAssertTrue([header containsString:@"Max-Age=0"]);
    XCTAssertTrue([header hasSuffix:@"; Secure; HttpOnly; SameSite=Lax"]);
}

- (void)testCookieSessionRejectsWeakSecretsAndOversizedValues {
    XCTAssertThrowsSpecificNamed([[SKCookieSessionMiddleware alloc]
                                  initWithSecret:[NSMutableData dataWithLength:31]],
                                 NSException,
                                 NSInvalidArgumentException);

    SKCookieSessionMiddleware *sessions = [[SKCookieSessionMiddleware alloc]
                                            initWithSecret:[NSMutableData dataWithLength:32]];
    sessions.maximumPayloadSize = 64;
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET" path:@"/" pathParameters:@{}];
    SKResponse *response = SKRunMiddleware(sessions, request, ^SKResponse *(SKRequest *current) {
        current.session[@"large"] = [@"x" stringByPaddingToLength:100
                                                       withString:@"x"
                                                  startingAtIndex:0];
        return [SKResponse text:@"ok"];
    });
    XCTAssertEqual(response.statusCode, 500);
    XCTAssertEqual(response.setCookieHeaderValues.count, (NSUInteger)0);
}

- (void)testOriginPolicyMiddlewareProtectsUnsafeMethods {
    SKOriginPolicy *policy =
        [SKOriginPolicy policyWithAllowedOrigins:[NSSet setWithObject:@"https://admin.example.com"]];
    SKOriginPolicyMiddleware *middleware = [[SKOriginPolicyMiddleware alloc] initWithOriginPolicy:policy];
    __block NSUInteger passedThrough = 0;
    SKTestMiddlewareDownstream next = ^SKResponse *(SKRequest *request) {
        (void)request;
        passedThrough += 1;
        return [SKResponse text:@"ok"];
    };

    SKRequest *safe = [[SKRequest alloc] initWithMethod:@"GET"
                                                   path:@"/settings"
                                         pathParameters:@{}];
    XCTAssertEqual(SKRunMiddleware(middleware, safe, next).statusCode, 200);

    SKRequest *sameOrigin = [[SKRequest alloc] initWithMethod:@"POST"
                                                         path:@"/settings"
                                               pathParameters:@{}
                                              queryParameters:@{}
                                                      headers:@{ @"Origin": @"https://app.example.com" }
                                                         host:@"app.example.com"
                                                remoteAddress:@"127.0.0.1"
                                                clientAddress:@"127.0.0.1"
                                                       scheme:@"https"
                                                         body:[NSData data]
                                                     deadline:[NSDate distantFuture]];
    XCTAssertEqual(SKRunMiddleware(middleware, sameOrigin, next).statusCode, 200);

    SKRequest *refererAllowed = [[SKRequest alloc] initWithMethod:@"POST"
                                                             path:@"/settings"
                                                   pathParameters:@{}
                                                  queryParameters:@{}
                                                          headers:@{ @"Referer": @"https://admin.example.com/form" }
                                                             host:@"app.example.com"
                                                    remoteAddress:@"127.0.0.1"
                                                    clientAddress:@"127.0.0.1"
                                                           scheme:@"https"
                                                             body:[NSData data]
                                                         deadline:[NSDate distantFuture]];
    XCTAssertEqual(SKRunMiddleware(middleware, refererAllowed, next).statusCode, 200);

    SKRequest *crossSite = [[SKRequest alloc] initWithMethod:@"POST"
                                                        path:@"/settings"
                                              pathParameters:@{}
                                             queryParameters:@{}
                                                     headers:@{ @"Origin": @"https://evil.example" }
                                                        host:@"app.example.com"
                                               remoteAddress:@"127.0.0.1"
                                               clientAddress:@"127.0.0.1"
                                                      scheme:@"https"
                                                        body:[NSData data]
                                                    deadline:[NSDate distantFuture]];
    XCTAssertEqual(SKRunMiddleware(middleware, crossSite, next).statusCode, 403);
    XCTAssertEqual(passedThrough, (NSUInteger)3);
}

- (void)testCSRFMiddlewareIssuesAndRequiresDoubleSubmitToken {
    SKCSRFMiddleware *middleware = [[SKCSRFMiddleware alloc] init];
    SKRequest *initial = [[SKRequest alloc] initWithMethod:@"GET" path:@"/form" pathParameters:@{}];
    SKResponse *form = SKRunMiddleware(middleware, initial, ^SKResponse *(SKRequest *request) {
        (void)request;
        return [SKResponse text:@"form"];
    });
    NSString *setCookie = form.setCookieHeaderValues.firstObject;
    XCTAssertNotNil(setCookie);
    XCTAssertTrue([setCookie hasPrefix:@"__Host-serverkit_csrf="]);
    XCTAssertTrue([setCookie containsString:@"; Secure; SameSite=Strict"]);
    XCTAssertFalse([setCookie containsString:@"HttpOnly"]);
    NSString *cookiePair = [setCookie componentsSeparatedByString:@";"].firstObject;
    NSString *token = [[cookiePair componentsSeparatedByString:@"="] lastObject];

    SKRequest *missingHeader = [[SKRequest alloc] initWithMethod:@"POST"
                                                            path:@"/form"
                                                  pathParameters:@{}
                                                 queryParameters:@{}
                                                         headers:@{ @"Cookie": cookiePair }
                                                            body:[NSData data]];
    XCTAssertEqual(SKRunMiddleware(middleware, missingHeader, ^SKResponse *(SKRequest *request) {
        (void)request;
        return [SKResponse text:@"ok"];
    }).statusCode, 403);

    SKRequest *valid = [[SKRequest alloc] initWithMethod:@"POST"
                                                    path:@"/form"
                                          pathParameters:@{}
                                         queryParameters:@{}
                                                 headers:@{
        @"Cookie": cookiePair,
        @"X-CSRF-Token": token
    } body:[NSData data]];
    SKResponse *accepted = SKRunMiddleware(middleware, valid, ^SKResponse *(SKRequest *request) {
        (void)request;
        return [SKResponse text:@"ok"];
    });
    XCTAssertEqual(accepted.statusCode, 200);
    XCTAssertEqual(accepted.setCookieHeaderValues.count, (NSUInteger)0);
}

@end
