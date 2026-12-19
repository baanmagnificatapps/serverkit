#import <XCTest/XCTest.h>
#import <MCPKit/MCPKit.h>

@interface MCPServerTests : XCTestCase
@end

@implementation MCPServerTests

- (MCPRequestContext *)context {
    return [[MCPRequestContext alloc]
        initWithProtocolVersion:MCPProtocolVersion2025_06_18
                       userInfo:@{ @"principal": @"user-1" }
                       deadline:[NSDate dateWithTimeIntervalSinceNow:2.0]];
}

- (NSDictionary *)responseFromServer:(MCPServer *)server message:(NSDictionary *)message {
    XCTestExpectation *expectation = [self expectationWithDescription:@"MCP response"];
    __block NSDictionary *captured = nil;
    [server handleMessage:message context:[self context] completion:^(NSDictionary *response) {
        captured = response;
        [expectation fulfill];
    }];
    [self waitForExpectations:@[expectation] timeout:3.0];
    return captured;
}

- (MCPTool *)echoToolWithHandler:(MCPToolHandler)handler {
    return [[MCPTool alloc]
        initWithName:@"echo"
               title:@"Echo"
         description:@"Returns a caller-provided message."
         inputSchema:@{
             @"type": @"object",
             @"properties": @{ @"message": @{ @"type": @"string", @"minLength": @1 } },
             @"required": @[@"message"],
             @"additionalProperties": @NO,
         }
        outputSchema:@{
             @"type": @"object",
             @"properties": @{ @"message": @{ @"type": @"string" } },
             @"required": @[@"message"],
         }
         annotations:@{ @"readOnlyHint": @YES }
             handler:handler];
}

- (MCPTool *)toolWithSchema:(NSDictionary<NSString *, id> *)schema {
    return [[MCPTool alloc]
        initWithName:@"schema_test"
         description:@"Schema validation test."
         inputSchema:schema
             handler:^(__unused NSDictionary *arguments,
                       __unused MCPRequestContext *context,
                       MCPToolCompletion completion) {
                 completion([MCPToolResult text:@"unexpected"], nil);
             }];
}

- (void)testInitializeNegotiatesSupportedVersionAndCapabilities {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1.0.0"];
    server.title = @"Test Server";
    server.instructions = @"Use test tools only.";

    NSDictionary *response = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0",
        @"id": @1,
        @"method": @"initialize",
        @"params": @{
            @"protocolVersion": MCPProtocolVersion2025_03_26,
            @"capabilities": @{},
            @"clientInfo": @{ @"name": @"test-client", @"version": @"1" },
        },
    }];

    XCTAssertEqualObjects(response[@"id"], @1);
    XCTAssertEqualObjects(response[@"result"][@"protocolVersion"], MCPProtocolVersion2025_03_26);
    XCTAssertNotNil(response[@"result"][@"capabilities"][@"tools"]);
    XCTAssertEqualObjects(response[@"result"][@"serverInfo"][@"title"], @"Test Server");
    XCTAssertEqualObjects(response[@"result"][@"instructions"], @"Use test tools only.");
}

- (void)testToolsListIsDeterministicAndIncludesMetadata {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    MCPTool *zeta = [[MCPTool alloc] initWithName:@"zeta"
                                      description:@"Zeta tool."
                                      inputSchema:@{ @"type": @"object" }
                                          handler:^(__unused NSDictionary *arguments,
                                                    __unused MCPRequestContext *context,
                                                    MCPToolCompletion completion) {
        completion([MCPToolResult text:@"ok"], nil);
    }];
    MCPTool *echo = [self echoToolWithHandler:^(NSDictionary *arguments,
                                                MCPRequestContext *context,
                                                MCPToolCompletion completion) {
        completion([MCPToolResult structuredContent:@{ @"message": arguments[@"message"] }], nil);
    }];
    XCTAssertTrue([server registerTool:zeta error:NULL]);
    XCTAssertTrue([server registerTool:echo error:NULL]);

    NSDictionary *response = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @2, @"method": @"tools/list", @"params": @{}
    }];
    NSArray *tools = response[@"result"][@"tools"];
    XCTAssertEqualObjects([tools valueForKey:@"name"], (@[@"echo", @"zeta"]));
    XCTAssertEqualObjects(tools[0][@"title"], @"Echo");
    XCTAssertEqualObjects(tools[0][@"annotations"][@"readOnlyHint"], @YES);
    XCTAssertNotNil(tools[0][@"outputSchema"]);
}

- (void)testToolCallValidatesArgumentsAndPassesApprovedContext {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    __block NSUInteger calls = 0;
    MCPTool *tool = [self echoToolWithHandler:^(NSDictionary *arguments,
                                                MCPRequestContext *context,
                                                MCPToolCompletion completion) {
        calls += 1;
        XCTAssertEqualObjects(context.userInfo[@"principal"], @"user-1");
        completion([MCPToolResult structuredContent:@{ @"message": arguments[@"message"] }], nil);
    }];
    XCTAssertTrue([server registerTool:tool error:NULL]);

    NSDictionary *valid = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @3, @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"hello" } },
    }];
    XCTAssertEqualObjects(valid[@"result"][@"structuredContent"][@"message"], @"hello");
    XCTAssertEqualObjects(valid[@"result"][@"isError"], @NO);

    NSDictionary *invalid = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @4, @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"", @"extra": @1 } },
    }];
    XCTAssertEqualObjects(invalid[@"error"][@"code"], @(-32602));
    XCTAssertEqual(calls, (NSUInteger)1);
}

- (void)testRequestMethodWithoutIDNeverExecutesTool {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    __block BOOL invoked = NO;
    MCPTool *tool = [self echoToolWithHandler:^(__unused NSDictionary *arguments,
                                                __unused MCPRequestContext *context,
                                                MCPToolCompletion completion) {
        invoked = YES;
        completion([MCPToolResult text:@"unexpected"], nil);
    }];
    XCTAssertTrue([server registerTool:tool error:NULL]);

    NSDictionary *response = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"hello" } },
    }];
    XCTAssertNil(response);
    XCTAssertFalse(invoked);
}

- (void)testDuplicateToolIsRejectedWithoutReplacement {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    MCPTool *tool = [self echoToolWithHandler:^(__unused NSDictionary *arguments,
                                                __unused MCPRequestContext *context,
                                                MCPToolCompletion completion) {
        completion([MCPToolResult text:@"ok"], nil);
    }];
    XCTAssertTrue([server registerTool:tool error:NULL]);
    NSError *error = nil;
    XCTAssertFalse([server registerTool:tool error:&error]);
    XCTAssertEqualObjects(error.domain, MCPErrorDomain);
    XCTAssertEqual(error.code, MCPErrorDuplicateTool);
}

- (void)testSchemaDialectFailsClosedAndEnforcesPattern {
    NSDictionary *invalidTypeSchema = @{ @"type": @"object", @"properties": @{
        @"code": @{ @"type": @"strng" }
    } };
    XCTAssertThrowsSpecificNamed([self toolWithSchema:invalidTypeSchema],
                                 NSException, NSInvalidArgumentException);

    NSDictionary *unsupportedKeywordSchema = @{ @"type": @"object", @"properties": @{
        @"identifier": @{ @"type": @"string", @"format": @"uuid" }
    } };
    XCTAssertThrowsSpecificNamed([self toolWithSchema:unsupportedKeywordSchema],
                                 NSException, NSInvalidArgumentException);

    __block BOOL invoked = NO;
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    MCPTool *tool = [[MCPTool alloc]
        initWithName:@"uppercase_code"
         description:@"Requires an uppercase code."
         inputSchema:@{
             @"type": @"object",
             @"properties": @{ @"code": @{
                 @"type": @"string", @"pattern": @"^[A-Z]+$"
             } },
             @"required": @[@"code"],
             @"additionalProperties": @NO,
         }
             handler:^(__unused NSDictionary *arguments,
                       __unused MCPRequestContext *context,
                       MCPToolCompletion completion) {
                 invoked = YES;
                 completion([MCPToolResult text:@"unexpected"], nil);
             }];
    XCTAssertTrue([server registerTool:tool error:NULL]);

    NSDictionary *response = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @8, @"method": @"tools/call",
        @"params": @{ @"name": @"uppercase_code", @"arguments": @{ @"code": @"lowercase" } },
    }];
    XCTAssertEqualObjects(response[@"error"][@"code"], @(-32602));
    XCTAssertFalse(invoked);
}

- (void)testHandlerExceptionAndNSErrorDoNotLeakDetails {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    MCPTool *tool = [self echoToolWithHandler:^(__unused NSDictionary *arguments,
                                                __unused MCPRequestContext *context,
                                                __unused MCPToolCompletion completion) {
        [NSException raise:@"SecretException" format:@"database password leaked"];
    }];
    XCTAssertTrue([server registerTool:tool error:NULL]);

    NSDictionary *response = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @5, @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"hello" } },
    }];
    NSString *text = response[@"result"][@"content"][0][@"text"];
    XCTAssertEqualObjects(text, @"Tool execution failed.");
    XCTAssertFalse([text containsString:@"password"]);
    XCTAssertEqualObjects(response[@"result"][@"isError"], @YES);
}

- (void)testToolTimeoutDuplicateCompletionAndInvalidOutputAreContained {
    MCPServer *timeoutServer = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    timeoutServer.toolCallTimeout = 0.01;
    MCPTool *stalled = [self echoToolWithHandler:^(__unused NSDictionary *arguments,
                                                   __unused MCPRequestContext *context,
                                                   __unused MCPToolCompletion completion) {
    }];
    XCTAssertTrue([timeoutServer registerTool:stalled error:NULL]);
    NSDictionary *timedOut = [self responseFromServer:timeoutServer message:@{
        @"jsonrpc": @"2.0", @"id": @9, @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"hello" } },
    }];
    XCTAssertEqualObjects(timedOut[@"result"][@"isError"], @YES);
    XCTAssertEqualObjects(timedOut[@"result"][@"content"][0][@"text"],
                          @"Tool execution failed.");

    MCPServer *completionServer = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    MCPTool *doubleCompletion = [self echoToolWithHandler:^(__unused NSDictionary *arguments,
                                                            __unused MCPRequestContext *context,
                                                            MCPToolCompletion completion) {
        completion([MCPToolResult structuredContent:@{ @"message": @"first" }], nil);
        completion([MCPToolResult structuredContent:@{ @"message": @"second" }], nil);
    }];
    XCTAssertTrue([completionServer registerTool:doubleCompletion error:NULL]);
    NSDictionary *completed = [self responseFromServer:completionServer message:@{
        @"jsonrpc": @"2.0", @"id": @10, @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"hello" } },
    }];
    XCTAssertEqualObjects(completed[@"result"][@"structuredContent"][@"message"], @"first");

    MCPServer *outputServer = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    MCPTool *invalidOutput = [self echoToolWithHandler:^(__unused NSDictionary *arguments,
                                                        __unused MCPRequestContext *context,
                                                        MCPToolCompletion completion) {
        completion([MCPToolResult structuredContent:@{ @"message": @42 }], nil);
    }];
    XCTAssertTrue([outputServer registerTool:invalidOutput error:NULL]);
    NSDictionary *rejected = [self responseFromServer:outputServer message:@{
        @"jsonrpc": @"2.0", @"id": @11, @"method": @"tools/call",
        @"params": @{ @"name": @"echo", @"arguments": @{ @"message": @"hello" } },
    }];
    XCTAssertEqualObjects(rejected[@"result"][@"isError"], @YES);
    XCTAssertNil(rejected[@"result"][@"structuredContent"]);
    XCTAssertEqualObjects(rejected[@"result"][@"content"][0][@"text"],
                          @"Tool execution failed.");
}

- (void)testUnknownMethodAndInvalidRequestUseJSONRPCErrors {
    MCPServer *server = [[MCPServer alloc] initWithName:@"tests" version:@"1"];
    NSDictionary *unknown = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @6, @"method": @"unknown"
    }];
    XCTAssertEqualObjects(unknown[@"error"][@"code"], @(-32601));

    NSDictionary *invalid = [self responseFromServer:server message:@{
        @"jsonrpc": @"1.0", @"id": @7, @"method": @"ping"
    }];
    XCTAssertEqualObjects(invalid[@"error"][@"code"], @(-32600));
}

- (void)testChatGPTAppResourceAndMetadataRoundTrip {
    MCPServer *server = [[MCPServer alloc] initWithName:@"ui-tests" version:@"1"];
    NSString *URI = @"ui://orders/v1.html";
    NSString *HTML = @"<!doctype html><main id=\"app\"></main>";
    MCPResource *resource = [[MCPResource alloc]
        initWithName:@"orders-ui"
               title:@"Orders"
                 URI:URI
         description:@"Interactive order results."
            MIMEType:MCPAppResourceMIMEType
                text:HTML
         annotations:@{ @"audience": @[@"user"] }
            metadata:@{ @"ui": @{} }
     contentMetadata:@{
         @"ui": @{
             @"prefersBorder": @YES,
             @"domain": @"https://orders.example.com",
             @"csp": @{
                 @"connectDomains": @[@"https://api.orders.example.com"],
                 @"resourceDomains": @[],
             },
         },
         @"openai/widgetDescription": @"Displays the selected orders.",
     }];
    XCTAssertTrue([server registerResource:resource error:NULL]);

    __block NSDictionary *requestMetadata = nil;
    MCPTool *tool = [[MCPTool alloc]
        initWithName:@"render_orders"
               title:@"Render orders"
         description:@"Displays authorized orders."
         inputSchema:@{ @"type": @"object", @"additionalProperties": @NO }
        outputSchema:@{
            @"type": @"object",
            @"properties": @{ @"order_ids": @{ @"type": @"array", @"items": @{
                @"type": @"string"
            } } },
            @"required": @[@"order_ids"],
            @"additionalProperties": @NO,
        }
         annotations:@{ @"readOnlyHint": @YES, @"openWorldHint": @NO }
     securitySchemes:@[@{ @"type": @"noauth" }]
            metadata:@{
                @"ui": @{ @"resourceUri": URI, @"visibility": @[@"model", @"app"] },
                @"openai/outputTemplate": URI,
                @"openai/widgetAccessible": @YES,
            }
             handler:^(__unused NSDictionary *arguments,
                       MCPRequestContext *context,
                       MCPToolCompletion completion) {
                 requestMetadata = context.requestMetadata;
                 MCPToolResult *result = [[MCPToolResult alloc]
                     initWithContent:@[@{ @"type": @"text", @"text": @"One order." }]
                     structuredContent:@{ @"order_ids": @[@"order-1"] }
                     metadata:@{ @"private_by_id": @{ @"order-1": @{ @"cost": @42 } } }
                     isError:NO];
                 completion(result, nil);
             }];
    XCTAssertTrue([server registerTool:tool error:NULL]);

    NSDictionary *initialize = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @20, @"method": @"initialize",
        @"params": @{
            @"protocolVersion": MCPProtocolVersion2025_06_18,
            @"capabilities": @{},
            @"clientInfo": @{ @"name": @"ChatGPT", @"version": @"1" },
        },
    }];
    XCTAssertNotNil(initialize[@"result"][@"capabilities"][@"resources"]);
    XCTAssertEqualObjects(initialize[@"result"][@"capabilities"][@"resources"][@"subscribe"],
                          @NO);

    NSDictionary *toolList = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @21, @"method": @"tools/list", @"params": @{}
    }];
    NSDictionary *definition = toolList[@"result"][@"tools"][0];
    XCTAssertEqualObjects(definition[@"_meta"][@"ui"][@"resourceUri"], URI);
    XCTAssertEqualObjects(definition[@"_meta"][@"openai/outputTemplate"], URI);
    XCTAssertEqualObjects(definition[@"securitySchemes"][0][@"type"], @"noauth");

    NSDictionary *resourceList = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @22, @"method": @"resources/list", @"params": @{}
    }];
    NSDictionary *listed = resourceList[@"result"][@"resources"][0];
    XCTAssertEqualObjects(listed[@"uri"], URI);
    XCTAssertEqualObjects(listed[@"mimeType"], MCPAppResourceMIMEType);
    XCTAssertEqualObjects(listed[@"_meta"][@"ui"], @{});

    NSDictionary *read = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @23, @"method": @"resources/read",
        @"params": @{ @"uri": URI },
    }];
    NSDictionary *content = read[@"result"][@"contents"][0];
    XCTAssertEqualObjects(content[@"uri"], URI);
    XCTAssertEqualObjects(content[@"text"], HTML);
    XCTAssertEqualObjects(content[@"_meta"][@"ui"][@"domain"],
                          @"https://orders.example.com");

    NSDictionary *call = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @24, @"method": @"tools/call",
        @"params": @{
            @"name": @"render_orders",
            @"arguments": @{},
            @"_meta": @{ @"openai/locale": @"de-DE" },
        },
    }];
    XCTAssertEqualObjects(requestMetadata[@"openai/locale"], @"de-DE");
    XCTAssertEqualObjects(call[@"result"][@"structuredContent"][@"order_ids"], @[@"order-1"]);
    XCTAssertEqualObjects(call[@"result"][@"_meta"][@"private_by_id"][@"order-1"][@"cost"],
                          @42);
}

- (void)testResourcesRejectDuplicatesOversizeContentAndUnknownURIs {
    MCPServer *server = [[MCPServer alloc] initWithName:@"resource-tests" version:@"1"];
    MCPResource *resource = [[MCPResource alloc]
        initWithName:@"widget"
                 URI:@"ui://widget/v1.html"
            MIMEType:MCPAppResourceMIMEType
                text:@"hello"
     contentMetadata:nil];
    XCTAssertTrue([server registerResource:resource error:NULL]);
    NSError *duplicateError = nil;
    XCTAssertFalse([server registerResource:resource error:&duplicateError]);
    XCTAssertEqual(duplicateError.code, MCPErrorDuplicateResource);

    NSDictionary *unknown = [self responseFromServer:server message:@{
        @"jsonrpc": @"2.0", @"id": @25, @"method": @"resources/read",
        @"params": @{ @"uri": @"ui://widget/missing.html" },
    }];
    XCTAssertEqualObjects(unknown[@"error"][@"code"], @(-32602));

    MCPServer *bounded = [[MCPServer alloc] initWithName:@"bounded" version:@"1"];
    bounded.maximumResourceTextLength = 4;
    NSError *sizeError = nil;
    XCTAssertFalse([bounded registerResource:resource error:&sizeError]);
    XCTAssertEqual(sizeError.code, MCPErrorResourceTooLarge);
}

- (void)testAppMetadataMustBeValidJSONObjects {
    XCTAssertThrowsSpecificNamed([[MCPResource alloc]
        initWithName:@"widget"
                 URI:@"ui://widget/v1.html"
            MIMEType:MCPAppResourceMIMEType
                text:@"<main></main>"
     contentMetadata:@{ @"invalid": [NSDate date] }],
        NSException, NSInvalidArgumentException);

    XCTAssertThrowsSpecificNamed([[MCPToolResult alloc]
        initWithContent:@[]
        structuredContent:nil
        metadata:@{ @"invalid": [NSDate date] }
        isError:NO], NSException, NSInvalidArgumentException);
}

@end
