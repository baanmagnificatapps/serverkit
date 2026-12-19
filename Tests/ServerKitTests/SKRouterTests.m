#import <XCTest/XCTest.h>
#import "SKPathSecurityTestCases.h"
#import <ServerKit/ServerKit.h>

@interface SKRequest (RouterTests)
- (void)sk_prepareParametersForRoute:(SKRoute *)route query:(NSString *)query;
@end

@interface SKRouterTests : XCTestCase
@end

@implementation SKRouterTests

- (SKRoute *)routeWithPattern:(NSString *)pattern {
    return [[SKRoute alloc] initWithMethod:@"GET"
                               pathPattern:pattern
                              asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
                                       completion([SKResponse text:@"ok"]);
                                   }];
}

- (void)testMatchesLiteralRootPath {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/"]];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    SKRoute *route = [router routeForMethod:@"GET" path:@"/" parameters:params];
    XCTAssertNotNil(route);
    XCTAssertEqual(params.count, (NSUInteger)0);
}

- (void)testExtractsPathParameter {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/hello/:name"]];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    SKRoute *route = [router routeForMethod:@"GET" path:@"/hello/world" parameters:params];
    XCTAssertNotNil(route);
    XCTAssertEqualObjects(params[@"name"], @"world");
}

- (void)testExtractsMultipleParameters {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/users/:id/posts/:postId"]];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    SKRoute *route = [router routeForMethod:@"GET" path:@"/users/42/posts/7" parameters:params];
    XCTAssertNotNil(route);
    XCTAssertEqualObjects(params[@"id"], @"42");
    XCTAssertEqualObjects(params[@"postId"], @"7");
}

- (void)testMatchedParametersAgreeAcrossDirectFrozenAndLazyReads {
    NSArray *cases = @[
        @[@"/:name", @"/a", @{@"name": @"a"}],
        @[@"files/:file/download/", @"/files/caf%C3%A9/download", @{@"file": @"caf%C3%A9"}],
        @[@"/:id/posts", @"/42/posts/", @{@"id": @"42"}],
        @[@"/:first/:last", @"/a/b%20c/", @{@"first": @"a", @"last": @"b%20c"}],
        @[@"/a/:x/b/c/:y/:z/end", @"/a/1/b/c/long/3/end/", @{@"x": @"1", @"y": @"long", @"z": @"3"}],
        @[@"/:id/other/:id", @"/first/other/last", @{@"id": @"last"}]
    ];
    for (NSArray *item in cases) {
        SKRoute *route = [self routeWithPattern:item[0]];
        NSString *path = item[1];
        NSDictionary *expected = item[2];
        NSMutableDictionary *params = [@{@"old": @"value"} mutableCopy];
        XCTAssertTrue([route matchesPath:path parameters:params]);
        XCTAssertEqualObjects(params, expected);

        SKRouter *router = [SKRouter new];
        [router addRoute:route];
        [router freeze];
        [params removeAllObjects];
        XCTAssertEqual([router routeForMethod:@"GET" path:path parameters:params], route);
        XCTAssertEqualObjects(params, expected);

        SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET" path:path pathParameters:@{}];
        [request sk_prepareParametersForRoute:route query:@""];
        NSDictionary *first = request.pathParameters;
        XCTAssertEqualObjects(first, expected);
        XCTAssertFalse([first isKindOfClass:[NSMutableDictionary class]]);
        XCTAssertEqual(request.pathParameters, first);
    }
}

- (void)testNoMatchReturnsNil {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/hello/:name"]];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    XCTAssertNil([router routeForMethod:@"GET" path:@"/goodbye/world" parameters:params]);
    XCTAssertNil([router routeForMethod:@"GET" path:@"/hello" parameters:params]);
}

- (void)testMethodMustMatch {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/hello/:name"]];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    XCTAssertNil([router routeForMethod:@"POST" path:@"/hello/world" parameters:params]);
}

- (void)testTrailingSlashIsNormalized {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/hello/:name"]];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    SKRoute *route = [router routeForMethod:@"GET" path:@"/hello/world/" parameters:params];
    XCTAssertNotNil(route);
    XCTAssertEqualObjects(params[@"name"], @"world");
}

- (void)testFrozenRouterStillMatches {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/hello/:name"]];
    [router freeze];

    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    SKRoute *route = [router routeForMethod:@"GET" path:@"/hello/world" parameters:params];
    XCTAssertNotNil(route);
    XCTAssertEqualObjects(params[@"name"], @"world");
}

- (void)testFrozenRouterRejectsNewRoutes {
    SKRouter *router = [[SKRouter alloc] init];
    [router freeze];

    XCTAssertThrowsSpecificNamed([router addRoute:[self routeWithPattern:@"/late"]],
                                 NSException,
                                 NSInternalInconsistencyException);
}

- (void)testTraversalAndCanonicalizationVariantsDoNotSelectLiteralProtectedRoute {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/"]];
    [router addRoute:[self routeWithPattern:@"/admin"]];
    [router freeze];
    NSArray<NSString *> *paths = @[
        @"/../../", @"/..", @"/./admin", @"/public/../admin", @"/admin/..",
        @"/%2e%2e/%2e%2e/", @"/public/%2E%2e/admin", @"/public/.%2e/admin",
        @"/public/%2e./admin", @"/public/%252e%252e/admin", @"/%61dmin",
        @"/%2fadmin", @"/public%2f..%2fadmin", @"/public%5c..%5cadmin",
        @"/admin//", @"/Admin", @"/admin;ignored", @"/admin.json",
        @"/admin%00", @"/admin%3fignored", @"/admin%23ignored",
        @"/admin?ignored", @"/admin#ignored", @"/admin/extra",
        @"/public/%c0%ae%c0%ae/admin", @"/public/%ef%bc%8e%ef%bc%8e/admin"
    ];
    for (NSString *path in paths) {
        NSMutableDictionary *parameters = [@{ @"stale": @"value" } mutableCopy];
        XCTAssertNil([router routeForMethod:@"GET" path:path parameters:parameters], @"%@", path);
        XCTAssertEqual(parameters.count, (NSUInteger)0, @"%@", path);
    }
}

- (void)testStrictPolicyRejectsDangerousPathsEvenForParameterRoutes {
    SKRouter *router = [[SKRouter alloc] init];
    SKRoute *one = [self routeWithPattern:@"/:value"];
    [router addRoute:one];
    [router addRoute:[self routeWithPattern:@"/:first/:second"]];
    for (NSString *path in SKRejectedPathCases()) {
        NSMutableDictionary *parameters = [@{ @"stale": @"value" } mutableCopy];
        XCTAssertNil([router routeForMethod:@"GET" path:path parameters:parameters], @"%@", path);
        XCTAssertEqual(parameters.count, (NSUInteger)0);
        XCTAssertFalse([one matchesPath:path parameters:parameters], @"%@", path);
        XCTAssertEqual(parameters.count, (NSUInteger)0);
    }
}

- (void)testStrictPolicyPreservesLegitimatePathsAndEncodedParameters {
    for (NSString *path in SKAcceptedPathCases()) {
        SKRouter *router = [[SKRouter alloc] init];
        SKRoute *literal = [self routeWithPattern:path];
        [router addRoute:literal];
        XCTAssertEqual([router routeForMethod:@"GET" path:path parameters:[NSMutableDictionary dictionary]], literal, @"%@", path);
    }
    SKRoute *route = [self routeWithPattern:@"/files/:name"];
    for (NSString *value in @[ @"report.pdf", @".well-known", @"file..txt", @"a%20b", @"caf%C3%A9", @"100%25.txt" ]) {
        NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
        XCTAssertTrue([route matchesPath:[@"/files/" stringByAppendingString:value] parameters:parameters]);
        XCTAssertEqualObjects(parameters[@"name"], value);
    }
}

- (void)testOnlyExplicitOptionsAsteriskRouteMatchesAsteriskTarget {
    SKRouter *router = [[SKRouter alloc] init];
    SKAsyncRouteHandler handler = ^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@"options"]);
    };
    [router addRoute:[[SKRoute alloc] initWithMethod:@"OPTIONS" pathPattern:@"/:name" asyncHandler:handler]];
    SKRoute *options = [[SKRoute alloc] initWithMethod:@"OPTIONS" pathPattern:@"*" asyncHandler:handler];
    [router addRoute:options];
    SKRoute *invalid = [[SKRoute alloc] initWithMethod:@"GET" pathPattern:@"*" asyncHandler:handler];
    [router addRoute:invalid];
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    XCTAssertEqual([router routeForMethod:@"OPTIONS" path:@"*" parameters:parameters], options);
    XCTAssertEqual(parameters.count, (NSUInteger)0);
    XCTAssertNil([router routeForMethod:@"GET" path:@"*" parameters:parameters]);
    XCTAssertFalse([invalid matchesPath:@"*" parameters:parameters]);
}

- (void)testRoutingDoesNotTreatRegexMetacharactersOrSuffixesAsWildcards {
    SKRouter *router = [[SKRouter alloc] init];
    SKRoute *literal = [self routeWithPattern:@"/file.*"];
    [router addRoute:literal];
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    XCTAssertEqual([router routeForMethod:@"GET" path:@"/file.*" parameters:parameters], literal);
    XCTAssertNil([router routeForMethod:@"GET" path:@"/file.secret" parameters:parameters]);
    XCTAssertNil([router routeForMethod:@"GET" path:@"/file.*/secret" parameters:parameters]);
}

- (void)testMethodIsolationAndParameterCleanupAfterPartialMatch {
    SKRouter *router = [[SKRouter alloc] init];
    [router addRoute:[self routeWithPattern:@"/:id/private"]];
    SKRoute *publicRoute = [self routeWithPattern:@"/public/:name"];
    [router addRoute:publicRoute];
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    XCTAssertEqual([router routeForMethod:@"GET" path:@"/public/report" parameters:parameters], publicRoute);
    XCTAssertEqualObjects(parameters, (@{ @"name": @"report" }));
    for (NSString *method in @[ @"POST", @"PUT", @"PATCH", @"DELETE", @"HEAD", @"OPTIONS", @"TRACE", @"CONNECT" ]) {
        parameters[@"stale"] = @"value";
        XCTAssertNil([router routeForMethod:method path:@"/public/report" parameters:parameters], @"%@", method);
        XCTAssertEqual(parameters.count, (NSUInteger)0);
    }
    XCTAssertNil([router routeForMethod:@"GET" path:@"/someone/missing" parameters:parameters]);
    XCTAssertEqual(parameters.count, (NSUInteger)0);
}

- (void)testEquivalentPatternsFailDuringRegistration {
    SKRouter *router = [SKRouter new];
    [router addRoute:[self routeWithPattern:@"/users/:id"]];
    XCTAssertThrowsSpecificNamed([router addRoute:[self routeWithPattern:@"/users/:name/"]],
                                 NSException, NSInvalidArgumentException);
    [router addRoute:[self routeWithPattern:@"/users/admin"]];
    XCTAssertThrows([router addRoute:[self routeWithPattern:@"/users/admin/"]]);
    XCTAssertEqual(router.registeredRoutes.count, (NSUInteger)2);
}

- (void)testSpecificityDoesNotDependOnRegistrationOrder {
    SKRoute *general = [self routeWithPattern:@"/:group/:id"];
    SKRoute *byID = [self routeWithPattern:@"/users/:id"];
    SKRoute *byGroup = [self routeWithPattern:@"/:group/admin"];
    SKRoute *literal = [self routeWithPattern:@"/users/admin"];
    for (NSArray *order in @[@[general, byGroup, byID], @[byID, byGroup, general]]) {
        SKRouter *router = [SKRouter new];
        NSMutableDictionary *params = [NSMutableDictionary dictionary];
        for (SKRoute *route in order) [router addRoute:route];
        XCTAssertEqual([router routeForMethod:@"GET" path:@"/users/admin" parameters:params], byID);
        XCTAssertEqualObjects(params, (@{@"id": @"admin"}));
        [router addRoute:literal];
        [router freeze];
        XCTAssertEqual([router routeForMethod:@"GET" path:@"/users/admin/" parameters:params], literal);
        XCTAssertEqual(params.count, (NSUInteger)0);
        XCTAssertEqual([router routeForMethod:@"GET" path:@"/authors/admin" parameters:params], byGroup);
        XCTAssertEqualObjects(params, (@{@"group": @"authors"}));
        XCTAssertEqual([router routeForMethod:@"GET" path:@"/users/42" parameters:params], byID);
    }
}

- (void)testRepeatedSeparatorsDoNotMatch {
    SKRouter *router = [SKRouter new];
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    [router addRoute:[self routeWithPattern:@"/users/:id"]];
    XCTAssertNil([router routeForMethod:@"GET" path:@"/users/admin//" parameters:parameters]);
    // Repeated internal separators must not create empty parameters.
    [router addRoute:[self routeWithPattern:@"/users/:id/edit"]];
    XCTAssertNil([router routeForMethod:@"GET" path:@"/users//edit" parameters:parameters]);
    XCTAssertEqual(parameters.count, (NSUInteger)0);
}

- (void)testSpecificitySelectsBodyModeAcrossStreamingAndBufferedRoutes {
    SKRouter *router = [[SKRouter alloc] init];
    SKRoute *first = [[SKRoute alloc] initWithMethod:@"POST" pathPattern:@"/upload/:kind"
        streamHandler:^(SKRequest *request, SKStreamingRouteAdmissionCompletion completion) {
            (void)request; (void)completion;
        } middleware:@[]];
    [router addRoute:first];
    [router addRoute:[[SKRoute alloc] initWithMethod:@"POST" pathPattern:@"/upload/photo"
                                          asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        (void)request; completion([SKResponse text:@"buffered"]);
    }]];
    [router freeze];
    NSMutableDictionary *parameters = [NSMutableDictionary dictionary];
    SKRoute *selected = [router routeForMethod:@"POST" path:@"/upload/photo" parameters:parameters];
    XCTAssertEqual(selected.bodyMode, SKRouteBodyModeBuffered);
    XCTAssertEqual(parameters.count, (NSUInteger)0);
    selected = [router routeForMethod:@"POST" path:@"/upload/video" parameters:parameters];
    XCTAssertEqual(selected, first);
    XCTAssertEqual(selected.bodyMode, SKRouteBodyModeStreaming);
    XCTAssertTrue(router.hasStreamingRoutes);
    XCTAssertEqualObjects(parameters[@"kind"], @"video");
}

- (void)testFrozenIndexMatchesRegistrationOrderIndependentReference {
    SKRouter *router = [SKRouter new];
    for (NSString *pattern in @[@"/", @"/:a/b/c", @"/a/:b/:c", @"/a/b/d", @"/a/:b/c",
                                @"/:a/:b/end", @"/a/xyz/other", @"/:first/:second", @"/a/:second"]) {
        [router addRoute:[self routeWithPattern:pattern]];
    }
    NSArray *paths = @[@"/", @"/a/b/c", @"/a/b/d", @"/a/xyz/end", @"/z/b/c", @"/x/y/end",
                       @"/a/%E2%98%83/", @"/a/%25", @"/ab/c", @"/x", @"/a//", @"/a/%2F", @"/a/%00"];
    NSMutableArray *expected = [NSMutableArray array];
    NSMutableDictionary *params = [NSMutableDictionary dictionary];
    for (NSString *path in paths) {
        SKRoute *route = [router routeForMethod:@"get" path:path parameters:params];
        [expected addObject:@[route ?: NSNull.null, [params copy]]];
    }
    [router freeze];
    NSUInteger i = 0;
    for (NSString *path in paths) {
        SKRoute *route = [router routeForMethod:@"get" path:path parameters:params];
        NSArray *actual = @[route ?: NSNull.null, params];
        XCTAssertEqualObjects(actual, expected[i++]);
    }
}

@end
