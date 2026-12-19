#import <XCTest/XCTest.h>

#import <DatabaseKit/DatabaseKit.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitTesting/ServerKitTesting.h>

@interface SKTestingAuthenticationMiddleware : NSObject <SKMiddleware>
@end

@implementation SKTestingAuthenticationMiddleware
- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    if ([request bearerToken].length == 0) {
        completion([SKResponse text:@"Unauthorized" status:401]);
        return;
    }
    next(request, completion);
}
@end

@interface ServerKitTestingTests : XCTestCase
@end

@implementation ServerKitTestingTests

- (void)testHostAuthorizationReusesPolicyButPreservesEachRequestAuthority {
    SKApplication *app = [SKApplication application];
    app.configuration.logRequests = NO;
    app.configuration.logOperationalEvents = NO;
    app.configuration.allowedHosts = [NSSet setWithArray:@[@"*.Example.org.", @"api.example.net:443", @"[::1]"]];
    app.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
    [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:request.host]);
    }];

    SKTestResponse *response = [app GET:@"/" headers:@{@"host": @"API.Example.NET.:8443"}];
    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(response.bodyString, @"API.Example.NET.:8443");
    response = [app GET:@"/" headers:@{@"Host": @"internal", @"x-forwarded-host": @" A.Example.org:80 "}];
    XCTAssertEqualObjects(response.bodyString, @"A.Example.org:80");
    XCTAssertEqual([app GET:@"/" headers:@{@"Host": @"[::1]:8080"}].statusCode, 200);
    XCTAssertEqual([app GET:@"/" headers:@{@"Host": @"example.org"}].statusCode, 421);
    XCTAssertEqual([app GET:@"/" headers:@{@"Host": @"otherexample.org"}].statusCode, 421);
    XCTAssertEqual([app GET:@"/" headers:@{@"Host": @"api.example.net:65536"}].statusCode, 400);
    XCTAssertEqual([app GET:@"/" headers:@{@"Host": @"api.example.net\0suffix"}].statusCode, 400);
}

- (void)testInvalidAllowedHostPatternsDoNotDisableAuthorization {
    SKApplication *app = [SKApplication application];
    app.configuration.logOperationalEvents = NO;
    app.configuration.allowedHosts = [NSSet setWithObject:@"not a host"];
    XCTAssertEqual([app GET:@"/"].statusCode, 421);
}

- (void)testGETUsesTheRealRouterAndPathParameters {
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    [app get:@"/users/:id" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse json:@{ @"id": request.pathParameters[@"id"] ?: @"" }]);
    }];

    SKTestResponse *response = [app GET:@"/users/123"];

    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(response.JSONBody, (@{ @"id": @"123" }));
}

- (void)testFirstRequestRunsWorkerStartupBeforeRoutesFreeze {
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    [app onWorkerStart:^(SKWorker *worker) {
        [app get:@"/worker" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse json:@{ @"index": @(worker.index),
                                           @"count": @(worker.count) }]);
        }];
    }];

    SKTestResponse *response = [app GET:@"/worker"];

    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(response.JSONBody, (@{ @"index": @0, @"count": @1 }));
}

- (void)testMissingAuthenticationHeaderIsRejectedByMiddleware {
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    SKTestingAuthenticationMiddleware *authentication = [[SKTestingAuthenticationMiddleware alloc] init];
    [app useMiddleware:authentication];
    [app get:@"/private" asyncHandler:^(__unused SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"secret"]);
    }];

    SKTestResponse *response = [app GET:@"/private"];

    XCTAssertEqual(response.statusCode, 401);
}

- (void)testPOSTSerializesJSONBody {
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    [app post:@"/users" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse json:request.JSONBodyObject ?: @{} status:201]);
    }];

    SKTestResponse *response = [app POST:@"/users"
                                    JSON:@{ @"name": @"Stephen", @"email": @"test@example.com" }];

    XCTAssertEqual(response.statusCode, 201);
    XCTAssertEqualObjects([response.JSONBody objectForKey:@"name"], @"Stephen");
}

- (void)testMockDatabaseReturnsRowsAndRecordsExecution {
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    SKMockDatabase *database = [[SKMockDatabase alloc] init];
    [database whenQuery:@"SELECT * FROM users WHERE id = $1"
              returnRows:@[ @{ @"id": @"123", @"name": @"Stephen" } ]];
    app.database = database;
    [app get:@"/users/:id" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        NSError *error = nil;
        DBKResult *result = [app.database execute:@"SELECT * FROM users WHERE id = $1"
                                       parameters:@[ request.pathParameters[@"id"] ?: @"" ]
                                            error:&error];
        if (result == nil) {
            completion([SKResponse text:error.localizedDescription status:500]);
            return;
        }
        completion([SKResponse json:result.rows.firstObject.values]);
    }];

    SKTestResponse *response = [app GET:@"/users/123"];

    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects([response.JSONBody objectForKey:@"name"], @"Stephen");
    XCTAssertEqual([database executionCountForQuery:@"SELECT * FROM users WHERE id = $1"], (NSUInteger)1);
    XCTAssertEqualObjects(database.executedQueries.firstObject.parameters, (@[ @"123" ]));
}

@end
