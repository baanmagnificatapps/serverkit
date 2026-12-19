#import <XCTest/XCTest.h>
#import <MCPKit/MCPKit.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitMCP/ServerKitMCP.h>

@interface SKMCPHTTPAdapterTests : XCTestCase
@end

@implementation SKMCPHTTPAdapterTests

- (SKRequest *)requestWithMessage:(id)message
                          headers:(NSDictionary<NSString *, NSString *> *)extraHeaders {
    NSData *body = [message isKindOfClass:[NSData class]]
        ? message : [NSJSONSerialization dataWithJSONObject:message options:0 error:NULL];
    NSMutableDictionary *headers = [@{
        @"Content-Type": @"application/json",
        @"Accept": @"application/json, text/event-stream",
    } mutableCopy];
    [headers addEntriesFromDictionary:extraHeaders ?: @{}];
    return [[SKRequest alloc] initWithMethod:@"POST"
                                       path:@"/mcp"
                             pathParameters:@{}
                            queryParameters:@{}
                                    headers:headers
                                       host:@"localhost"
                              remoteAddress:@"127.0.0.1"
                              clientAddress:@"127.0.0.1"
                                     scheme:@"http"
                                       body:body
                                   deadline:[NSDate dateWithTimeIntervalSinceNow:2.0]];
}

- (SKResponse *)responseFromRoute:(SKRoute *)route request:(SKRequest *)request {
    XCTestExpectation *expectation = [self expectationWithDescription:@"HTTP adapter response"];
    __block SKResponse *captured = nil;
    route.asyncHandler(request, ^(SKResponse *response) {
        captured = response;
        [expectation fulfill];
    });
    [self waitForExpectations:@[expectation] timeout:3.0];
    return captured;
}

- (NSDictionary *)JSONObjectFromResponse:(SKResponse *)response {
    if (response.body.length == 0) return nil;
    return [NSJSONSerialization JSONObjectWithData:response.body options:0 error:NULL];
}

- (SKRoute *)routeForMethod:(NSString *)method application:(SKApplication *)application {
    return [application.router routeForMethod:method path:@"/mcp"
                                   parameters:[NSMutableDictionary dictionary]];
}

- (SKApplication *)applicationWithEphemeralAdapter {
    SKApplication *application = [SKApplication application];
    @autoreleasepool {
        MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
        SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
        [application registerRoutesFromBuilder:adapter];
    }
    return application;
}

- (void)testAdapterServesInitializeAndNotificationResponses {
    MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
    SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
    SKApplication *application = [SKApplication application];
    [application registerRoutesFromBuilder:adapter];
    SKRoute *route = [self routeForMethod:@"POST" application:application];

    SKResponse *initialize = [self responseFromRoute:route request:[self requestWithMessage:@{
        @"jsonrpc": @"2.0", @"id": @1, @"method": @"initialize",
        @"params": @{
            @"protocolVersion": MCPProtocolVersion2025_06_18,
            @"capabilities": @{},
            @"clientInfo": @{ @"name": @"client", @"version": @"1" },
        },
    } headers:nil]];
    XCTAssertEqual(initialize.statusCode, 200);
    XCTAssertEqualObjects(initialize.headers[@"Cache-Control"], @"no-store");
    XCTAssertEqualObjects([self JSONObjectFromResponse:initialize][@"result"][@"protocolVersion"],
                          MCPProtocolVersion2025_06_18);

    SKResponse *notification = [self responseFromRoute:route request:[self requestWithMessage:@{
        @"jsonrpc": @"2.0", @"method": @"notifications/initialized"
    } headers:@{ @"MCP-Protocol-Version": MCPProtocolVersion2025_06_18 }]];
    XCTAssertEqual(notification.statusCode, 202);
    XCTAssertEqual(notification.body.length, (NSUInteger)0);
}

- (void)testRegisteredRoutesRetainTheirAdapter {
    SKApplication *application = [self applicationWithEphemeralAdapter];
    SKResponse *response = [self responseFromRoute:[self routeForMethod:@"POST"
                                                                  application:application]
                                           request:[self requestWithMessage:@{
        @"jsonrpc": @"2.0", @"id": @1, @"method": @"ping"
    } headers:nil]];
    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects([self JSONObjectFromResponse:response][@"result"], @{});
}

- (void)testAdapterRejectsUntrustedOriginByDefaultAndAllowsExactConfiguredOrigin {
    MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
    SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
    SKApplication *application = [SKApplication application];
    [application registerRoutesFromBuilder:adapter];
    SKRoute *route = [self routeForMethod:@"POST" application:application];
    NSDictionary *ping = @{ @"jsonrpc": @"2.0", @"id": @1, @"method": @"ping" };

    SKResponse *rejected = [self responseFromRoute:route request:[self requestWithMessage:ping
        headers:@{ @"Origin": @"https://evil.example" }]];
    XCTAssertEqual(rejected.statusCode, 403);

    adapter.allowedOrigins = [NSSet setWithObject:@"https://chat.example/"];
    SKResponse *allowed = [self responseFromRoute:route request:[self requestWithMessage:ping
        headers:@{ @"Origin": @"https://CHAT.example" }]];
    XCTAssertEqual(allowed.statusCode, 200);
}

- (void)testAdapterRejectsMalformedJSONMediaTypesAcceptAndVersions {
    MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
    SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
    SKApplication *application = [SKApplication application];
    [application registerRoutesFromBuilder:adapter];
    SKRoute *route = [self routeForMethod:@"POST" application:application];
    NSDictionary *ping = @{ @"jsonrpc": @"2.0", @"id": @1, @"method": @"ping" };

    SKResponse *malformed = [self responseFromRoute:route request:[self requestWithMessage:
        [@"{" dataUsingEncoding:NSUTF8StringEncoding] headers:nil]];
    XCTAssertEqual(malformed.statusCode, 400);
    XCTAssertEqualObjects([self JSONObjectFromResponse:malformed][@"error"][@"code"], @(-32700));

    SKResponse *media = [self responseFromRoute:route request:[self requestWithMessage:ping
        headers:@{ @"Content-Type": @"text/plain" }]];
    XCTAssertEqual(media.statusCode, 415);

    SKResponse *accept = [self responseFromRoute:route request:[self requestWithMessage:ping
        headers:@{ @"Accept": @"application/json" }]];
    XCTAssertEqual(accept.statusCode, 406);

    SKResponse *version = [self responseFromRoute:route request:[self requestWithMessage:ping
        headers:@{ @"MCP-Protocol-Version": @"1900-01-01" }]];
    XCTAssertEqual(version.statusCode, 400);
    XCTAssertEqualObjects([self JSONObjectFromResponse:version][@"error"][@"data"][@"requested"],
                          @"1900-01-01");

    SKResponse *booleanID = [self responseFromRoute:route request:[self requestWithMessage:@{
        @"jsonrpc": @"2.0", @"id": @YES, @"method": @"ping"
    } headers:@{ @"MCP-Protocol-Version": @"1900-01-01" }]];
    XCTAssertEqualObjects([self JSONObjectFromResponse:booleanID][@"id"], [NSNull null]);
}

- (void)testAdapterGETAndDELETEReturnMethodNotAllowed {
    MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
    SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
    SKApplication *application = [SKApplication application];
    [application registerRoutesFromBuilder:adapter];
    SKRequest *request = [self requestWithMessage:@{} headers:nil];

    for (NSString *method in @[@"GET", @"DELETE"]) {
        SKResponse *response = [self responseFromRoute:[self routeForMethod:method application:application]
                                               request:request];
        XCTAssertEqual(response.statusCode, 405);
        XCTAssertEqualObjects(response.headers[@"Allow"], @"POST");
    }
}

- (void)testContextProviderControlsVisibleRequestMetadata {
    MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
    MCPTool *tool = [[MCPTool alloc] initWithName:@"principal"
                                      description:@"Returns the authenticated principal."
                                      inputSchema:@{ @"type": @"object", @"additionalProperties": @NO }
                                          handler:^(__unused NSDictionary *arguments,
                                                    MCPRequestContext *context,
                                                    MCPToolCompletion completion) {
        completion([MCPToolResult text:context.userInfo[@"principal"] ?: @"missing"], nil);
    }];
    XCTAssertTrue([server registerTool:tool error:NULL]);
    SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
    adapter.contextProvider = ^NSDictionary *(__unused SKRequest *request) {
        return @{ @"principal": @"approved-user" };
    };
    SKApplication *application = [SKApplication application];
    [application registerRoutesFromBuilder:adapter];

    SKResponse *response = [self responseFromRoute:[self routeForMethod:@"POST" application:application]
                                           request:[self requestWithMessage:@{
        @"jsonrpc": @"2.0", @"id": @2, @"method": @"tools/call",
        @"params": @{ @"name": @"principal", @"arguments": @{} },
    } headers:@{ @"Authorization": @"Bearer never-copy-this" }]];
    NSString *text = [self JSONObjectFromResponse:response][@"result"][@"content"][0][@"text"];
    XCTAssertEqualObjects(text, @"approved-user");
    XCTAssertFalse([text containsString:@"never-copy"]);
}

- (void)testAdapterServesMCPAppResourceOverStreamableHTTP {
    MCPServer *server = [[MCPServer alloc] initWithName:@"adapter-tests" version:@"1"];
    MCPResource *resource = [[MCPResource alloc]
        initWithName:@"widget"
                 URI:@"ui://widget/v1.html"
            MIMEType:MCPAppResourceMIMEType
                text:@"<!doctype html><main>Ready</main>"
     contentMetadata:@{ @"ui": @{ @"prefersBorder": @YES } }];
    XCTAssertTrue([server registerResource:resource error:NULL]);
    SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
    SKApplication *application = [SKApplication application];
    [application registerRoutesFromBuilder:adapter];

    SKResponse *response = [self responseFromRoute:[self routeForMethod:@"POST"
                                                                  application:application]
                                           request:[self requestWithMessage:@{
        @"jsonrpc": @"2.0", @"id": @3, @"method": @"resources/read",
        @"params": @{ @"uri": @"ui://widget/v1.html" },
    } headers:@{ @"MCP-Protocol-Version": MCPProtocolVersion2025_06_18 }]];
    NSDictionary *content = [self JSONObjectFromResponse:response][@"result"][@"contents"][0];
    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(content[@"mimeType"], MCPAppResourceMIMEType);
    XCTAssertEqualObjects(content[@"text"], @"<!doctype html><main>Ready</main>");
    XCTAssertEqualObjects(content[@"_meta"][@"ui"][@"prefersBorder"], @YES);
}

@end
