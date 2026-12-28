#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitMCP/ServerKitMCP.h>
#import <ServerKitTesting/ServerKitTesting.h>

@interface ContractItem : NSObject <SKContent>
@property (nonatomic, copy) NSString *label;
@end
@implementation ContractItem
+ (NSDictionary *)contentFields {
    return @{@"display_name": [[SKContentField requiredString] mappedToProperty:@"label"]};
}
@end

@interface ContractBatch : NSObject <SKContent>
@end
@implementation ContractBatch
+ (BOOL)rejectsUnknownContentFields { return NO; }
+ (NSDictionary *)contentFields {
    return @{@"items": [SKContentField requiredArrayOfField:[SKContentField optionalObjectOfClass:ContractItem.class]],
             @"ready": [SKContentField requiredBoolean],
             @"due": [SKContentField optionalISO8601Date]};
}
@end

@interface ContractCycle : NSObject <SKContent>
@end
@implementation ContractCycle
+ (NSDictionary *)contentFields {
    return @{@"nested": [SKContentField optionalObjectOfClass:self]};
}
@end

@interface SKContractTests : XCTestCase
@end
@implementation SKContractTests

- (void)testTypedRouteAndExplicitTool {
    SKApplication *app = [SKApplication new];
    [app post:@"/teams/:id/items" asyncHandler:^(SKRequest *request, SKRouteCompletion done) {
        XCTFail(@"Inspection must never call a route");
    }];
    SKRoute *route = [app describeMethod:@"POST" path:@"/teams/:id/items" summary:@"Add items"
                                 request:ContractBatch.class response:ContractItem.class status:201 contentType:nil];
    NSDictionary *doc = [app openAPIDocumentWithTitle:@"Inventory" version:@"2"];
    XCTAssertTrue([NSJSONSerialization isValidJSONObject:doc]);
    NSDictionary *operation = doc[@"paths"][@"/teams/{id}/items"][@"post"];
    XCTAssertEqualObjects(operation[@"parameters"][0][@"name"], @"id");
    NSDictionary *input = operation[@"requestBody"][@"content"][@"application/json"][@"schema"];
    NSDictionary *output = operation[@"responses"][@"201"][@"content"][@"application/json"][@"schema"];
    XCTAssertEqualObjects(input[@"required"], (@[@"items", @"ready"]));
    XCTAssertEqualObjects(input[@"additionalProperties"], @YES);
    XCTAssertEqualObjects(input[@"properties"][@"items"][@"items"], output);
    XCTAssertEqualObjects(output[@"additionalProperties"], @NO);
    XCTAssertEqualObjects(output[@"required"], @[@"display_name"]);
    XCTAssertEqualObjects(input[@"properties"][@"due"][@"anyOf"][1][@"type"], @"null");

    MCPServer *server = [[MCPServer alloc] initWithName:@"inventory" version:@"1"];
    __block NSUInteger calls = 0;
    MCPTool *tool = SKMCPToolForRoute(route, @"add_items", ^(NSDictionary *args, MCPRequestContext *ctx, MCPToolCompletion done) {
        calls++;
        done([MCPToolResult structuredContent:args[@"body"][@"items"][0]], nil);
    });
    XCTAssertEqualObjects(tool.outputSchema, output);
    XCTAssertTrue([server registerTool:tool error:NULL]);
    MCPRequestContext *context = [[MCPRequestContext alloc] initWithProtocolVersion:MCPProtocolVersion2025_06_18
        userInfo:@{} deadline:[NSDate dateWithTimeIntervalSinceNow:5]];
    for (id date in @[@"invalid", NSNull.null, @"2026-01-01T00:00:00Z"]) {
        NSDictionary *body = @{@"items": @[@{@"display_name": @"a"}], @"ready": @YES, @"due": date};
        NSDictionary *args = @{@"path": @{@"id": @"1"}, @"body": body};
        XCTestExpectation *sent = [self expectationWithDescription:@"MCP reply"];
        [server handleMessage:@{@"jsonrpc": @"2.0", @"id": @1, @"method": @"tools/call",
             @"params": @{@"name": tool.name, @"arguments": args}} context:context completion:^(NSDictionary *reply) {
            if (![date isEqual:@"invalid"])
                XCTAssertEqualObjects(reply[@"result"][@"structuredContent"][@"display_name"], @"a");
            [sent fulfill];
        }];
        [self waitForExpectations:@[sent] timeout:1];
    }
    XCTAssertEqual(calls, 2u);
}

- (void)testInvalidContracts {
    XCTAssertThrows(SKJSONSchemaForContentClass(ContractCycle.class));
    SKApplication *app = [SKApplication new];
    XCTAssertThrows([app describeMethod:@"POST" path:@"/missing" summary:@"Missing" request:nil
                               response:nil status:204 contentType:nil]);
    [app get:@"/:id" asyncHandler:^(SKRequest *r, SKRouteCompletion finish) {}];
    [app post:@"/:name" asyncHandler:^(SKRequest *r, SKRouteCompletion finish) {}];
    XCTAssertThrows([app openAPIDocumentWithTitle:@"Collision" version:@"1"]);
}

- (void)testStreamingMetadata {
    SKApplication *app = [SKApplication new];
    [app get:@"/events" asyncHandler:^(SKRequest *r, SKRouteCompletion finish) {
        finish([SKResponse eventStreamWithNextChunk:^(SKHTTPChunkCompletion send) { send(nil, nil); } onClose:nil]);
    }];
    [app describeMethod:@"GET" path:@"/events" summary:@"Progress" request:nil response:nil
                 status:200 contentType:@"text/event-stream"];
    NSDictionary *op = [app openAPIDocumentWithTitle:@"API" version:@"1"][@"paths"][@"/events"][@"get"];
    XCTAssertNotNil(op[@"responses"][@"200"][@"content"][@"text/event-stream"]);
    XCTAssertNotNil([app GET:@"/events"].stream);
    XCTAssertThrows([SKResponse eventWithData:@"hello" name:@"evil\ndata: field" identifier:nil]);
    XCTAssertThrows([SKResponse eventWithData:@"hello" name:nil identifier:@"bad\0id"]);
    [app stop];
}
@end
