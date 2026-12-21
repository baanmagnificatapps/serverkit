#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitHTTP/SKHTTPResponse.h>

@interface SKIsolationTests : XCTestCase
@end

@implementation SKIsolationTests

- (void)testConcurrentFirstReadsOfCookiesAndJSONStayWithTheirRequest {
    NSMutableArray *requests = [NSMutableArray array];
    for (NSUInteger i = 0; i < 16; i++) {
        NSString *user = [NSString stringWithFormat:@"person-%lu", (unsigned long)i];
        NSData *body = [NSJSONSerialization dataWithJSONObject:@{@"user": user} options:0 error:NULL];
        [requests addObject:[[SKRequest alloc] initWithMethod:@"POST" path:@"/private"
            pathParameters:@{@"user": user} queryParameters:@{@"q": user}
            headers:@{@"Authorization": [@"Bearer " stringByAppendingString:user],
                      @"Cookie": [@"id=" stringByAppendingString:user], @"Content-Type": @"application/json"}
            body:body]];
    }
    // Several readers target the same still-lazy request while others advance.
    BOOL results[512] = {0};
    BOOL *slots = results;
    dispatch_apply(512, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) {
        @autoreleasepool {
            NSUInteger index = (i / 4) % requests.count;
            NSString *expected = [NSString stringWithFormat:@"person-%lu", (unsigned long)index];
            SKRequest *r = requests[index];
            slots[i] = [r.cookies[@"id"] isEqual:expected] && [r.json[@"user"] isEqual:expected] &&
                [r.bearerToken isEqual:expected] && [r.queryParameters[@"q"] isEqual:expected] &&
                [r.pathParameters[@"user"] isEqual:expected] && !r.jsonBodyError && !r.session;
        }
    });
    for (NSUInteger i = 0; i < 512; i++) XCTAssertTrue(results[i]);
}

- (void)testDerivingConcurrentCookieResponsesDoesNotChangeTemplateOrSiblings {
    SKResponse *base = [SKResponse text:@"shared"];
    SKResponse *responses[64] = {nil};
    SKResponse *__strong *slots = responses;
    dispatch_apply(64, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) {
        @autoreleasepool {
            NSString *value = [NSString stringWithFormat:@"guest-%zu", i];
            slots[i] = [base responseBySettingCookie:[SKCookie cookieWithName:@"id" value:value]];
        }
    });
    XCTAssertEqual(base.setCookieHeaderValues.count, 0u);
    for (NSUInteger i = 0; i < 64; i++) {
        NSString *cookie = [NSString stringWithFormat:@"id=guest-%lu; Path=/; Secure; HttpOnly; SameSite=Strict",
                            (unsigned long)i];
        XCTAssertEqualObjects(responses[i].setCookieHeaderValues, @[cookie]);
        XCTAssertEqualObjects(responses[i].body, base.body);
    }
}

- (void)testTransportSnapshotsMutableBodyHeaderAndCookieBeforeReuse {
    NSMutableData *body = [[@"first" dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    NSMutableString *name = [@"one" mutableCopy];
    NSMutableString *cookie = [@"id=one" mutableCopy];
    SKHTTPResponse *first = [[SKHTTPResponse alloc] initWithStatusCode:200 headers:@{@"X-User": name}
        setCookieHeaderValues:@[cookie] body:body];
    [name setString:@"two"];
    [cookie setString:@"id=two"];
    [body setLength:0];
    XCTAssertEqualObjects(first.headers[@"X-User"], @"one");
    XCTAssertEqualObjects(first.setCookieHeaderValues, @[@"id=one"]);
    XCTAssertEqualObjects(first.body, [@"first" dataUsingEncoding:NSUTF8StringEncoding]);
}

- (void)testFinishedJobsReleaseCapturesWhileQueueIsAlive {
    SKJobQueue *queue = [SKJobQueue new];
    queue.logJobs = NO;
    __weak NSObject *first;
    __weak NSObject *second;
    @autoreleasepool {
        NSObject *a = [NSObject new];
        NSObject *b = [NSObject new];
        first = a;
        second = b;
        XCTAssertTrue([queue enqueue:^{ (void)[a description]; }]);
        XCTAssertTrue([queue enqueue:^{ (void)[b description]; } maxRetryAttempts:1]);
        [queue waitUntilAllJobsAreFinished];
    }
    // NSOperationQueue signals completion before worker-side block teardown.
    // Drain each weak read so polling itself cannot pin the captured objects.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
    while (deadline.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            if (!first && !second) break;
        }
        [NSThread sleepForTimeInterval:.01];
    }
    XCTAssertNil(first);
    XCTAssertNil(second);
    XCTAssertEqual(queue.pendingJobCount, 0u);
}

- (void)testApplicationResponseSnapshotsMutableHeaderValues {
    NSMutableString *owner = [@"first" mutableCopy];
    SKResponse *first = [SKResponse html:@"one" status:200 headers:@{@"X-Owner": owner}];
    [owner setString:@"second"];
    SKResponse *second = [SKResponse html:@"two" status:200 headers:@{@"X-Owner": owner}];
    XCTAssertEqualObjects(first.headers[@"X-Owner"], @"first");
    XCTAssertEqualObjects(second.headers[@"X-Owner"], @"second");
}

- (void)testInterleavedSessionCallbacksKeepDistinctOwnersWhenCompletedInReverse {
    NSMutableData *secret = [NSMutableData dataWithLength:32];
    arc4random_buf(secret.mutableBytes, secret.length);
    SKCookieSessionMiddleware *middleware = [[SKCookieSessionMiddleware alloc] initWithSecret:secret];
    NSMutableArray *callbacks = [NSMutableArray array];
    NSMutableDictionary *cookies = [NSMutableDictionary dictionary];
    NSArray *users = @[@"first", @"second", @"third"];
    for (NSString *user in users) {
        SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET" path:@"/" pathParameters:@{}];
        [middleware interceptRequest:request nextAsync:^(SKRequest *r, SKRouteCompletion next) {
            r.session[@"name"] = user;
            [callbacks addObject:[next copy]];
        } completion:^(SKResponse *response) {
            cookies[user] = [response.setCookieHeaderValues.firstObject componentsSeparatedByString:@";"].firstObject;
        }];
    }
    for (SKRouteCompletion callback in callbacks.reverseObjectEnumerator) callback([SKResponse text:@"ok"]);
    XCTAssertEqual(cookies.count, users.count);
    for (NSString *user in users) {
        SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET" path:@"/" pathParameters:@{}
            queryParameters:@{} headers:@{@"Cookie": cookies[user]} body:NSData.data];
        __block NSString *seen;
        [middleware interceptRequest:request nextAsync:^(SKRequest *r, SKRouteCompletion next) {
            seen = r.session[@"name"];
            next([SKResponse text:@"ok"]);
        } completion:^(SKResponse *response) { XCTAssertEqual(response.setCookieHeaderValues.count, 0u); }];
        XCTAssertEqualObjects(seen, user);
    }
}
@end
