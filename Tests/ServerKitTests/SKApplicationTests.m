#import <XCTest/XCTest.h>
#import "SKPathSecurityTestCases.h"
#import "ServerKitHTTP/Parser/SKHTTPRequestParser.h"
#include <sys/stat.h>
#import <ServerKit/ServerKit.h>

@interface SKApplicationTests : XCTestCase
@end

static void SKInvokeRouteAtIndex(SKRoute *route, NSUInteger index, SKRequest *request,
                                 SKRouteCompletion completion) {
    if (index >= route.middleware.count) {
        route.asyncHandler(request, completion);
        return;
    }
    id<SKMiddleware> middleware = route.middleware[index];
    [middleware interceptRequest:request
                       nextAsync:^(SKRequest *nextRequest, SKRouteCompletion nextCompletion) {
        SKInvokeRouteAtIndex(route, index + 1, nextRequest, nextCompletion);
    } completion:completion];
}

static SKResponse *SKInvokeRouteInline(SKRoute *route, SKRequest *request) {
    __block SKResponse *response = nil;
    SKInvokeRouteAtIndex(route, 0, request, ^(SKResponse *candidate) { response = candidate; });
    return response;
}

@interface SKMockHTTPServer : NSObject <SKHTTPServer>
@property (nonatomic, assign, readwrite, getter=isRunning) BOOL running;
@property (nonatomic, assign, readwrite) NSUInteger port;
@property (nonatomic, assign) NSUInteger requestedPort;
@end

@implementation SKMockHTTPServer
- (BOOL)startOnPort:(NSUInteger)port error:(NSError **)error {
    self.requestedPort = port;
    self.port = port;
    self.running = YES;
    return YES;
}
- (void)stop {
    self.running = NO;
}
@end

@interface SKMockHTTPServerFactory : NSObject <SKHTTPServerFactory>
@property (nonatomic, strong) SKMockHTTPServer *server;
@property (nonatomic, copy) SKHTTPServerConfiguration *configuration;
@property (nonatomic, weak) id<SKHTTPServerDelegate> delegate;
@end

@implementation SKMockHTTPServerFactory
- (id<SKHTTPServer>)serverWithConfiguration:(SKHTTPServerConfiguration *)configuration
                                    delegate:(id<SKHTTPServerDelegate>)delegate {
    self.configuration = configuration;
    self.delegate = delegate;
    self.server = [[SKMockHTTPServer alloc] init];
    return self.server;
}
@end

@interface SKDisconnectAllResourceForTests : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic, copy) NSString *event;
@end

@implementation SKDisconnectAllResourceForTests
- (void)disconnectAll {
    [self.events addObject:self.event];
}
@end

@interface SKTimedShutdownResourceForTests : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic, copy) NSString *event;
@property (nonatomic, assign) NSTimeInterval shutdownTimeout;
@end

@implementation SKTimedShutdownResourceForTests
- (void)shutdownWithTimeout:(NSTimeInterval)timeout {
    self.shutdownTimeout = timeout;
    [self.events addObject:self.event];
}
@end

@interface SKAuthorizationMiddlewareForTests : NSObject <SKMiddleware>
@property (nonatomic, assign) NSUInteger calls;
@end

@implementation SKAuthorizationMiddlewareForTests

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    self.calls += 1;
    if (![request.headers[@"Authorization"] isEqualToString:@"Bearer secret"]) {
        completion([SKResponse text:@"unauthorized" status:401]);
        return;
    }
    next(request, completion);
}

@end

@interface SKRouteBuilderForTests : NSObject <SKRouteBuilder>
@property (nonatomic, weak) SKApplication *receivedApplication;
@property (nonatomic, assign) NSUInteger registrationCount;
@end

@implementation SKRouteBuilderForTests

- (void)registerRoutesOnApplication:(SKApplication *)application {
    self.receivedApplication = application;
    self.registrationCount += 1;
    [application get:@"/built" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"built"]);
    }];
}

@end

@implementation SKApplicationTests

- (void)testRouteListingUsesBuilderAndEffectiveMiddlewareWithoutStarting {
    SKApplication *app = [SKApplication application];
    SKAuthorizationMiddlewareForTests *auth = [SKAuthorizationMiddlewareForTests new];
    [app useMiddleware:auth];
    [app registerRoutesFromBuilder:[SKRouteBuilderForTests new]];
    [app registerRoutesWithPrefix:@"/api" middleware:@[auth] routes:^(SKRouteGroup *routes) {
        [routes put:@"/files/:id" middleware:@[auth] streamHandler:^(SKRequest *request,
                  SKStreamingRouteAdmissionCompletion admit) {
            XCTFail(@"Listing routes must not execute them");
        }];
    }];
    [app webSocket:@"/events" onOpen:nil onMessage:^(SKRequest *request, SKWebSocket *socket,
                  SKWebSocketMessage *message, void (^consumed)(void)) {
        consumed();
    } onClose:nil];

    NSArray *rows = [app.routeListing componentsSeparatedByString:@"\n"];
    XCTAssertEqual(rows.count, (NSUInteger)5);
    XCTAssertTrue([rows[1] containsString:@"/built"]);
    XCTAssertTrue([rows[1] containsString:@"SKRouteBuilderForTests"]);
    XCTAssertTrue([rows[1] hasSuffix:@"SKAuthorizationMiddlewareForTests"]);
    XCTAssertTrue([rows[2] containsString:@"/api/files/:id"]);
    XCTAssertTrue([rows[2] containsString:@"block"]);
    XCTAssertTrue([rows[2] containsString:@"streaming"]);
    XCTAssertTrue([rows[2] hasSuffix:@"SKAuthorizationMiddlewareForTests -> SKAuthorizationMiddlewareForTests -> SKAuthorizationMiddlewareForTests"]);
    XCTAssertTrue([rows[3] hasPrefix:@"WS "]);
    XCTAssertTrue([rows[3] hasSuffix:@"-"]);
    XCTAssertEqual(auth.calls, (NSUInteger)0);
    XCTAssertFalse(app.router.isFrozen);
    XCTAssertFalse(app.isRunning);
}

- (void)testStreamingRoutesFailClearlyWithUnsupportedCustomTransport {
    SKApplication *app = [SKApplication application];
    app.httpServerFactory = [[SKMockHTTPServerFactory alloc] init];
    [app post:@"/upload" streamHandler:^(SKRequest *request,
                                          SKStreamingRouteAdmissionCompletion completion) {
        (void)request; (void)completion;
    }];
    XCTAssertThrowsSpecificNamed([app listenOnPort:4320], NSException,
                                 NSInternalInconsistencyException);
}

- (void)testConfigurationDefaultsAndCompatibilityAccessors {
    SKApplication *app = [SKApplication application];
    XCTAssertEqual(app.configuration.maxConcurrentRequests, 16);
    XCTAssertEqual(app.configuration.maxConcurrentConnections, (NSUInteger)64);
    XCTAssertEqualObjects(app.environment.name, SKEnvironmentNameDevelopment);
    XCTAssertTrue(app.environment.isDevelopment);
    XCTAssertEqual(app.configuration.maxConcurrentJobs, 2);
    XCTAssertEqual(app.configuration.maxPendingJobs, (NSUInteger)100);
    XCTAssertEqual(app.configuration.maxJobRetryAttempts, (NSUInteger)0);
    XCTAssertEqual(app.maxConcurrentRequests, 16);
    XCTAssertEqualWithAccuracy(app.configuration.requestTimeout, 30.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.connectionTimeout, 30.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.requestHeaderTimeout, 10.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.requestBodyTimeout, 30.0, 0.001);
    XCTAssertEqual(app.configuration.maxRequestBodyBytes, (NSUInteger)(10 * 1024 * 1024));
    XCTAssertEqual(app.configuration.maxAggregateRequestBodyBytes, (NSUInteger)(32 * 1024 * 1024));
    XCTAssertEqual(app.configuration.maxUploadChunkBytes, (NSUInteger)(64 * 1024));
    XCTAssertEqual(app.configuration.maxUploadBufferedBytesPerRequest, (NSUInteger)(256 * 1024));
    XCTAssertEqual(app.configuration.maxAggregateUploadBufferedBytes, (NSUInteger)(8 * 1024 * 1024));
    XCTAssertEqual(app.configuration.maxConcurrentStreamingUploads, (NSUInteger)4);
    XCTAssertEqual(app.configuration.maxStreamingRequestBodyBytes, 1024ULL * 1024ULL * 1024ULL);
    XCTAssertEqualWithAccuracy(app.configuration.uploadAdmissionTimeout, 5.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.uploadReceiveIdleTimeout, 30.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.uploadReceiveTotalTimeout, 3600.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.uploadFinalizationTimeout, 30.0, 0.001);
    XCTAssertEqual(app.configuration.maxAggregateResponseBytes, (NSUInteger)(32 * 1024 * 1024));
    XCTAssertEqualObjects(app.configuration.bindAddress, @"127.0.0.1");
    XCTAssertEqual(app.configuration.maxRequestTargetBytes, (NSUInteger)(8 * 1024));
    XCTAssertEqual(app.configuration.maxRequestLineBytes, (NSUInteger)((8 * 1024) + 64));
    XCTAssertEqual(app.configuration.maxRequestHeaderBytes, (NSUInteger)(32 * 1024));
    XCTAssertEqual(app.configuration.maxRequestHeaderCount, (NSUInteger)100);
    XCTAssertEqual(app.configuration.maxRequestHeaderNameBytes, (NSUInteger)128);
    XCTAssertEqual(app.configuration.maxRequestHeaderValueBytes, (NSUInteger)(8 * 1024));
    XCTAssertTrue([app.configuration.allowedHTTPMethods containsObject:@"GET"]);
    XCTAssertTrue([app.configuration.allowedHTTPMethods containsObject:@"POST"]);
    XCTAssertFalse([app.configuration.allowedHTTPMethods containsObject:@"TRACE"]);
    XCTAssertEqual(app.configuration.allowedHosts.count, (NSUInteger)0);
    XCTAssertEqual(app.configuration.trustedProxyAddresses.count, (NSUInteger)0);
    XCTAssertEqual(app.configuration.listenBacklog, (NSUInteger)128);
    XCTAssertTrue(app.logRequests);
    XCTAssertTrue(app.configuration.logJobs);
    XCTAssertFalse(app.configuration.logRequestHeaders);
    XCTAssertFalse(app.configuration.logRequestBody);
    XCTAssertEqual(app.configuration.maxLoggedRequestBodyBytes, (NSUInteger)4096);
    XCTAssertTrue([app.configuration.redactedRequestHeaderNames containsObject:@"authorization"]);
    XCTAssertTrue([app.configuration.redactedRequestHeaderNames containsObject:@"cookie"]);
    XCTAssertFalse(app.configuration.rejectMalformedJSONRequests);
    XCTAssertEqual(app.configuration.useEpoll, SKHTTPServerConfiguration.defaultUseEpoll);
    XCTAssertTrue(app.configuration.enableKeepAlive);
    XCTAssertEqual(app.configuration.maxKeepAliveRequests, (NSUInteger)100);
    XCTAssertEqualWithAccuracy(app.configuration.keepAliveIdleTimeout, 5.0, 0.001);
    XCTAssertEqualWithAccuracy(app.configuration.gracefulShutdownTimeout, 5.0, 0.001);
    XCTAssertTrue(app.configuration.logOperationalEvents);

    app.maxConcurrentRequests = 3;
    app.logRequests = NO;
    XCTAssertEqual(app.configuration.maxConcurrentRequests, 3);
    XCTAssertFalse(app.configuration.logRequests);
    XCTAssertNotNil(app.jobs);
}

- (void)testProductionConfigurationAppliesHardenedDefaults {
    SKConfiguration *configuration = [SKConfiguration productionConfiguration];

    XCTAssertEqual(configuration.maxConcurrentRequests, 64);
    XCTAssertEqual(configuration.maxConcurrentConnections, (NSUInteger)256);
    XCTAssertEqual(configuration.maxConcurrentJobs, 2);
    XCTAssertEqual(configuration.maxPendingJobs, (NSUInteger)128);
    XCTAssertEqual(configuration.maxJobRetryAttempts, (NSUInteger)1);
    XCTAssertEqualWithAccuracy(configuration.requestTimeout, 10.0, 0.001);
    XCTAssertEqualWithAccuracy(configuration.connectionTimeout, 10.0, 0.001);
    XCTAssertEqualWithAccuracy(configuration.requestHeaderTimeout, 5.0, 0.001);
    XCTAssertEqualWithAccuracy(configuration.requestBodyTimeout, 10.0, 0.001);
    XCTAssertEqual(configuration.maxRequestBodyBytes, (NSUInteger)(1024 * 1024));
    XCTAssertEqual(configuration.maxAggregateRequestBodyBytes, (NSUInteger)(16 * 1024 * 1024));
    XCTAssertEqual(configuration.maxAggregateResponseBytes, (NSUInteger)(32 * 1024 * 1024));
    XCTAssertEqualObjects(configuration.bindAddress, @"127.0.0.1");
    XCTAssertEqual(configuration.maxRequestTargetBytes, (NSUInteger)(4 * 1024));
    XCTAssertEqual(configuration.maxRequestLineBytes, (NSUInteger)((4 * 1024) + 64));
    XCTAssertEqual(configuration.maxRequestHeaderBytes, (NSUInteger)(16 * 1024));
    XCTAssertEqual(configuration.maxRequestHeaderCount, (NSUInteger)64);
    XCTAssertEqual(configuration.maxRequestHeaderNameBytes, (NSUInteger)96);
    XCTAssertEqual(configuration.maxRequestHeaderValueBytes, (NSUInteger)(4 * 1024));
    XCTAssertTrue([configuration.allowedHTTPMethods containsObject:@"GET"]);
    XCTAssertTrue([configuration.allowedHTTPMethods containsObject:@"DELETE"]);
    XCTAssertFalse([configuration.allowedHTTPMethods containsObject:@"TRACE"]);
    XCTAssertEqual(configuration.allowedHosts.count, (NSUInteger)0);
    XCTAssertEqual(configuration.trustedProxyAddresses.count, (NSUInteger)0);
    XCTAssertEqual(configuration.listenBacklog, (NSUInteger)128);
    XCTAssertTrue(configuration.logRequests);
    XCTAssertTrue(configuration.logJobs);
    XCTAssertFalse(configuration.logRequestHeaders);
    XCTAssertFalse(configuration.logRequestBody);
    XCTAssertEqual(configuration.maxLoggedRequestBodyBytes, (NSUInteger)0);
    XCTAssertTrue([configuration.redactedRequestHeaderNames containsObject:@"authorization"]);
    XCTAssertTrue([configuration.redactedRequestHeaderNames containsObject:@"x-access-token"]);
    XCTAssertTrue([configuration.redactedRequestHeaderNames containsObject:@"x-xsrf-token"]);
    XCTAssertTrue(configuration.rejectMalformedJSONRequests);
    XCTAssertEqual(configuration.useEpoll, SKHTTPServerConfiguration.defaultUseEpoll);
    XCTAssertTrue(configuration.enableKeepAlive);
    XCTAssertEqual(configuration.maxKeepAliveRequests, (NSUInteger)100);
    XCTAssertEqualWithAccuracy(configuration.keepAliveIdleTimeout, 5.0, 0.001);
    XCTAssertEqualWithAccuracy(configuration.gracefulShutdownTimeout, 10.0, 0.001);
    XCTAssertTrue(configuration.logOperationalEvents);
}

- (void)testProductionStartupRequiresAllowedHosts {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.environment = [SKEnvironment environmentWithName:SKEnvironmentNameProduction];

    NSException *caughtException = nil;
    @try {
        [app listenOnPort:4329];
    } @catch (NSException *exception) {
        caughtException = exception;
    }

    XCTAssertEqualObjects(caughtException.name, NSInternalInconsistencyException);
    XCTAssertTrue([caughtException.reason containsString:@"allowedHosts"]);
    XCTAssertNil(factory.server);
    XCTAssertNoThrow([app get:@"/" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"ok"]);
    }]);
}

- (void)testEnvironmentDefaultsValidationAndVariables {
    SKEnvironment *development =
        [SKEnvironment environmentWithName:@" DEVELOPMENT "
                                 variables:@{}];
    XCTAssertEqualObjects(development.name, SKEnvironmentNameDevelopment);
    XCTAssertTrue(development.isDevelopment);
    XCTAssertFalse(development.isTest);
    XCTAssertFalse(development.isProduction);

    SKEnvironment *test =
        [SKEnvironment environmentWithName:SKEnvironmentNameTest
                                 variables:@{@"DATABASE_URL": @"postgres:///serverkit_test"}];
    XCTAssertEqualObjects([test variableForName:@"DATABASE_URL"], @"postgres:///serverkit_test");

    NSError *missingError = nil;
    XCTAssertNil([test requiredVariableForName:@"SECRET_KEY_BASE" error:&missingError]);
    XCTAssertEqualObjects(missingError.domain, SKEnvironmentErrorDomain);
    XCTAssertEqual(missingError.code, SKEnvironmentErrorMissingRequiredVariable);

    NSError *databaseError = nil;
    XCTAssertEqualObjects([test requiredVariableForName:@"DATABASE_URL" error:&databaseError],
                          @"postgres:///serverkit_test");
    XCTAssertNil(databaseError);

    XCTAssertTrue([SKEnvironment isKnownEnvironmentName:@"production"]);
    XCTAssertThrowsSpecificNamed([SKEnvironment environmentWithName:@"staging"],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testConfigureForEnvironmentAppliesSettingsBeforeStartup {
    SKApplication *app = [SKApplication application];
    app.environment = [SKEnvironment environmentWithName:SKEnvironmentNameProduction
                                               variables:@{
        @"DATABASE_URL": @"postgres:///serverkit_production"
    }];

    __block NSString *databaseURL = nil;
    [app configureForEnvironment:^(SKEnvironment *environment, SKConfiguration *configuration) {
        if (environment.isProduction) {
            configuration.maxConcurrentRequests = 16;
            configuration.logRequestHeaders = NO;
            configuration.logRequestBody = NO;
            databaseURL = [environment requiredVariableForName:@"DATABASE_URL" error:NULL];
        }
    }];

    XCTAssertEqual(app.configuration.maxConcurrentRequests, 16);
    XCTAssertFalse(app.configuration.logRequestHeaders);
    XCTAssertFalse(app.configuration.logRequestBody);
    XCTAssertEqualObjects(databaseURL, @"postgres:///serverkit_production");
}

- (void)testConfigurationCopiesLoggingOptionsAndNormalizesRedactedHeaders {
    SKConfiguration *configuration = [SKConfiguration defaultConfiguration];
    configuration.logRequestHeaders = YES;
    configuration.logRequestBody = YES;
    configuration.logJobs = NO;
    configuration.maxConcurrentConnections = 9;
    configuration.maxConcurrentJobs = 4;
    configuration.maxPendingJobs = 12;
    configuration.maxJobRetryAttempts = 3;
    configuration.maxLoggedRequestBodyBytes = 128;
    configuration.bindAddress = @"0.0.0.0";
    configuration.maxRequestTargetBytes = 1024;
    configuration.maxRequestLineBytes = 1200;
    configuration.maxRequestHeaderBytes = 4096;
    configuration.maxRequestHeaderCount = 20;
    configuration.maxRequestHeaderNameBytes = 64;
    configuration.maxRequestHeaderValueBytes = 512;
    configuration.allowedHTTPMethods = [NSSet setWithArray:@[ @"get", @"post" ]];
    configuration.allowedHosts = [NSSet setWithArray:@[ @"Example.COM.", @"*.Example.ORG" ]];
    configuration.trustedProxyAddresses = [NSSet setWithArray:@[ @" 127.0.0.1 ", @"::1" ]];
    configuration.connectionTimeout = 7.0;
    configuration.requestHeaderTimeout = 3.0;
    configuration.requestBodyTimeout = 5.0;
    configuration.listenBacklog = 16;
    configuration.useEpoll = !SKHTTPServerConfiguration.defaultUseEpoll;
    configuration.enableKeepAlive = NO;
    configuration.maxKeepAliveRequests = 12;
    configuration.keepAliveIdleTimeout = 1.5;
    configuration.gracefulShutdownTimeout = 2.5;
    configuration.logOperationalEvents = NO;
    configuration.redactedRequestHeaderNames = [NSSet setWithArray:@[ @"Authorization", @"X-Token" ]];

    SKConfiguration *copy = [configuration copy];
    XCTAssertTrue(copy.logRequestHeaders);
    XCTAssertTrue(copy.logRequestBody);
    XCTAssertFalse(copy.logJobs);
    XCTAssertEqual(copy.maxConcurrentConnections, (NSUInteger)9);
    XCTAssertEqual(copy.maxConcurrentJobs, 4);
    XCTAssertEqual(copy.maxPendingJobs, (NSUInteger)12);
    XCTAssertEqual(copy.maxJobRetryAttempts, (NSUInteger)3);
    XCTAssertEqual(copy.maxLoggedRequestBodyBytes, (NSUInteger)128);
    XCTAssertEqualObjects(copy.bindAddress, @"0.0.0.0");
    XCTAssertEqual(copy.maxRequestTargetBytes, (NSUInteger)1024);
    XCTAssertEqual(copy.maxRequestLineBytes, (NSUInteger)1200);
    XCTAssertEqual(copy.maxRequestHeaderBytes, (NSUInteger)4096);
    XCTAssertEqual(copy.maxRequestHeaderCount, (NSUInteger)20);
    XCTAssertEqual(copy.maxRequestHeaderNameBytes, (NSUInteger)64);
    XCTAssertEqual(copy.maxRequestHeaderValueBytes, (NSUInteger)512);
    XCTAssertTrue([copy.allowedHTTPMethods containsObject:@"GET"]);
    XCTAssertTrue([copy.allowedHTTPMethods containsObject:@"POST"]);
    XCTAssertFalse([copy.allowedHTTPMethods containsObject:@"get"]);
    XCTAssertTrue([copy.allowedHosts containsObject:@"example.com"]);
    XCTAssertTrue([copy.allowedHosts containsObject:@"*.example.org"]);
    XCTAssertTrue([copy.trustedProxyAddresses containsObject:@"127.0.0.1"]);
    XCTAssertTrue([copy.trustedProxyAddresses containsObject:@"::1"]);
    XCTAssertEqualWithAccuracy(copy.connectionTimeout, 7.0, 0.001);
    XCTAssertEqualWithAccuracy(copy.requestHeaderTimeout, 3.0, 0.001);
    XCTAssertEqualWithAccuracy(copy.requestBodyTimeout, 5.0, 0.001);
    XCTAssertEqual(copy.listenBacklog, (NSUInteger)16);
    XCTAssertEqual(copy.useEpoll, configuration.useEpoll);
    XCTAssertFalse(copy.enableKeepAlive);
    XCTAssertEqual(copy.maxKeepAliveRequests, (NSUInteger)12);
    XCTAssertEqualWithAccuracy(copy.keepAliveIdleTimeout, 1.5, 0.001);
    XCTAssertEqualWithAccuracy(copy.gracefulShutdownTimeout, 2.5, 0.001);
    XCTAssertFalse(copy.logOperationalEvents);
    XCTAssertTrue([copy.redactedRequestHeaderNames containsObject:@"authorization"]);
    XCTAssertTrue([copy.redactedRequestHeaderNames containsObject:@"x-token"]);
    XCTAssertFalse([copy.redactedRequestHeaderNames containsObject:@"Authorization"]);
}

- (void)testUsesInjectedHTTPServerFactoryAndMapsSecurityConfiguration {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.configuration.bindAddress = @"127.0.0.1";
    app.configuration.maxConcurrentRequests = 3;
    app.configuration.maxConcurrentConnections = 5;
    app.configuration.maxConcurrentJobs = 4;
    app.configuration.maxPendingJobs = 12;
    app.configuration.maxJobRetryAttempts = 2;
    app.configuration.logJobs = NO;
    app.configuration.maxRequestTargetBytes = 1024;
    app.configuration.maxRequestLineBytes = 1200;
    app.configuration.maxRequestHeaderBytes = 4096;
    app.configuration.maxRequestHeaderCount = 20;
    app.configuration.maxRequestHeaderNameBytes = 64;
    app.configuration.maxRequestHeaderValueBytes = 512;
    app.configuration.allowedHTTPMethods = [NSSet setWithArray:@[ @"get", @"post" ]];
    app.configuration.maxRequestBodyBytes = 2048;
    app.configuration.maxAggregateRequestBodyBytes = 8192;
    app.configuration.maxUploadChunkBytes = 1024;
    app.configuration.maxUploadBufferedBytesPerRequest = 4096;
    app.configuration.maxAggregateUploadBufferedBytes = 12288;
    app.configuration.maxConcurrentStreamingUploads = 2;
    app.configuration.maxStreamingRequestBodyBytes = 65536;
    app.configuration.uploadAdmissionTimeout = 1.0;
    app.configuration.uploadReceiveIdleTimeout = 2.0;
    app.configuration.uploadReceiveTotalTimeout = 8.0;
    app.configuration.uploadFinalizationTimeout = 3.0;
    app.configuration.maxAggregateResponseBytes = 16384;
    app.configuration.connectionTimeout = 7.0;
    app.configuration.requestHeaderTimeout = 3.0;
    app.configuration.requestBodyTimeout = 5.0;
    app.configuration.listenBacklog = 16;
    app.configuration.requestTimeout = 2.0;
    app.configuration.useEpoll = !SKHTTPServerConfiguration.defaultUseEpoll;
    app.configuration.enableKeepAlive = YES;
    app.configuration.maxKeepAliveRequests = 7;
    app.configuration.keepAliveIdleTimeout = 1.25;
    app.configuration.gracefulShutdownTimeout = 2.5;
    app.configuration.logOperationalEvents = NO;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4321];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    XCTAssertTrue(app.isRunning);
    XCTAssertEqual(factory.server.requestedPort, (NSUInteger)4321);
    XCTAssertEqualObjects(factory.configuration.bindAddress, @"127.0.0.1");
    XCTAssertEqual(factory.configuration.maxConcurrentConnections, (NSUInteger)5);
    XCTAssertEqual(factory.configuration.useEpoll, app.configuration.useEpoll);
    XCTAssertTrue(factory.configuration.enableKeepAlive);
    XCTAssertEqual(factory.configuration.maxKeepAliveRequests, (NSUInteger)7);
    XCTAssertEqualWithAccuracy(factory.configuration.keepAliveIdleTimeout, 1.25, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.gracefulShutdownTimeout, 2.5, 0.001);
    XCTAssertFalse(factory.configuration.logOperationalEvents);
    XCTAssertEqual(app.jobs.maxConcurrentJobs, 4);
    XCTAssertEqual(app.jobs.maxPendingJobs, (NSUInteger)12);
    XCTAssertEqual(app.jobs.defaultMaxRetryAttempts, (NSUInteger)2);
    XCTAssertFalse(app.jobs.logJobs);
    XCTAssertEqual(factory.configuration.maxRequestTargetBytes, (NSUInteger)1024);
    XCTAssertEqual(factory.configuration.maxRequestLineBytes, (NSUInteger)1200);
    XCTAssertEqual(factory.configuration.maxRequestHeaderBytes, (NSUInteger)4096);
    XCTAssertEqual(factory.configuration.maxRequestHeaderCount, (NSUInteger)20);
    XCTAssertEqual(factory.configuration.maxRequestHeaderNameBytes, (NSUInteger)64);
    XCTAssertEqual(factory.configuration.maxRequestHeaderValueBytes, (NSUInteger)512);
    XCTAssertTrue([factory.configuration.allowedHTTPMethods containsObject:@"GET"]);
    XCTAssertTrue([factory.configuration.allowedHTTPMethods containsObject:@"POST"]);
    XCTAssertFalse([factory.configuration.allowedHTTPMethods containsObject:@"get"]);
    XCTAssertEqual(factory.configuration.maxRequestBodyBytes, (NSUInteger)2048);
    XCTAssertEqual(factory.configuration.maxAggregateRequestBodyBytes, (NSUInteger)8192);
    XCTAssertEqual(factory.configuration.maxUploadChunkBytes, (NSUInteger)1024);
    XCTAssertEqual(factory.configuration.maxUploadBufferedBytesPerRequest, (NSUInteger)4096);
    XCTAssertEqual(factory.configuration.maxAggregateUploadBufferedBytes, (NSUInteger)12288);
    XCTAssertEqual(factory.configuration.maxConcurrentStreamingUploads, (NSUInteger)2);
    XCTAssertEqual(factory.configuration.maxStreamingRequestBodyBytes, 65536ULL);
    XCTAssertEqualWithAccuracy(factory.configuration.uploadAdmissionTimeout, 1.0, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.uploadReceiveIdleTimeout, 2.0, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.uploadReceiveTotalTimeout, 8.0, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.uploadFinalizationTimeout, 3.0, 0.001);
    XCTAssertEqual(factory.configuration.maxAggregateResponseBytes, (NSUInteger)16384);
    XCTAssertEqualWithAccuracy(factory.configuration.connectionTimeout, 7.0, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.requestHeaderTimeout, 3.0, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.requestBodyTimeout, 5.0, 0.001);
    XCTAssertEqual(factory.configuration.listenBacklog, (NSUInteger)16);
    XCTAssertEqualWithAccuracy(factory.configuration.readTimeout, 2.0, 0.001);
    XCTAssertEqualWithAccuracy(factory.configuration.handlerTimeout, 2.0, 0.001);
    XCTAssertNotNil(factory.delegate);

    [app stop];
}

- (void)testRejectsUnauthorizedHostBeforeRouting {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.configuration.allowedHosts = [NSSet setWithObject:@"app.example.com"];
    app.configuration.logRequests = NO;
    app.configuration.logOperationalEvents = NO;
    __block BOOL routed = NO;
    [app get:@"/" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
        routed = YES;
        completion([SKResponse text:@"ok"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4325];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:@"GET"
                                                            target:@"/"
                                                           headers:@{ @"Host": @"evil.example.com" }
                                                              body:[NSData data]
                                                  HTTPMajorVersion:1
                                                  HTTPMinorVersion:1
                                                     remoteAddress:@"127.0.0.1"];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SKHTTPResponse *response = nil;
    [factory.delegate HTTPServer:factory.server didReceiveRequest:request completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(done);
    }];

    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertEqual(response.statusCode, 421);
    XCTAssertFalse(routed);

    SKHTTPRequest *malformedRequest = [[SKHTTPRequest alloc]
        initWithMethod:@"GET"
                target:@"/"
               headers:@{ @"Host": @"[app.example.com]attacker.invalid" }
                  body:[NSData data]
      HTTPMajorVersion:1
      HTTPMinorVersion:1
         remoteAddress:@"127.0.0.1"];
    dispatch_semaphore_t malformedDone = dispatch_semaphore_create(0);
    [factory.delegate HTTPServer:factory.server
              didReceiveRequest:malformedRequest
                     completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(malformedDone);
    }];
    XCTAssertEqual(dispatch_semaphore_wait(malformedDone,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0);
    XCTAssertEqual(response.statusCode, 400);
    XCTAssertFalse(routed);
    [app stop];
}

- (void)testTrustedProxyHeadersSetRequestHostClientAddressAndScheme {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.configuration.allowedHosts = [NSSet setWithObject:@"app.example.com"];
    app.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
    app.configuration.logRequests = NO;
    app.configuration.logOperationalEvents = NO;
    __block SKRequest *capturedRequest = nil;
    [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        capturedRequest = request;
        completion([SKResponse text:@"ok"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4326];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:@"GET"
                                                            target:@"/"
                                                           headers:@{
        @"Host": @"internal.local",
        @"X-Forwarded-Host": @"app.example.com",
        @"X-Forwarded-For": @"203.0.113.5, 127.0.0.1",
        @"X-Forwarded-Proto": @"https"
    }
                                                              body:[NSData data]
                                                  HTTPMajorVersion:1
                                                  HTTPMinorVersion:1
                                                     remoteAddress:@"127.0.0.1"];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SKHTTPResponse *response = nil;
    [factory.delegate HTTPServer:factory.server didReceiveRequest:request completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(done);
    }];

    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(capturedRequest.host, @"app.example.com");
    XCTAssertEqualObjects(capturedRequest.remoteAddress, @"127.0.0.1");
    XCTAssertEqualObjects(capturedRequest.clientAddress, @"203.0.113.5");
    XCTAssertEqualObjects(capturedRequest.scheme, @"https");
    [app stop];
}

- (void)testUntrustedProxyHeadersAreIgnoredForHostAuthorization {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.configuration.allowedHosts = [NSSet setWithObject:@"app.example.com"];
    app.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
    app.configuration.logRequests = NO;
    app.configuration.logOperationalEvents = NO;
    [app get:@"/" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"ok"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4327];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:@"GET"
                                                            target:@"/"
                                                           headers:@{
        @"Host": @"internal.local",
        @"X-Forwarded-Host": @"app.example.com"
    }
                                                              body:[NSData data]
                                                  HTTPMajorVersion:1
                                                  HTTPMinorVersion:1
                                                     remoteAddress:@"198.51.100.10"];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SKHTTPResponse *response = nil;
    [factory.delegate HTTPServer:factory.server didReceiveRequest:request completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(done);
    }];

    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertEqual(response.statusCode, 421);
    [app stop];
}

- (void)testTrustedProxyMalformedForwardedHostIsRejected {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
    app.configuration.logRequests = NO;
    app.configuration.logOperationalEvents = NO;
    [app get:@"/" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"ok"]);
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4328];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:@"GET"
                                                            target:@"/"
                                                           headers:@{
        @"Host": @"internal.local",
        @"X-Forwarded-Host": @"bad/host"
    }
                                                              body:[NSData data]
                                                  HTTPMajorVersion:1
                                                  HTTPMinorVersion:1
                                                     remoteAddress:@"127.0.0.1"];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SKHTTPResponse *response = nil;
    [factory.delegate HTTPServer:factory.server didReceiveRequest:request completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(done);
    }];

    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertEqual(response.statusCode, 400);

    SKHTTPRequest *multiValueRequest = [[SKHTTPRequest alloc]
        initWithMethod:@"GET"
                target:@"/"
               headers:@{
        @"Host": @"internal.local",
        @"X-Forwarded-Host": @"app.example.com, attacker.invalid",
        @"X-Forwarded-Proto": @"https, http"
    }
                  body:[NSData data]
      HTTPMajorVersion:1
      HTTPMinorVersion:1
         remoteAddress:@"127.0.0.1"];
    dispatch_semaphore_t multiValueDone = dispatch_semaphore_create(0);
    [factory.delegate HTTPServer:factory.server
              didReceiveRequest:multiValueRequest
                     completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(multiValueDone);
    }];
    XCTAssertEqual(dispatch_semaphore_wait(multiValueDone,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0);
    XCTAssertEqual(response.statusCode, 400);
    [app stop];
}

- (void)testStopsManagedResourcesAndShutdownBlocksInReverseRegistrationOrder {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;
    app.configuration.logOperationalEvents = NO;
    app.configuration.logJobs = NO;
    app.configuration.gracefulShutdownTimeout = 0.25;

    NSMutableArray<NSString *> *events = [NSMutableArray array];
    SKDisconnectAllResourceForTests *poolLikeResource = [[SKDisconnectAllResourceForTests alloc] init];
    poolLikeResource.events = events;
    poolLikeResource.event = @"pool";
    SKTimedShutdownResourceForTests *timedResource = [[SKTimedShutdownResourceForTests alloc] init];
    timedResource.events = events;
    timedResource.event = @"timed";

    [app manageResource:poolLikeResource];
    [app onShutdown:^(NSTimeInterval timeout) {
        XCTAssertEqualWithAccuracy(timeout, 0.25, 0.001);
        [events addObject:@"block"];
    }];
    [app manageResource:timedResource];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4323];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    XCTAssertTrue(app.isRunning);
    [app stop];

    XCTAssertEqualObjects(events, (@[ @"timed", @"block", @"pool" ]));
    XCTAssertEqualWithAccuracy(timedResource.shutdownTimeout, 0.25, 0.001);
}

- (void)testShutdownKeepsRunningTrueUntilCleanupAndSharesRemainingBudget {
    SKApplication *app=[SKApplication application];
    app.httpServerFactory=[SKMockHTTPServerFactory new];
    app.configuration.logOperationalEvents=NO; app.configuration.logJobs=NO;
    app.configuration.gracefulShutdownTimeout=0.2;
    __block NSTimeInterval remaining=-1;
    [app onShutdown:^(NSTimeInterval timeout) { remaining=timeout; XCTAssertTrue(app.isRunning); }];
    [app onShutdown:^(NSTimeInterval timeout) { XCTAssertTrue(app.isRunning); [NSThread sleepForTimeInterval:0.08]; }];
    XCTestExpectation *finished=[self expectationWithDescription:@"listen returns after cleanup"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{ [app listenOnPort:4324]; XCTAssertFalse(app.isRunning); XCTAssertGreaterThanOrEqual(remaining,0); [finished fulfill]; });
    NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:2];
    while(!app.isRunning && deadline.timeIntervalSinceNow>0) [NSThread sleepForTimeInterval:0.01];
    XCTAssertTrue(app.isRunning); [app stop]; XCTAssertFalse(app.isRunning); XCTAssertLessThan(remaining,0.15); XCTAssertGreaterThanOrEqual(remaining,0);
    [self waitForExpectations:@[finished] timeout:2];
}

- (void)testRejectsUnsupportedManagedResources {
    SKApplication *app = [SKApplication application];
    XCTAssertThrowsSpecificNamed([app manageResource:[[NSObject alloc] init]],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testRejectsEnvironmentMutationAfterStart {
    SKApplication *app = [SKApplication application];
    SKMockHTTPServerFactory *factory = [[SKMockHTTPServerFactory alloc] init];
    app.httpServerFactory = factory;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [app listenOnPort:4322];
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!app.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }

    XCTAssertTrue(app.isRunning);
    XCTAssertThrowsSpecificNamed(app.environment = [SKEnvironment environmentWithName:SKEnvironmentNameTest],
                                 NSException,
                                 NSInternalInconsistencyException);
    XCTAssertThrowsSpecificNamed([app configureForEnvironment:^(SKEnvironment *environment,
                                                                SKConfiguration *configuration) {
        configuration.maxConcurrentRequests = 1;
    }],
                                 NSException,
                                 NSInternalInconsistencyException);

    [app stop];
}

- (void)testRegistersAllHTTPVerbHelpers {
    SKApplication *app = [SKApplication application];
    [app get:@"/verbs" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"GET"]);
    }];
    [app post:@"/verbs" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"POST"]);
    }];
    [app put:@"/verbs" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"PUT"]);
    }];
    [app patch:@"/verbs" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"PATCH"]);
    }];
    [app delete:@"/verbs" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"DELETE"]);
    }];

    for (NSString *method in @[ @"GET", @"POST", @"PUT", @"PATCH", @"DELETE" ]) {
        NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
        SKRoute *route = [app.router routeForMethod:method path:@"/verbs" parameters:parameters];
        XCTAssertNotNil(route);
        XCTAssertEqualObjects(route.method, method);
    }
}

- (void)testDirectRouteMiddlewareProtectsOnlyThatRoute {
    SKApplication *app = [SKApplication application];
    SKAuthorizationMiddlewareForTests *authorization =
        [[SKAuthorizationMiddlewareForTests alloc] init];
    [app get:@"/protected"
      middleware:@[authorization]
    asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"protected"]);
    }];
    [app get:@"/public" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"public"]);
    }];

    SKRoute *protectedRoute = [app.router routeForMethod:@"GET" path:@"/protected"
                                              parameters:[NSMutableDictionary dictionary]];
    SKRequest *unauthorized = [[SKRequest alloc] initWithMethod:@"GET" path:@"/protected"
                                                 pathParameters:@{}];
    XCTAssertEqual(SKInvokeRouteInline(protectedRoute, unauthorized).statusCode, 401);

    SKRequest *authorized = [[SKRequest alloc] initWithMethod:@"GET" path:@"/protected"
                                               pathParameters:@{} queryParameters:@{}
                                                       headers:@{@"Authorization": @"Bearer secret"}
                                                          body:[NSData data]];
    XCTAssertEqual(SKInvokeRouteInline(protectedRoute, authorized).statusCode, 200);

    SKRoute *publicRoute = [app.router routeForMethod:@"GET" path:@"/public"
                                           parameters:[NSMutableDictionary dictionary]];
    XCTAssertEqual(SKInvokeRouteInline(publicRoute, unauthorized).statusCode, 200);
    XCTAssertEqual(authorization.calls, (NSUInteger)2);
}

- (void)testRouteGroupPrefixesRoutesAndAppliesMiddlewareOnlyToRegisteredRoutes {
    SKApplication *app = [SKApplication application];
    __block BOOL adminHandlerCalled = NO;
    __block BOOL publicHandlerCalled = NO;

    SKAuthorizationMiddlewareForTests *authMiddleware =
        [[SKAuthorizationMiddlewareForTests alloc] init];

    [app registerRoutesWithPrefix:@"/admin"
                      middleware:@[ authMiddleware ]
                          routes:^(SKRouteGroup *routes) {
        [routes get:@"/dashboard" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            adminHandlerCalled = YES;
            completion([SKResponse text:@"admin"]);
        }];
    }];
    [app get:@"/public" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        publicHandlerCalled = YES;
        completion([SKResponse text:@"public"]);
    }];

    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    SKRoute *adminRoute = [app.router routeForMethod:@"GET"
                                                path:@"/admin/dashboard"
                                          parameters:parameters];
    XCTAssertNotNil(adminRoute);

    SKRequest *unauthorizedRequest =
        [[SKRequest alloc] initWithMethod:@"GET"
                                     path:@"/admin/dashboard"
                           pathParameters:@{}
                          queryParameters:@{}
                                  headers:@{}
                                     body:[NSData data]];
    SKResponse *unauthorizedResponse = SKInvokeRouteInline(adminRoute, unauthorizedRequest);
    XCTAssertEqual(unauthorizedResponse.statusCode, 401);
    XCTAssertFalse(adminHandlerCalled);

    SKRequest *authorizedRequest =
        [[SKRequest alloc] initWithMethod:@"GET"
                                     path:@"/admin/dashboard"
                           pathParameters:@{}
                          queryParameters:@{}
                                  headers:@{ @"Authorization": @"Bearer secret" }
                                     body:[NSData data]];
    SKResponse *authorizedResponse = SKInvokeRouteInline(adminRoute, authorizedRequest);
    XCTAssertEqual(authorizedResponse.statusCode, 200);
    XCTAssertTrue(adminHandlerCalled);

    SKRoute *publicRoute = [app.router routeForMethod:@"GET"
                                                 path:@"/public"
                                           parameters:[NSMutableDictionary dictionary]];
    XCTAssertNotNil(publicRoute);
    SKRequest *publicRequest =
        [[SKRequest alloc] initWithMethod:@"GET"
                                     path:@"/public"
                           pathParameters:@{}
                          queryParameters:@{}
                                  headers:@{}
                                     body:[NSData data]];
    SKResponse *publicResponse = SKInvokeRouteInline(publicRoute, publicRequest);
    XCTAssertEqual(publicResponse.statusCode, 200);
    XCTAssertTrue(publicHandlerCalled);
    XCTAssertEqual(authMiddleware.calls, (NSUInteger)2);
}

- (void)testRouteBuilderRegistersRoutesThroughApplication {
    SKApplication *app = [SKApplication application];
    SKRouteBuilderForTests *builder = [[SKRouteBuilderForTests alloc] init];

    [app registerRoutesFromBuilder:builder];

    XCTAssertEqual(builder.receivedApplication, app);
    XCTAssertEqual(builder.registrationCount, (NSUInteger)1);
    SKRoute *route = [app.router routeForMethod:@"GET"
                                           path:@"/built"
                                     parameters:[NSMutableDictionary dictionary]];
    XCTAssertNotNil(route);
}

- (void)testRouteBuilderMustConformToProtocol {
    SKApplication *app = [SKApplication application];
    id<SKRouteBuilder> invalidBuilder = (id)[[NSObject alloc] init];

    XCTAssertThrowsSpecificNamed([app registerRoutesFromBuilder:invalidBuilder],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testRouteGroupNormalizesPrefixAndRoutePaths {
    SKApplication *app = [SKApplication application];

    [app registerRoutesWithPrefix:@"admin/"
                      middleware:@[]
                          routes:^(SKRouteGroup *routes) {
        XCTAssertEqualObjects(routes.pathPrefix, @"/admin");
        [routes get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse text:@"root"]);
        }];
        [routes post:@"settings" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse text:@"settings"]);
        }];
    }];

    XCTAssertNotNil([app.router routeForMethod:@"GET"
                                          path:@"/admin"
                                    parameters:[NSMutableDictionary dictionary]]);
    XCTAssertNotNil([app.router routeForMethod:@"POST"
                                          path:@"/admin/settings"
                                    parameters:[NSMutableDictionary dictionary]]);
}

- (void)testRouteGroupRejectsInvalidMiddlewareEntries {
    SKApplication *app = [SKApplication application];
    NSArray<id<SKMiddleware>> *invalidMiddleware = (id)@[ @"not middleware" ];
    XCTAssertThrowsSpecificNamed([app registerRoutesWithPrefix:@"/admin"
                                                    middleware:invalidMiddleware
                                                        routes:^(__unused SKRouteGroup *routes) {
                                                        }],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testRejectsRouteAndMiddlewareMutationAfterStart {
    SKApplication *app = [SKApplication application];
    [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"ok"]);
    }];
    [app.router freeze];

    XCTAssertThrowsSpecificNamed([app.router addRoute:[[SKRoute alloc] initWithMethod:@"GET"
                                                                          pathPattern:@"/late"
                                                                         asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"late"]);
    }]],
                                 NSException,
                                 NSInternalInconsistencyException);
}

@end

// Exercises the application boundary directly so URL clients cannot normalize attack paths.
@interface SKRoutingSecurityTests : XCTestCase
@property (nonatomic, strong) SKApplication *application;
@property (nonatomic, strong) SKMockHTTPServerFactory *factory;
@property (nonatomic, copy) NSString *fixtureDirectory;
@end

@implementation SKRoutingSecurityTests

- (void)setUp {
    [super setUp];
    self.application = [SKApplication application];
    self.application.configuration.logRequests = NO;
    self.application.configuration.logOperationalEvents = NO;
    self.factory = [[SKMockHTTPServerFactory alloc] init];
    self.application.httpServerFactory = self.factory;
}

- (void)tearDown {
    [self.application stop];
    if (self.fixtureDirectory != nil) {
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:self.fixtureDirectory error:nil]);
    }
    [super tearDown];
}

- (void)startApplication {
    SKApplication *application = self.application;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [application listenOnPort:4399]; // Mock transport; no fixed-port listener.
    });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
    while (!application.isRunning && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.01];
    }
    XCTAssertTrue(application.isRunning);
}

- (SKHTTPResponse *)responseForTarget:(NSString *)target method:(NSString *)method
                             headers:(NSDictionary *)headers {
    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:method target:target
        headers:headers body:[NSData data] HTTPMajorVersion:1 HTTPMinorVersion:1
        remoteAddress:@"127.0.0.1"];
    return [self responseForHTTPRequest:request];
}

- (SKHTTPResponse *)responseForHTTPRequest:(SKHTTPRequest *)request {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SKHTTPResponse *response = nil;
    [self.factory.delegate HTTPServer:self.factory.server didReceiveRequest:request
                          completion:^(SKHTTPResponse *candidate) {
        response = candidate;
        dispatch_semaphore_signal(done);
    }];
    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)), 0);
    XCTAssertNotNil(response, @"%@", request.target);
    return response;
}

- (SKHTTPRequest *)parsedRequestForTarget:(NSString *)target method:(NSString *)method {
    SKHTTPRequestParser *parser = [[SKHTTPRequestParser alloc]
        initWithLimits:(SKHTTPRequestParserLimits){8192, 8256, 32768, 100, 128, 8192}
        allowedMethods:[NSSet setWithObject:method] remoteAddress:@"127.0.0.1"];
    NSString *text = [NSString stringWithFormat:@"%@ %@ HTTP/1.1\r\nHost: localhost\r\n\r\n", method, target];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    [parser consumeBytes:data.bytes length:data.length];
    [parser resumeBody];
    if (parser.state != SKHTTPRequestParserStateComplete) return nil;
    return [parser bufferedRequestWithBody:[NSData data]];
}

- (void)testVerifiedPathsApplyReservedPolicyBeforeRoutingAndMatchCustomTransport {
    self.application.errorHandler.block = ^SKResponse *(SKRequest *request, SKErrorKind kind, NSException *exception) {
        return [SKResponse text:@"reached app" status:418];
    };
    [self startApplication];
    NSArray *reserved = @[@"env", @"server-info", @"server-status", @"actuator/env", @"actuator/configprops",
        @"actuator/heapdump", @"actuator/logfile", @"actuator/mappings", @"actuator/shutdown",
        @"debug/vars", @"debug/pprof", @"debug/pprof/heap", @"nested/id_rsa", @"nested/id_ed25519~",
        @"config/database.yml", @".well-known/.hidden", @"appsettings.test.json", @"nested/file.env.bak"];
    for (NSString *name in reserved) {
        for (NSString *suffix in @[@"", @"/", @"?q=visible"]) {
            NSString *path = [NSString stringWithFormat:@"/%@%@", name.uppercaseString, suffix];
            SKHTTPRequest *parsed = [self parsedRequestForTarget:path method:@"GET"];
            XCTAssertNotNil(parsed);
            SKHTTPResponse *wire = [self responseForHTTPRequest:parsed];
            SKHTTPResponse *custom = [self responseForTarget:path method:@"GET" headers:@{@"Host": @"localhost"}];
            XCTAssertEqual(wire.statusCode, 404, @"%@", path);
            XCTAssertEqual(wire.statusCode, custom.statusCode);
            XCTAssertEqualObjects(wire.body, custom.body);
        }
    }
    for (NSString *method in @[@"GET", @"HEAD", @"POST", @"PUT", @"DELETE", @"PATCH", @"OPTIONS"]) {
        for (NSString *target in @[@"/env", @"/%65nv", @"/debug/%70prof/profile"]) {
            SKHTTPRequest *parsed = [self parsedRequestForTarget:target method:method];
            XCTAssertEqual([self responseForHTTPRequest:parsed].statusCode, 404, @"%@ %@", method, target);
        }
    }
    for (NSString *target in @[@"/debug/pprofile", @"/api/env", @"/envs", @"/.well-known/ok",
                               @"/a?x=/env", @"/caf%C3%A9", @"/actuator/env/other"]) {
        XCTAssertEqual([self responseForHTTPRequest:[self parsedRequestForTarget:target method:@"GET"]].statusCode,
                       418, @"%@", target);
    }
}

- (void)testRetainedApplicationRequestsResolveLazyFieldsAfterParserReuse {
    self.application.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
    self.application.configuration.allowedHosts = [NSSet setWithArray:@[@"a.test", @"b.test"]];
    NSMutableArray<SKRequest *> *saved = [NSMutableArray array];
    [self.application get:@"/account/:id" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        [saved addObject:request];
        completion([SKResponse text:@"ok"]);
    }];
    [self startApplication];
    SKHTTPRequestParser *parser = [[SKHTTPRequestParser alloc]
        initWithLimits:(SKHTTPRequestParserLimits){8192, 8256, 32768, 100, 128, 8192}
        allowedMethods:[NSSet setWithObject:@"GET"] remoteAddress:@"127.0.0.1"];
    NSMutableArray<SKHTTPRequest *> *messages = [NSMutableArray array];
    for (NSString *wire in @[
        @"GET /account/one?q=first HTTP/1.1\r\nHost: b.test\r\nX-Forwarded-Host: a.test\r\n"
         "X-Forwarded-Proto: https\r\nX-Forwarded-For: 192.0.2.1\r\nAuthorization: Bearer old\r\nCookie: id=one\r\n\r\n",
        @"GET /account/denied HTTP/1.1\r\nHost: denied.test\r\n\r\n",
        @"GET /account/two HTTP/1.1\r\nHost: b.test\r\n\r\n"
    ]) {
        NSData *data = [wire dataUsingEncoding:NSUTF8StringEncoding];
        [parser consumeBytes:data.bytes length:data.length];
        [parser resumeBody];
        [messages addObject:[parser bufferedRequestWithBody:[NSData data]]];
        XCTAssertTrue([parser resetForNextRequest]);
    }
    // Route only after recycling all the scratch storage. Read fields even later.
    XCTAssertEqual([self responseForHTTPRequest:messages[0]].statusCode, 200);
    XCTAssertEqual([self responseForHTTPRequest:messages[1]].statusCode, 421);
    XCTAssertEqual([self responseForHTTPRequest:messages[2]].statusCode, 200);
    [messages removeAllObjects];
    XCTAssertEqual(saved.count, 2u);
    SKRequest *first = saved.firstObject, *last = saved.lastObject;
    XCTAssertEqualObjects(last.host, @"b.test");
    XCTAssertEqualObjects(last.clientAddress, @"127.0.0.1");
    XCTAssertEqualObjects(last.scheme, @"http");
    XCTAssertEqualObjects(last.pathParameters[@"id"], @"two");
    XCTAssertEqual(last.queryParameters.count, 0u);
    XCTAssertEqual(last.cookies.count, 0u);
    XCTAssertNil(last.headers[@"Authorization"]);
    XCTAssertEqualObjects([last headerValueForName:@"Authorization"], @"");
    XCTAssertEqualObjects(first.host, @"a.test");
    XCTAssertEqualObjects(first.clientAddress, @"192.0.2.1");
    XCTAssertEqualObjects(first.scheme, @"https");
    XCTAssertEqualObjects(first.pathParameters[@"id"], @"one");
    XCTAssertEqualObjects(first.queryParameters[@"q"], @"first");
    XCTAssertEqualObjects(first.cookies[@"id"], @"one");
    XCTAssertEqualObjects([first headerValueForName:@"authorization"], @"Bearer old");
}

- (void)testVerifiedRoutePrecedenceQueryBoundariesAndLazyDeadline {
    __block SKRequest *saved;
    self.application.configuration.requestTimeout = 30;
    [self.application get:@"/item/:key" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        saved = request;
        completion([SKResponse text:@"first"]);
    }];
    [self.application get:@"/item/value" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"second"]);
    }];
    [self startApplication];
    SKHTTPRequest *literal = [self parsedRequestForTarget:@"/item/value?x=1" method:@"GET"];
    XCTAssertEqualObjects([self responseForHTTPRequest:literal].body, [@"second" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertNil(saved);
    for (NSNumber *size in @[@6, @121, @122, @123, @300]) {
        NSString *key = [@"value" stringByPaddingToLength:size.unsignedIntegerValue withString:@"x" startingAtIndex:0];
        NSString *target = [NSString stringWithFormat:@"/item/%@?x=a%%2Fb?c", key];
        SKHTTPRequest *parsed = [self parsedRequestForTarget:target method:@"GET"];
        NSTimeInterval before = [NSDate timeIntervalSinceReferenceDate];
        SKHTTPResponse *response = [self responseForHTTPRequest:parsed];
        XCTAssertEqualObjects(response.body, [@"first" dataUsingEncoding:NSUTF8StringEncoding]);
        XCTAssertEqualObjects(saved.pathParameters[@"key"], key);
        XCTAssertEqualObjects(saved.queryParameters[@"x"], @"a/b?c");
        XCTAssertEqualObjects(saved.method, @"GET");
        XCTAssertEqualObjects(saved.scheme, @"http");
        XCTAssertFalse(saved.isExpired);
        NSDate *dates[8];
        NSDate *__strong *slots = dates;
        dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) {
            slots[i] = saved.deadline;
        });
        for (NSUInteger i = 0; i < 8; i++) XCTAssertTrue(dates[i] == saved.deadline);
        XCTAssertGreaterThanOrEqual(saved.deadline.timeIntervalSinceReferenceDate, before + 30);
        XCTAssertLessThanOrEqual(saved.deadline.timeIntervalSinceReferenceDate, [NSDate timeIntervalSinceReferenceDate] + 30);
    }
}

- (void)testRacingRouteCompletionsDeliverOneResponse {
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [self.application get:@"/race" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        SKResponse *response = [SKResponse text:@"ok"];
        dispatch_apply(32, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
            completion(response);
        });
        dispatch_semaphore_signal(finished);
    }];
    [self startApplication];
    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:@"GET" target:@"/race"
        headers:@{@"Host": @"localhost"} body:[NSData data] HTTPMajorVersion:1 HTTPMinorVersion:1
        remoteAddress:@"127.0.0.1"];
    __block NSUInteger deliveries = 0;
    [self.factory.delegate HTTPServer:self.factory.server didReceiveRequest:request
        completion:^(SKHTTPResponse *response) {
            @synchronized (request) { deliveries++; }
        }];
    XCTAssertEqual(dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)), 0);
    XCTAssertEqual(deliveries, 1u);
}

- (void)testAsyncRouteCompletesAfterReturningAndCookieMiddlewareUnwindsResponse {
    NSMutableData *secret = [NSMutableData dataWithLength:32];
    memset(secret.mutableBytes, 0x5a, secret.length);
    SKCookieSessionMiddleware *sessions = [[SKCookieSessionMiddleware alloc] initWithSecret:secret];
    [self.application useMiddleware:sessions];
    [self.application get:@"/async" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            request.session[@"ready"] = @YES;
            completion([SKResponse text:@"async-ok"]);
        });
    }];
    [self startApplication];
    SKHTTPResponse *response = [self responseForTarget:@"/async" method:@"GET" headers:@{}];
    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects([[NSString alloc] initWithData:response.body encoding:NSUTF8StringEncoding], @"async-ok");
    XCTAssertEqual(response.setCookieHeaderValues.count, (NSUInteger)1);
}

- (void)testWebSocketOriginPolicyRejectsDisallowedBrowserOriginBeforeUpgradeHandler {
    self.application.webSocketOriginPolicy =
        [SKOriginPolicy policyWithAllowedOrigins:[NSSet setWithObject:@"https://app.example.com"]];
    __block NSUInteger upgradeCalls = 0;
    [self.application webSocket:@"/:channel"
                      onUpgrade:^(SKRequest *request, SKWebSocketRouteUpgradeCompletion decision) {
        XCTFail(@"Parameter route must not shadow the literal upgrade");
        decision(NO, nil, nil);
    } onOpen:nil onMessage:^(SKRequest *request, SKWebSocket *socket,
                             SKWebSocketMessage *message, void (^consumed)(void)) {
        consumed();
    } onClose:nil];
    [self.application webSocket:@"/events"
                      onUpgrade:^(SKRequest *request, SKWebSocketRouteUpgradeCompletion decision) {
        (void)request;
        upgradeCalls += 1;
        decision(YES, nil, nil);
    } onOpen:nil onMessage:^(SKRequest *request, SKWebSocket *socket,
                             SKWebSocketMessage *message, void (^consumed)(void)) {
        (void)request; (void)socket; (void)message;
        consumed();
    } onClose:nil];
    [self startApplication];

    SKHTTPRequest *rejectedRequest = [[SKHTTPRequest alloc]
        initWithMethod:@"GET" target:@"/events"
        headers:@{ @"Host": @"app.example.com", @"Origin": @"https://evil.example" }
        body:[NSData data] HTTPMajorVersion:1 HTTPMinorVersion:1 remoteAddress:@"127.0.0.1"];
    __block BOOL rejectedAccepted = YES;
    __block SKHTTPResponse *rejection = nil;
    [self.factory.delegate HTTPServer:self.factory.server
           didReceiveWebSocketUpgrade:rejectedRequest
                           completion:^(BOOL accepted, NSString *subprotocol,
                                        SKHTTPResponse *rejectionResponse) {
        (void)subprotocol;
        rejectedAccepted = accepted;
        rejection = rejectionResponse;
    }];
    XCTAssertFalse(rejectedAccepted);
    XCTAssertEqual(rejection.statusCode, 403);
    XCTAssertEqual(upgradeCalls, (NSUInteger)0);

    SKHTTPRequest *allowedRequest = [[SKHTTPRequest alloc]
        initWithMethod:@"GET" target:@"/events"
        headers:@{ @"Host": @"app.example.com", @"Origin": @"https://app.example.com" }
        body:[NSData data] HTTPMajorVersion:1 HTTPMinorVersion:1 remoteAddress:@"127.0.0.1"];
    __block BOOL allowedAccepted = NO;
    dispatch_semaphore_t allowedDone = dispatch_semaphore_create(0);
    [self.factory.delegate HTTPServer:self.factory.server
           didReceiveWebSocketUpgrade:allowedRequest
                           completion:^(BOOL accepted, NSString *subprotocol,
                                        SKHTTPResponse *rejectionResponse) {
        (void)subprotocol; (void)rejectionResponse;
        allowedAccepted = accepted;
        dispatch_semaphore_signal(allowedDone);
    }];
    XCTAssertEqual(dispatch_semaphore_wait(allowedDone, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)), 0);
    XCTAssertTrue(allowedAccepted);
    XCTAssertEqual(upgradeCalls, (NSUInteger)1);
}

- (NSString *)createStaticFixture {
    self.fixtureDirectory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSString *root = [self.fixtureDirectory stringByAppendingPathComponent:@"public"];
    NSFileManager *manager = NSFileManager.defaultManager;
    for (NSString *directory in @[ root, [root stringByAppendingPathComponent:@"nested"],
                                  [root stringByAppendingPathComponent:@".private"],
                                  [self.fixtureDirectory stringByAppendingPathComponent:@"public-sibling"] ]) {
        XCTAssertTrue([manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil]);
    }
    NSDictionary *files = @{
        @"public/index.html": @"PUBLIC INDEX", @"public/nested/index.html": @"NESTED INDEX",
        @"public/hello world.txt": @"PUBLIC SPACE", @"public/.secret": @"PRIVATE CONTENT",
        @"public/.private/index.html": @"PRIVATE CONTENT", @"outside.txt": @"PRIVATE CONTENT",
        @"public-sibling/secret.txt": @"PRIVATE CONTENT", @"public/100%.txt": @"LITERAL PERCENT", @"public/café.txt": @"UNICODE FILE",
        @"public/file..txt": @"DOTTED FILE"
    };
    for (NSString *path in files) {
        XCTAssertTrue([files[path] writeToFile:[self.fixtureDirectory stringByAppendingPathComponent:path]
                                   atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    }
    NSDictionary *links = @{
        @"outside-link": @"../outside.txt", @"sibling-link": @"../public-sibling",
        @"hidden-link": @".secret", @"hidden-directory-link": @".private",
        @"public-link": @"nested"
    };
    for (NSString *name in links) {
        XCTAssertTrue([manager createSymbolicLinkAtPath:[root stringByAppendingPathComponent:name]
                                   withDestinationPath:links[name] error:nil]);
    }
    [self.application serveStaticFilesFromDirectory:root atPathPrefix:@"/assets"];
    return root;
}

- (void)testCustomTransportRejectsStrictPathCorpusBeforeMiddleware {
    SKAuthorizationMiddlewareForTests *middleware = [[SKAuthorizationMiddlewareForTests alloc] init];
    [self.application useMiddleware:middleware];
    [self.application get:@"/:first/:second" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        XCTFail(@"Invalid path reached a route handler");
        completion([SKResponse text:@"unexpected"]);
    }];
    [self startApplication];
    for (NSString *target in SKRejectedPathCases()) {
        if ([target isEqualToString:@"/a?query"]) continue;
        XCTAssertEqual([self responseForTarget:target method:@"GET" headers:@{}].statusCode, 400, @"%@", target);
    }
    XCTAssertEqual(middleware.calls, (NSUInteger)0);
    // Query data does not inherit path traversal restrictions.
    XCTAssertEqual([self responseForTarget:@"/safe?next=../../a%2fb" method:@"GET" headers:@{}].statusCode, 401);
    XCTAssertEqual(middleware.calls, (NSUInteger)1);
}

- (void)testReservedSensitivePathsAlwaysReturnPlain404BeforeApplicationCode {
    SKAuthorizationMiddlewareForTests *middleware = [[SKAuthorizationMiddlewareForTests alloc] init];
    [self.application useMiddleware:middleware];
    __block NSUInteger routeCalls = 0;
    __block NSUInteger webSocketUpgradeCalls = 0;
    for (NSString *path in @[ @"/env", @"/.env", @"/aws.env", @"/wp-config.php" ]) {
        [self.application get:path asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            (void)request;
            routeCalls += 1;
            completion([SKResponse text:@"PRIVATE CONTENT"]);
        }];
    }
    [self.application get:@"/.well-known/acme-challenge/:token" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        (void)request;
        completion([SKResponse text:@"well-known-ok"]);
    }];
    [self.application get:@"/api/env" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        (void)request;
        completion([SKResponse text:@"api-env-ok"]);
    }];
    [self.application webSocket:@"/debug/pprof/:name"
                      onUpgrade:^(SKRequest *request, SKWebSocketRouteUpgradeCompletion decision) {
        (void)request;
        webSocketUpgradeCalls += 1;
        decision(YES, nil, nil);
    } onOpen:nil onMessage:^(SKRequest *request, SKWebSocket *socket,
                             SKWebSocketMessage *message, void (^consumed)(void)) {
        (void)request; (void)socket; (void)message;
        consumed();
    } onClose:nil];
    self.application.errorHandler.block = ^SKResponse *(SKRequest *request, SKErrorKind kind,
                                                         NSException *exception) {
        (void)request; (void)kind; (void)exception;
        return [SKResponse text:@"CUSTOM ERROR BODY" status:418];
    };
    [self startApplication];

    NSArray<NSString *> *blockedTargets = @[
        @"/env", @"/%65nv", @"/.env", @"/.ENV", @"/%2eenv", @"/.env.production",
        @"/.env.production.bak", @"/aws.env", @"/nested/config.env.old",
        @"/.git/config", @"/nested/.svn/entries", @"/.aws/credentials", @"/.ssh/id_rsa",
        @"/wp-config.php", @"/wp-config.php.bak", @"/config/master.key",
        @"/config/credentials.yml.enc", @"/appsettings.Production.json",
        @"/application-prod.properties", @"/docker-compose.yml", @"/secrets.yaml.old",
        @"/actuator/env", @"/debug/pprof/heap", @"/debug/vars", @"/server-status?auto"
    ];
    for (NSString *target in blockedTargets) {
        SKHTTPResponse *response = [self responseForTarget:target method:@"GET" headers:@{}];
        XCTAssertEqual(response.statusCode, 404, @"%@", target);
        XCTAssertEqualObjects([[NSString alloc] initWithData:response.body
                                                    encoding:NSUTF8StringEncoding],
                              @"Not Found", @"%@", target);
    }
    for (NSString *method in @[ @"GET", @"HEAD", @"POST", @"PUT", @"PATCH", @"DELETE", @"OPTIONS" ]) {
        XCTAssertEqual([self responseForTarget:@"/.env?download=1" method:method headers:@{}].statusCode,
                       404, @"%@", method);
    }
    XCTAssertEqual(routeCalls, (NSUInteger)0);
    XCTAssertEqual(middleware.calls, (NSUInteger)0);

    SKHTTPRequest *streamingRequest = [[SKHTTPRequest alloc]
        initStreamingWithMethod:@"POST" target:@"/uploads/aws.env"
        headers:@{ @"Content-Type": @"application/octet-stream", @"Content-Length": @"10" }
        declaredBodyLength:10 HTTPMajorVersion:1 HTTPMinorVersion:1 remoteAddress:@"127.0.0.1"];
    __block SKHTTPRequestBodyAdmissionDisposition disposition = SKHTTPRequestBodyAdmissionBuffer;
    __block SKHTTPResponse *streamingRejection = nil;
    [self.factory.delegate HTTPServer:self.factory.server
             didReceiveRequestHeaders:streamingRequest
                           completion:^(SKHTTPRequestBodyAdmissionDisposition candidate,
                                        id<SKHTTPRequestBodyReceiver> receiver,
                                        unsigned long long maximumBodyBytes,
                                        SKHTTPResponse *rejectionResponse) {
        (void)receiver; (void)maximumBodyBytes;
        disposition = candidate;
        streamingRejection = rejectionResponse;
    }];
    XCTAssertEqual(disposition, SKHTTPRequestBodyAdmissionReject);
    XCTAssertEqual(streamingRejection.statusCode, 404);

    SKHTTPRequest *upgradeRequest = [[SKHTTPRequest alloc]
        initWithMethod:@"GET" target:@"/debug/pprof/heap" headers:@{}
        body:[NSData data] HTTPMajorVersion:1 HTTPMinorVersion:1 remoteAddress:@"127.0.0.1"];
    __block BOOL accepted = YES;
    __block SKHTTPResponse *upgradeRejection = nil;
    [self.factory.delegate HTTPServer:self.factory.server
           didReceiveWebSocketUpgrade:upgradeRequest
                           completion:^(BOOL candidate, NSString *subprotocol,
                                        SKHTTPResponse *rejectionResponse) {
        (void)subprotocol;
        accepted = candidate;
        upgradeRejection = rejectionResponse;
    }];
    XCTAssertFalse(accepted);
    XCTAssertEqual(upgradeRejection.statusCode, 404);
    XCTAssertEqual(webSocketUpgradeCalls, (NSUInteger)0);

    NSDictionary *authorized = @{ @"Authorization": @"Bearer secret" };
    XCTAssertEqual([self responseForTarget:@"/.well-known/acme-challenge/token"
                                    method:@"GET" headers:authorized].statusCode, 200);
    XCTAssertEqual([self responseForTarget:@"/api/env" method:@"GET"
                                   headers:authorized].statusCode, 200);
}

- (void)testStaticTraversalCorpusCannotReadOutsideRootOrHiddenFiles {
    [self createStaticFixture];
    [self startApplication];
    NSDictionary<NSNumber *, NSArray *> *targetsByStatus = @{
        @400: @[
            @"/../../", @"/assets/../../outside.txt", @"/assets/../outside.txt",
            @"/assets/%2e%2e/outside.txt", @"/assets/%2E%2E/outside.txt",
            @"/assets/.%2e/outside.txt", @"/assets/%2e./outside.txt",
            @"/assets/%2e%2e%2foutside.txt", @"/assets/nested%2f..%2f..%2foutside.txt",
            @"/assets/%252e%252e/outside.txt", @"/assets/%252e%252e%252foutside.txt",
            @"/assets/..%5coutside.txt", @"/assets/%2e%2e%5coutside.txt",
            @"/assets/%c0%ae%c0%ae%c0%afoutside.txt", @"/assets/nested/../.secret",
            @"/assets/nested/./index.html", @"/assets%2f..%2foutside.txt", @"/assets/nested%2findex.html",
            @"/assets/%252e%252e.txt"
        ],
        @404: @[
            @"/assets/%ef%bc%8e%ef%bc%8e/outside.txt", @"/assets/.secret", @"/assets/%2esecret",
            @"/assets/.private/", @"/assets/%2eprivate/index.html", @"/assets/outside-link",
            @"/assets/sibling-link/secret.txt", @"/assets-sibling/secret.txt", @"/ASSETS/.secret",
            @"/assets/..;/outside.txt", @"/assets/.secret;ignored", @"/assets/.secret%20",
            @"/assets/missing?file=../outside.txt", @"/assets/.secret?file=index.html"
        ]
    };
    for (NSNumber *status in targetsByStatus) {
        for (NSString *target in targetsByStatus[status]) {
            SKHTTPResponse *response = [self responseForTarget:target method:@"GET" headers:@{}];
            XCTAssertEqual(response.statusCode, status.integerValue, @"%@", target);
            XCTAssertFalse([[[NSString alloc] initWithData:response.body encoding:NSUTF8StringEncoding]
                            containsString:@"PRIVATE CONTENT"], @"%@", target);
        }
    }
}

- (void)testStaticServingDecodesOnceAndPreservesValidFiles {
    [self createStaticFixture];
    [self startApplication];
    NSDictionary *targets = @{
        @"/assets": @"PUBLIC INDEX", @"/assets/": @"PUBLIC INDEX",
        @"/assets/nested/": @"NESTED INDEX",
        @"/assets/public-link/index.html": @"NESTED INDEX",
        @"/assets/hello%20world.txt": @"PUBLIC SPACE",
        @"/assets/100%25.txt": @"LITERAL PERCENT", @"/assets/caf%C3%A9.txt": @"UNICODE FILE",
        @"/assets/file..txt": @"DOTTED FILE",
        @"/assets/index.html?next=../../outside.txt": @"PUBLIC INDEX"
    };
    for (NSString *target in targets) {
        SKHTTPResponse *response = [self responseForTarget:target method:@"GET" headers:@{}];
        XCTAssertEqual(response.statusCode, 200, @"%@", target);
        XCTAssertEqualObjects([[NSString alloc] initWithData:response.body encoding:NSUTF8StringEncoding], targets[target]);
    }
    for (NSString *method in @[ @"HEAD", @"POST", @"PUT", @"DELETE", @"OPTIONS" ]) {
        XCTAssertEqual([self responseForTarget:@"/assets/index.html" method:method headers:@{}].statusCode, 404);
    }
}

- (void)testRejectsHiddenFileAndDirectorySymlinkTargets {
    [self createStaticFixture];
    [self startApplication];
    for (NSString *target in @[ @"/assets/hidden-link", @"/assets/hidden-directory-link/" ]) {
        SKHTTPResponse *response = [self responseForTarget:target method:@"GET" headers:@{}];
        XCTAssertEqual(response.statusCode, 404, @"%@ must not expose hidden content", target);
        XCTAssertFalse([[[NSString alloc] initWithData:response.body encoding:NSUTF8StringEncoding]
                        containsString:@"PRIVATE CONTENT"]);
    }
}

- (void)testRouteGroupAuthorizationCannotBeBypassedByPathOrMethodVariants {
    SKAuthorizationMiddlewareForTests *authorization = [[SKAuthorizationMiddlewareForTests alloc] init];
    __block NSUInteger handlerCalls = 0;
    [self.application registerRoutesWithPrefix:@"/admin" middleware:@[ authorization ] routes:^(SKRouteGroup *routes) {
        [routes get:@"/dashboard" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            handlerCalls++;
            completion([SKResponse text:@"PRIVATE CONTENT"]);
        }];
    }];
    [self startApplication];
    for (NSString *target in @[ @"/admin/dashboard", @"/admin/dashboard/", @"/admin/dashboard?role=admin",
                               @"/admin/dashboard?_method=POST" ]) {
        XCTAssertEqual([self responseForTarget:target method:@"GET" headers:@{}].statusCode, 401, @"%@", target);
    }
    for (NSString *target in @[ @"/../../admin/dashboard", @"/public/../admin/dashboard",
        @"/admin/./dashboard", @"/admin/%2e/dashboard", @"/admin%2fdashboard",
        @"/admin//dashboard", @"/admin/dashboard//" ]) {
        XCTAssertEqual([self responseForTarget:target method:@"GET" headers:@{}].statusCode, 400, @"%@", target);
    }
    for (NSString *target in @[ @"/%61dmin/dashboard", @"/Admin/dashboard", @"/admin/dashboard;ignored",
        @"/admin/dashboard.json", @"/admin/dashboard%3fignored", @"/admin/dashboard%23ignored" ]) {
        XCTAssertEqual([self responseForTarget:target method:@"GET" headers:@{}].statusCode, 404, @"%@", target);
    }
    for (NSString *method in @[ @"POST", @"PUT", @"PATCH", @"DELETE", @"HEAD", @"OPTIONS" ]) {
        XCTAssertEqual([self responseForTarget:@"/admin/dashboard" method:method
                                      headers:@{ @"X-HTTP-Method-Override": @"GET" }].statusCode, 404);
    }
    XCTAssertEqual(handlerCalls, (NSUInteger)0);
    XCTAssertEqual([self responseForTarget:@"/admin/dashboard" method:@"GET"
                                  headers:@{ @"Authorization": @"Bearer secret" }].statusCode, 200);
    XCTAssertEqual(handlerCalls, (NSUInteger)1);
}

- (void)testStaticReadLimitAndNonregularFilesAreRejectedAtApplicationBoundary {
    NSString *root = [self createStaticFixture];
    self.application.configuration.maxAggregateResponseBytes = 1024;
    NSData *atLimit = [NSMutableData dataWithLength:1024];
    NSData *overLimit = [NSMutableData dataWithLength:1025];
    XCTAssertTrue([atLimit writeToFile:[root stringByAppendingPathComponent:@"at-limit.bin"] atomically:YES]);
    XCTAssertTrue([overLimit writeToFile:[root stringByAppendingPathComponent:@"over-limit.bin"] atomically:YES]);
    XCTAssertEqual(mkfifo([root stringByAppendingPathComponent:@"pipe"].fileSystemRepresentation, 0600), 0);
    [self startApplication];
    XCTAssertEqual([self responseForTarget:@"/assets/over-limit.bin" method:@"GET" headers:@{}].statusCode, 503);
    XCTAssertEqual([self responseForTarget:@"/assets/pipe" method:@"GET" headers:@{}].statusCode, 404);
    // Mock transport proves rejection happens inside static serving, not later in the HTTP transport.
    SKHTTPResponse *response = [self responseForTarget:@"/assets/at-limit.bin" method:@"GET" headers:@{}];
    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqual(response.body.length, (NSUInteger)1024);
    XCTAssertEqual([self responseForTarget:@"/assets/index.html" method:@"GET" headers:@{}].statusCode, 200);
}

- (void)testWellKnownAndUnicodeRoutesRemainUsable {
    for (NSString *path in @[ @"/.well-known/acme-challenge/:token", @"/caf%C3%A9", @"/file..txt" ]) {
        [self.application get:path asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse text:@"ok"]);
        }];
    }
    [self startApplication];
    for (NSString *target in @[ @"/.well-known/acme-challenge/abc", @"/caf%C3%A9", @"/file..txt" ]) {
        XCTAssertEqual([self responseForTarget:target method:@"GET" headers:@{}].statusCode, 200, @"%@", target);
    }
}

- (void)testCustomTransportCanDispatchExplicitOptionsAsteriskRoute {
    __block NSUInteger calls = 0;
    [self.application.router addRoute:[[SKRoute alloc] initWithMethod:@"OPTIONS" pathPattern:@"*"
        asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            calls++;
            XCTAssertEqualObjects(request.path, @"*");
            completion([SKResponse text:@"options"]);
        }]];
    [self startApplication];
    XCTAssertEqual([self responseForTarget:@"*" method:@"OPTIONS" headers:@{}].statusCode, 200);
    XCTAssertEqual([self responseForTarget:@"*" method:@"GET" headers:@{}].statusCode, 400);
    XCTAssertEqual(calls, (NSUInteger)1);
}

@end
