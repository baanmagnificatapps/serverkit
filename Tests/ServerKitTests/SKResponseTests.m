#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

@interface SKResponseTests : XCTestCase
@end

@implementation SKResponseTests

- (void)testTextResponse {
    SKResponse *response = [SKResponse text:@"hello"];
    XCTAssertEqual(response.statusCode, SKHTTPStatusOK);
    XCTAssertEqualObjects(response.contentType, SKHTTPContentTypeTextPlainUTF8);
    XCTAssertEqualObjects([[NSString alloc] initWithData:response.body
                                                encoding:NSUTF8StringEncoding],
                          @"hello");
}

- (void)testTextResponseWithStatus {
    SKResponse *response = [SKResponse text:@"nope" status:SKHTTPStatusNotFound];
    XCTAssertEqual(response.statusCode, SKHTTPStatusNotFound);
    XCTAssertEqualObjects([[NSString alloc] initWithData:response.body
                                                encoding:NSUTF8StringEncoding],
                          @"nope");
}

- (void)testHTMLResponse {
    SKResponse *response = [SKResponse html:@"<h1>Hello</h1>"];
    XCTAssertEqual(response.statusCode, SKHTTPStatusOK);
    XCTAssertEqualObjects(response.contentType, SKHTTPContentTypeHTMLUTF8);
    XCTAssertEqualObjects([[NSString alloc] initWithData:response.body
                                                encoding:NSUTF8StringEncoding],
                          @"<h1>Hello</h1>");
}

- (void)testHTMLResponseWithStatusAndHeaders {
    SKResponse *response = [SKResponse html:@"<p>Private</p>"
                                      status:SKHTTPStatusOK
                                     headers:@{ SKHTTPHeaderCacheControl: SKHTTPCacheControlNoStore }];
    XCTAssertEqual(response.statusCode, SKHTTPStatusOK);
    XCTAssertEqualObjects(response.contentType, SKHTTPContentTypeHTMLUTF8);
    XCTAssertEqualObjects(response.headers[SKHTTPHeaderCacheControl], SKHTTPCacheControlNoStore);
}

- (void)testJSONResponse {
    SKResponse *response = [SKResponse json:@{ @"message": @"hi" }];
    XCTAssertEqual(response.statusCode, SKHTTPStatusOK);
    XCTAssertEqualObjects(response.contentType, SKHTTPContentTypeJSONUTF8);

    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:response.body
                                                            options:0
                                                              error:NULL];
    XCTAssertEqualObjects(decoded[@"message"], @"hi");
}

- (void)testJSONResponseWithStatus {
    SKResponse *response = [SKResponse json:@{ @"error": @"bad" } status:SKHTTPStatusBadRequest];
    XCTAssertEqual(response.statusCode, SKHTTPStatusBadRequest);
}

- (void)testJSONSerializationFailureReturnsOpaqueInternalServerError {
    SKResponse *response = [SKResponse json:@{ @"date": [NSDate date] }];

    XCTAssertEqual(response.statusCode, SKHTTPStatusInternalServerError);
    XCTAssertEqualObjects([[NSString alloc] initWithData:response.body
                                                encoding:NSUTF8StringEncoding],
                          @"Internal Server Error");
}

- (void)testResponseAllowsSafeCustomHeaders {
    SKResponse *response = [SKResponse responseWithStatus:SKHTTPStatusOK
                                                     body:[NSData data]
                                              contentType:@"text/plain"
                                                  headers:@{ @"X-ServerKit": @"demo" }];
    XCTAssertEqualObjects(response.headers[@"X-ServerKit"], @"demo");
}

- (void)testCookieDefaultsUseStrictSecurityAttributes {
    SKCookie *cookie = [SKCookie cookieWithName:@"preference" value:@"compact"];
    XCTAssertEqualObjects(cookie.serializedHeaderValue,
                          @"preference=compact; Path=/; Secure; HttpOnly; SameSite=Strict");

    SKResponse *response = [[SKResponse text:@"ok"] responseBySettingCookie:cookie];
    response = [response responseBySettingCookie:[SKCookie cookieWithName:@"second" value:@"two"]];
    XCTAssertEqual(response.setCookieHeaderValues.count, (NSUInteger)2);
}

- (void)testCookieDeletionRetainsStrictSecurityAttributes {
    SKResponse *response = [[SKResponse text:@"ok"] responseByDeletingCookieNamed:@"preference"];
    NSString *header = response.setCookieHeaderValues.firstObject;
    XCTAssertTrue([header hasPrefix:@"preference=; Path=/; Max-Age=0; Expires="]);
    XCTAssertTrue([header hasSuffix:@"; Secure; HttpOnly; SameSite=Strict"]);
}

- (void)testHTTPTransportKeepsRepeatedSetCookieFieldsSeparate {
    SKHTTPResponse *response = [[SKHTTPResponse alloc]
        initWithStatusCode:SKHTTPStatusOK
        headers:@{ @"Content-Type": @"text/plain" }
        setCookieHeaderValues:@[ @"first=one", @"second=two" ]
        body:[NSData data]];
    XCTAssertEqualObjects(response.setCookieHeaderValues,
                          (@[ @"first=one", @"second=two" ]));

    XCTAssertThrowsSpecificNamed([[SKHTTPResponse alloc]
                                  initWithStatusCode:SKHTTPStatusOK
                                  headers:@{}
                                  setCookieHeaderValues:@[ @"bad\r\nInjected: yes" ]
                                  body:[NSData data]],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testCookieRejectsUnsafeValuesAndSecurityDowngrades {
    XCTAssertThrowsSpecificNamed([SKCookie cookieWithName:@"bad name" value:@"value"],
                                 NSException,
                                 NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([SKCookie cookieWithName:@"name" value:@"line\r\nbreak"],
                                 NSException,
                                 NSInvalidArgumentException);

    SKCookie *crossSite = [SKCookie cookieWithName:@"name" value:@"value"];
    crossSite.sameSitePolicy = SKCookieSameSitePolicyNone;
    crossSite.secure = NO;
    XCTAssertThrowsSpecificNamed(crossSite.serializedHeaderValue,
                                 NSException,
                                 NSInvalidArgumentException);

    SKCookie *hostCookie = [SKCookie cookieWithName:@"__Host-name" value:@"value"];
    hostCookie.domain = @"example.com";
    XCTAssertThrowsSpecificNamed(hostCookie.serializedHeaderValue,
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testResponseRejectsUnsafeHeaders {
    XCTAssertThrowsSpecificNamed([SKResponse responseWithStatus:SKHTTPStatusOK
                                                          body:[NSData data]
                                                   contentType:@"text/plain"
                                                       headers:@{ @"X-Bad": @"ok\r\nInjected: yes" }],
                                 NSException,
                                 NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([SKResponse responseWithStatus:SKHTTPStatusOK
                                                          body:[NSData data]
                                                   contentType:@"text/plain"
                                                       headers:@{ @"Content-Length": @"999" }],
                                 NSException,
                                 NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([SKResponse responseWithStatus:SKHTTPStatusOK
                                                          body:[NSData data]
                                                   contentType:@"text/plain"
                                                       headers:@{ @"Set-Cookie": @"unsafe=bypass" }],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testEmptyContentTypeAllowedOnlyForBodilessStatuses {
    SKResponse *noContent = [SKResponse responseWithStatus:204 body:[NSData data] contentType:@""];
    XCTAssertEqualObjects(noContent.contentType, @"");
    XCTAssertNoThrow([SKResponse responseWithStatus:304 body:[NSData data] contentType:@""]);
    XCTAssertThrowsSpecificNamed([SKResponse responseWithStatus:200 body:[NSData data] contentType:@""],
                                 NSException,
                                 NSInvalidArgumentException);
}

@end
