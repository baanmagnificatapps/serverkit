#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

@interface SKHTTPTestResult : NSObject
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, copy) NSString *body;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@end

@implementation SKHTTPTestResult
@end

@interface SKRecordingMiddleware : NSObject <SKMiddleware>
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic, copy) NSString *beforeEvent;
@property (nonatomic, copy, nullable) NSString *afterEvent;

- (instancetype)initWithEvents:(NSMutableArray<NSString *> *)events
                    beforeEvent:(NSString *)beforeEvent
                     afterEvent:(nullable NSString *)afterEvent;
@end

@implementation SKRecordingMiddleware

- (instancetype)initWithEvents:(NSMutableArray<NSString *> *)events
                    beforeEvent:(NSString *)beforeEvent
                     afterEvent:(NSString *)afterEvent {
    self = [super init];
    if (self) {
        _events = events;
        _beforeEvent = [beforeEvent copy];
        _afterEvent = [afterEvent copy];
    }
    return self;
}

- (void)interceptRequest:(SKRequest *)request nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    [self.events addObject:self.beforeEvent];
    next(request, ^(SKResponse *response) {
        if (self.afterEvent != nil) [self.events addObject:self.afterEvent];
        completion(response);
    });
}

@end

@interface SKStreamingTestReceiver : NSObject <SKUploadReceiver>
@property (nonatomic, strong) NSMutableData *data;
@property (atomic, assign) NSUInteger chunks;
@property (atomic, assign) NSUInteger cancellations;
@property (nonatomic, assign) NSTimeInterval acknowledgementDelay;
@end

@implementation SKStreamingTestReceiver
- (instancetype)init { self = [super init]; if (self) _data = [NSMutableData data]; return self; }
- (void)receiveData:(NSData *)data completion:(SKUploadChunkCompletion)completion {
    [self.data appendData:data];
    self.chunks += 1;
    if (self.acknowledgementDelay > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(self.acknowledgementDelay * NSEC_PER_SEC)),
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ completion(nil); });
    } else completion(nil);
}
- (void)finishWithCompletion:(SKUploadFinishCompletion)completion {
    completion([SKResponse responseWithStatus:201 body:[@"stored" dataUsingEncoding:NSUTF8StringEncoding]
                                      contentType:@"text/plain; charset=utf-8"]);
}
- (void)cancelWithError:(NSError *)error { (void)error; self.cancellations += 1; }
@end

@interface SKStreamingAuthMiddleware : NSObject <SKAsyncMiddleware>
@property (atomic, assign) NSUInteger calls;
@end

@implementation SKStreamingAuthMiddleware
- (void)interceptRequest:(SKRequest *)request nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *))completion {
    self.calls += 1;
    if (![[request bearerToken] isEqualToString:@"allowed"]) {
        completion([SKResponse text:@"Unauthorized" status:401]);
        return;
    }
    next(request, ^(SKResponse *response) {
        completion([SKResponse responseWithStatus:response.statusCode body:response.body
                                      contentType:response.contentType
                                          headers:@{ @"X-Upload-Middleware": @"once" }]);
    });
}
@end

@interface SKStreamingGroupAuthMiddleware : NSObject <SKMiddleware>
@property (atomic, assign) NSUInteger calls;
@end

@implementation SKStreamingGroupAuthMiddleware
- (BOOL)supportsStreamingRequestBodies { return YES; }
- (void)interceptRequest:(SKRequest *)request nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    self.calls += 1;
    if (![[request headerValueForName:@"X-Upload-Grant"] isEqualToString:@"granted"]) {
        completion([SKResponse text:@"Forbidden" status:403]);
        return;
    }
    next(request, completion);
}
@end

@interface SKBodyDependentTestMiddleware : NSObject <SKMiddleware>
@property (atomic, assign) NSUInteger calls;
@end

@implementation SKBodyDependentTestMiddleware
- (BOOL)supportsStreamingRequestBodies { return NO; }
- (void)interceptRequest:(SKRequest *)request nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    self.calls += 1;
    next(request, completion);
}
@end

@interface SKApplicationIntegrationTests : XCTestCase
@end

@implementation SKApplicationIntegrationTests

- (void)testStreamingUploadUsesBoundedChunksAndRunsMiddlewareOnce {
    NSUInteger port = 21080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    app.configuration.maxUploadChunkBytes = 16 * 1024;
    app.configuration.maxUploadBufferedBytesPerRequest = 128 * 1024;
    app.configuration.maxAggregateUploadBufferedBytes = 256 * 1024;
    app.configuration.maxStreamingRequestBodyBytes = 1024 * 1024;
    SKStreamingAuthMiddleware *auth = [[SKStreamingAuthMiddleware alloc] init];
    [app useMiddleware:auth];
    SKStreamingTestReceiver *receiver = [[SKStreamingTestReceiver alloc] init];
    receiver.acknowledgementDelay = 0.001;
    __block SKRequestBodyMode observedMode = SKRequestBodyModeBuffered;
    __block unsigned long long observedLength = 0;
    __block BOOL bodyAccessRaised = NO;
    [app post:@"/upload/:kind" streamHandler:^(SKRequest *request,
                                                SKStreamingRouteAdmissionCompletion admit) {
        observedMode = request.bodyMode;
        observedLength = request.declaredBodyLength;
        @try { (void)request.body; } @catch (__unused NSException *exception) { bodyAccessRaised = YES; }
        admit(nil, receiver, 512 * 1024);
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    [self waitForApplication:app];

    NSMutableData *body = [NSMutableData dataWithLength:300 * 1024];
    memset(body.mutableBytes, 0x5a, body.length);
    SKHTTPTestResult *result = [self requestWithMethod:@"POST" port:port path:@"/upload/photo"
                                                  body:body headers:@{ @"Content-Type": @"application/octet-stream",
                                                                      @"Authorization": @"Bearer allowed" }];
    XCTAssertEqual(result.statusCode, 201);
    XCTAssertEqualObjects(result.body, @"stored");
    XCTAssertEqualObjects(result.headers[@"X-Upload-Middleware"], @"once");
    XCTAssertEqual(auth.calls, (NSUInteger)1);
    XCTAssertEqual(observedMode, SKRequestBodyModeStreaming);
    XCTAssertEqual(observedLength, (unsigned long long)body.length);
    XCTAssertTrue(bodyAccessRaised);
    XCTAssertEqualObjects(receiver.data, body);
    XCTAssertGreaterThan(receiver.chunks, (NSUInteger)1);
    XCTAssertEqual(receiver.cancellations, (NSUInteger)0);
    [app stop];
}

- (void)testStreamingUploadRejectsUnauthorizedAndOverLimitBeforeDelivery {
    NSUInteger port = 22080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    SKStreamingAuthMiddleware *auth = [[SKStreamingAuthMiddleware alloc] init];
    [app useMiddleware:auth];
    __block NSUInteger admissions = 0;
    SKStreamingTestReceiver *receiver = [[SKStreamingTestReceiver alloc] init];
    [app put:@"/upload" streamHandler:^(SKRequest *request,
                                         SKStreamingRouteAdmissionCompletion admit) {
        (void)request;
        admissions += 1;
        admit(nil, receiver, 3);
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    [self waitForApplication:app];

    NSData *body = [@"four" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *unauthorized = [self requestWithMethod:@"PUT" port:port path:@"/upload" body:body
        headers:@{ @"Content-Type": @"application/octet-stream" }];
    XCTAssertEqual(unauthorized.statusCode, 401);
    XCTAssertEqual(admissions, (NSUInteger)0);
    XCTAssertEqual(receiver.data.length, (NSUInteger)0);

    SKHTTPTestResult *oversized = [self requestWithMethod:@"PUT" port:port path:@"/upload" body:body
        headers:@{ @"Content-Type": @"application/octet-stream", @"Authorization": @"Bearer allowed" }];
    XCTAssertEqual(oversized.statusCode, 413);
    XCTAssertEqual(admissions, (NSUInteger)1);
    XCTAssertEqual(receiver.data.length, (NSUInteger)0);
    XCTAssertEqual(receiver.cancellations, (NSUInteger)1);
    [app stop];
}

- (void)testStreamingGroupMiddlewareProtectsMoreSpecificRoute {
    NSUInteger port = 23080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    SKStreamingGroupAuthMiddleware *groupAuth = [[SKStreamingGroupAuthMiddleware alloc] init];
    __block NSUInteger protectedAdmissions = 0;
    __block NSUInteger shadowAdmissions = 0;
    SKStreamingTestReceiver *receiver = [[SKStreamingTestReceiver alloc] init];
    [app post:@"/account/upload/:kind" streamHandler:^(SKRequest *request,
                                                         SKStreamingRouteAdmissionCompletion admit) {
        (void)request;
        shadowAdmissions += 1;
        admit(nil, receiver, 1024);
    }];
    [app registerRoutesWithPrefix:@"/account" middleware:@[ groupAuth ]
                           routes:^(SKRouteGroup *routes) {
        [routes post:@"/upload/photo" streamHandler:^(SKRequest *request,
                                                       SKStreamingRouteAdmissionCompletion admit) {
            (void)request;
            protectedAdmissions += 1;
            admit(nil, receiver, 1024);
        }];
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    [self waitForApplication:app];

    NSData *body = [@"photo" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *denied = [self requestWithMethod:@"POST" port:port path:@"/account/upload/photo"
                                                   body:body headers:@{ @"Content-Type": @"application/octet-stream" }];
    XCTAssertEqual(denied.statusCode, 403);
    XCTAssertEqual(protectedAdmissions, (NSUInteger)0);
    XCTAssertEqual(shadowAdmissions, (NSUInteger)0);

    SKHTTPTestResult *accepted = [self requestWithMethod:@"POST" port:port path:@"/account/upload/photo"
                                                     body:body headers:@{ @"Content-Type": @"application/octet-stream",
                                                                          @"X-Upload-Grant": @"granted" }];
    XCTAssertEqual(accepted.statusCode, 201);
    XCTAssertEqual(groupAuth.calls, (NSUInteger)2);
    XCTAssertEqual(protectedAdmissions, (NSUInteger)1);
    XCTAssertEqual(shadowAdmissions, (NSUInteger)0);
    [app stop];
}

- (void)testStreamingRouteRejectsBodyDependentMiddlewareAndWrongMediaTypeBeforeAdmission {
    NSUInteger port = 24080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    SKBodyDependentTestMiddleware *bodyMiddleware = [[SKBodyDependentTestMiddleware alloc] init];
    [app useMiddleware:bodyMiddleware];
    __block NSUInteger admissions = 0;
    SKStreamingTestReceiver *receiver = [[SKStreamingTestReceiver alloc] init];
    [app post:@"/upload" streamHandler:^(SKRequest *request,
                                          SKStreamingRouteAdmissionCompletion admit) {
        (void)request;
        admissions += 1;
        admit(nil, receiver, 1024);
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    [self waitForApplication:app];

    NSData *body = [@"data" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *wrongType = [self requestWithMethod:@"POST" port:port path:@"/upload"
                                                      body:body headers:@{ @"Content-Type": @"application/json" }];
    XCTAssertEqual(wrongType.statusCode, 415);
    SKHTTPTestResult *incompatible = [self requestWithMethod:@"POST" port:port path:@"/upload"
                                                         body:body headers:@{ @"Content-Type": @"application/octet-stream" }];
    XCTAssertEqual(incompatible.statusCode, 500);
    XCTAssertEqual(bodyMiddleware.calls, (NSUInteger)0);
    XCTAssertEqual(admissions, (NSUInteger)0);
    XCTAssertEqual(receiver.data.length, (NSUInteger)0);

    SKHTTPTestResult *unknown = [self requestWithMethod:@"POST" port:port path:@"/unknown"
                                                    body:body headers:@{ @"Content-Type": @"application/octet-stream" }];
    XCTAssertEqual(unknown.statusCode, 404);
    [app stop];
}

- (SKHTTPTestResult *)requestWithMethod:(NSString *)method
                                   port:(NSUInteger)port
                                   path:(NSString *)path
                                   body:(NSData *)body
                                headers:(NSDictionary<NSString *, NSString *> *)headers {
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%lu%@",
                                       (unsigned long)port, path]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    request.HTTPBody = body;
    for (NSString *field in headers) {
        [request setValue:headers[field] forHTTPHeaderField:field];
    }

    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *responseData = nil;
    __block NSHTTPURLResponse *httpResponse = nil;
#ifdef __linux__
    // Tests supply their own headers. GNUstep's shared cookie store requires gdnc.
    request.HTTPShouldHandleCookies = NO;
    request.timeoutInterval = 4;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        NSURLResponse *response = nil;
        responseData = [NSURLConnection sendSynchronousRequest:request returningResponse:&response error:NULL];
        httpResponse = (NSHTTPURLResponse *)response;
        dispatch_semaphore_signal(semaphore);
    });
#else
    NSURLSessionDataTask *task =
        [[NSURLSession sharedSession] dataTaskWithRequest:request
                                        completionHandler:^(NSData *data,
                                                            NSURLResponse *response,
                                                            NSError *error) {
        responseData = data;
        httpResponse = (NSHTTPURLResponse *)response;
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];
#endif

    long waitResult = dispatch_semaphore_wait(semaphore,
                                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)));
    XCTAssertEqual(waitResult, 0L);

    SKHTTPTestResult *result = [[SKHTTPTestResult alloc] init];
    result.statusCode = httpResponse.statusCode;
    result.headers = httpResponse.allHeaderFields;
    result.body = [[NSString alloc] initWithData:responseData ?: [NSData data]
                                        encoding:NSUTF8StringEncoding] ?: @"";
    return result;
}

- (void)waitForApplication:(SKApplication *)app {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
    while (!app.isRunning && [deadline timeIntervalSinceNow] > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }
    XCTAssertTrue(app.isRunning);
}

- (void)testCompletedSessionAndUploadReleaseRequestSnapshotsBeforeShutdown {
    NSUInteger port = 18080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    NSMutableData *key = [NSMutableData dataWithLength:32];
    arc4random_buf(key.mutableBytes, key.length);
    SKCookieSessionMiddleware *sessions = [[SKCookieSessionMiddleware alloc] initWithSecret:key];
    __block __weak SKRequest *uploadRequest;
    __block __weak SKRequest *sessionRequest;
    [app get:@"/session" middleware:@[sessions] asyncHandler:^(SKRequest *request, SKRouteCompletion done) {
        sessionRequest = request;
        request.session[@"owner"] = @"one";
        done([SKResponse text:@"ok"]);
    }];
    [app post:@"/upload" streamHandler:^(SKRequest *request, SKStreamingRouteAdmissionCompletion admit) {
        uploadRequest = request;
        admit(nil, [SKStreamingTestReceiver new], 4096);
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];
    @try {
        SKHTTPTestResult *get = [self requestWithMethod:@"GET" port:port path:@"/session" body:nil headers:@{}];
        XCTAssertEqual(get.statusCode, 200);
        NSData *body = [@"data" dataUsingEncoding:NSUTF8StringEncoding];
        SKHTTPTestResult *post = [self requestWithMethod:@"POST" port:port path:@"/upload" body:body
                                                headers:@{@"Content-Type": @"application/octet-stream"}];
        XCTAssertEqual(post.statusCode, 201);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
        while (deadline.timeIntervalSinceNow > 0) {
            @autoreleasepool {
                if (!uploadRequest && !sessionRequest) break;
            }
            [NSThread sleepForTimeInterval:.01];
        }
        XCTAssertNil(sessionRequest);
        XCTAssertNil(uploadRequest);
    } @finally {
        [app stop];
    }
}

- (void)testRetainedRequestFieldsAfterShutdown {
    NSUInteger port = 18080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    app.configuration.rejectMalformedJSONRequests = NO;
    __block SKRequest *saved = nil;
    [app post:@"/save/:id" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        saved = request;
        completion([SKResponse text:@"ok"]);
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];
    NSData *body = [@"{\"ok\":1}" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *result = [self requestWithMethod:@"POST" port:port
        path:@"/save/abc?q=first&q=a+b%21" body:body
        headers:@{@"Content-Type": @"application/json", @"Cookie": @"item=one", @"X-Test": @"retained"}];
    [app stop];
    XCTAssertEqual(result.statusCode, 200);
    XCTAssertNotNil(saved);
    dispatch_apply(16, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
        @autoreleasepool {
            XCTAssertEqualObjects(saved.pathParameters[@"id"], @"abc");
            XCTAssertEqualObjects(saved.queryParameters[@"q"], @"a b!");
            XCTAssertEqualObjects(saved.cookies[@"item"], @"one");
            XCTAssertEqualObjects(saved.jsonBody[@"ok"], @1);
            XCTAssertEqualObjects([saved headerValueForName:@"x-test"], @"retained");
            XCTAssertEqualObjects(saved.headers[@"Content-Type"], @"application/json");
            XCTAssertTrue([saved.headers.allKeys containsObject:@"Cookie"]);
        }
    });
}

- (void)testHTTPPipelineSupportsMiddlewareQueryJSONAndErrors {
    NSUInteger port = 18080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    NSMutableArray<NSString *> *events = [NSMutableArray array];

    [app useMiddleware:[[SKRecordingMiddleware alloc] initWithEvents:events
                                               beforeEvent:@"outer-before"
                                                afterEvent:@"outer-after"]];
    [app useMiddleware:[[SKRecordingMiddleware alloc] initWithEvents:events
                                               beforeEvent:@"inner-before"
                                                afterEvent:nil]];

    [app post:@"/echo/:id" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse json:@{
            @"id": request.pathParameters[@"id"] ?: @"",
            @"q": request.queryParameters[@"q"] ?: @"",
            @"json": request.jsonBody[@"name"] ?: @"",
            @"events": [events componentsJoinedByString:@","]
        }]);
    }];

    app.errorHandler = [SKErrorHandler defaultHandler];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];

    NSData *body = [@"{\"name\":\"Stephen\"}" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *result = [self requestWithMethod:@"POST"
                                                  port:port
                                                  path:@"/echo/42?q=hello+world"
                                                  body:body
                                               headers:@{ @"Content-Type": @"application/json" }];
    XCTAssertEqual(result.statusCode, 200);
    NSData *data = [result.body dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *decoded = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    XCTAssertEqualObjects(decoded[@"id"], @"42");
    XCTAssertEqualObjects(decoded[@"q"], @"hello world");
    XCTAssertEqualObjects(decoded[@"json"], @"Stephen");
    XCTAssertEqualObjects(decoded[@"events"], @"outer-before,inner-before");

    SKHTTPTestResult *missing = [self requestWithMethod:@"GET"
                                                   port:port
                                                   path:@"/missing"
                                                   body:nil
                                                headers:@{}];
    XCTAssertEqual(missing.statusCode, 404);

    [app stop];
}

- (void)testRejectsOversizedBodiesAndMalformedJSONWhenConfigured {
    NSUInteger port = 19080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    app.configuration.maxRequestBodyBytes = 4;
    app.configuration.rejectMalformedJSONRequests = YES;

    [app post:@"/small" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"ok"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];

    NSData *largeBody = [@"too large" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *large = [self requestWithMethod:@"POST"
                                                 port:port
                                                 path:@"/small"
                                                 body:largeBody
                                              headers:@{ @"Content-Type": @"text/plain" }];
    XCTAssertEqual(large.statusCode, 413);

    NSData *badJSON = [@"{" dataUsingEncoding:NSUTF8StringEncoding];
    SKHTTPTestResult *malformed = [self requestWithMethod:@"POST"
                                                     port:port
                                                     path:@"/small"
                                                     body:badJSON
                                                  headers:@{ @"Content-Type": @"application/json" }];
    XCTAssertEqual(malformed.statusCode, 400);

    [app stop];
}

- (void)testDefaultInternalServerErrorDoesNotExposeExceptionReason {
    NSUInteger port = 19580 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;

    [app get:@"/explode" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
        [NSException raise:@"SKSensitiveFailure" format:@"database password is secret"];
        completion([SKResponse text:@"unreachable"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];

    SKHTTPTestResult *result = [self requestWithMethod:@"GET"
                                                  port:port
                                                  path:@"/explode"
                                                  body:nil
                                               headers:@{}];
    XCTAssertEqual(result.statusCode, 500);
    XCTAssertEqualObjects(result.body, @"Internal Server Error");
    XCTAssertEqual([result.body rangeOfString:@"database password"].location, NSNotFound);

    [app stop];
}

- (void)testServesStaticFilesAndRejectsHiddenFiles {
    NSUInteger port = 20080 + arc4random_uniform(1000);
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"serverkit-static-%u", arc4random()]];
    NSError *error = nil;
    XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:root
                                            withIntermediateDirectories:YES
                                                             attributes:nil
                                                                  error:&error]);
    XCTAssertNil(error);

    NSString *indexPath = [root stringByAppendingPathComponent:@"index.html"];
    NSString *stylePath = [root stringByAppendingPathComponent:@"style.css"];
    NSString *hiddenPath = [root stringByAppendingPathComponent:@".secret"];
    XCTAssertTrue([@"<h1>ServerKit</h1>" writeToFile:indexPath
                                         atomically:YES
                                           encoding:NSUTF8StringEncoding
                                              error:&error]);
    XCTAssertNil(error);
    XCTAssertTrue([@"body { color: black; }" writeToFile:stylePath
                                             atomically:YES
                                               encoding:NSUTF8StringEncoding
                                                  error:&error]);
    XCTAssertNil(error);
    XCTAssertTrue([@"hidden" writeToFile:hiddenPath
                              atomically:YES
                                encoding:NSUTF8StringEncoding
                                   error:&error]);
    XCTAssertNil(error);

    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    [app serveStaticFilesFromDirectory:root atPathPrefix:@"/assets"];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];

    SKHTTPTestResult *index = [self requestWithMethod:@"GET"
                                                 port:port
                                                 path:@"/assets"
                                                 body:nil
                                              headers:@{}];
    XCTAssertEqual(index.statusCode, 200);
    XCTAssertEqualObjects(index.body, @"<h1>ServerKit</h1>");

    SKHTTPTestResult *style = [self requestWithMethod:@"GET"
                                                 port:port
                                                 path:@"/assets/style.css"
                                                 body:nil
                                              headers:@{}];
    XCTAssertEqual(style.statusCode, 200);
    XCTAssertEqualObjects(style.headers[@"Content-Type"], @"text/css; charset=utf-8");

    SKHTTPTestResult *hidden = [self requestWithMethod:@"GET"
                                                  port:port
                                                  path:@"/assets/.secret"
                                                  body:nil
                                               headers:@{}];
    XCTAssertEqual(hidden.statusCode, 404);

    [app stop];
}

- (void)testSaturatedHandlerPoolReturns503WithoutQueueGrowth {
    NSUInteger port = 21080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    app.configuration.maxConcurrentRequests = 1;
    app.configuration.requestTimeout = 0.2;
    dispatch_semaphore_t handlerStarted = dispatch_semaphore_create(0);
    dispatch_semaphore_t releaseHandler = dispatch_semaphore_create(0);

    [app get:@"/blocked" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        dispatch_semaphore_signal(handlerStarted);
        dispatch_semaphore_wait(releaseHandler, DISPATCH_TIME_FOREVER);
        completion([SKResponse text:@"finished"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:port];
    });
    [self waitForApplication:app];

    dispatch_semaphore_t firstFinished = dispatch_semaphore_create(0);
    __block SKHTTPTestResult *first = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        first = [self requestWithMethod:@"GET"
                                   port:port
                                   path:@"/blocked"
                                   body:nil
                                headers:@{}];
        dispatch_semaphore_signal(firstFinished);
    });
    XCTAssertEqual(dispatch_semaphore_wait(handlerStarted,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);
    XCTAssertEqual(dispatch_semaphore_wait(firstFinished,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);
    XCTAssertEqual(first.statusCode, 504);

    SKHTTPTestResult *saturated = [self requestWithMethod:@"GET"
                                                      port:port
                                                      path:@"/blocked"
                                                      body:nil
                                                   headers:@{}];
    XCTAssertEqual(saturated.statusCode, 503);
    XCTAssertTrue([app.executor isKindOfClass:[SKDispatchExecutor class]]);
    SKDispatchExecutor *executor = (SKDispatchExecutor *)app.executor;
    // Only the blocked handler is admitted; the rejected request queued nothing.
    XCTAssertEqual(executor.inFlightCount, (NSInteger)1);

    dispatch_semaphore_signal(releaseHandler);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (executor.inFlightCount != 0 && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }
    XCTAssertEqual(executor.inFlightCount, (NSInteger)0);
    [app stop];
}


- (void)testSingleProcessRunsSupervisorAndWorkerHooksAsWorkerZero {
    NSUInteger port = 24080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    __block NSUInteger supervisorCalls = 0;
    __block SKWorker *startedWorker = nil;
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    [app onSupervisorStart:^(SKEnvironment *environment) {
        XCTAssertNotNil(environment);
        supervisorCalls += 1;
        [order addObject:@"supervisor"];
    }];
    [app onWorkerStart:^(SKWorker *worker) {
        startedWorker = worker;
        [order addObject:@"worker"];
    }];
    __weak SKApplication *weakApp = app;
    [app get:@"/who" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        (void)request;
        SKWorker *worker = weakApp.worker;
        completion([SKResponse text:[NSString stringWithFormat:@"%lu/%lu", (unsigned long)worker.index,
                                     (unsigned long)worker.count]]);
    }];
    XCTAssertNil(app.worker);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    [self waitForApplication:app];

    SKHTTPTestResult *result = [self requestWithMethod:@"GET" port:port path:@"/who" body:nil headers:@{}];
    XCTAssertEqual(result.statusCode, 200);
    XCTAssertEqualObjects(result.body, @"0/1");
    XCTAssertEqual(supervisorCalls, (NSUInteger)1);
    XCTAssertEqualObjects(order, (@[@"supervisor", @"worker"]));
    XCTAssertEqual(startedWorker.index, (NSUInteger)0);
    XCTAssertEqual(startedWorker.count, (NSUInteger)1);
    XCTAssertTrue(startedWorker.isPrimary);
    XCTAssertEqual(startedWorker.processIdentifier, getpid());
    XCTAssertFalse(app.isSupervisor);
    [app stop];
}

- (void)testInvalidWorkerCountsAreRejectedBeforeListening {
    SKApplication *app = [SKApplication application];
    app.configuration.workerCount = 0;
    XCTAssertThrows([app listenOnPort:0]);
    XCTAssertFalse(app.isRunning);

    SKApplication *other = [SKApplication application];
    setenv("SERVERKIT_WORKERS", "two", 1);
    @try {
        XCTAssertThrows([other listenOnPort:0]);
    } @finally {
        unsetenv("SERVERKIT_WORKERS");
    }
    XCTAssertFalse(other.isRunning);
}

- (void)testWorkerHooksMustBeRegisteredBeforeStart {
    NSUInteger port = 25080 + arc4random_uniform(1000);
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    [self waitForApplication:app];
    XCTAssertThrows([app onWorkerStart:^(SKWorker *worker) { (void)worker; }]);
    XCTAssertThrows([app onSupervisorStart:^(SKEnvironment *environment) { (void)environment; }]);
    [app stop];
}

@end
