#import "Developer.h"
#import <MCPKit/MCPKit.h>
#include <dispatch/dispatch.h>
#include <stdio.h>

typedef NSDictionary *(^Lookup)(NSString *argument, NSString **failure);

static BOOL AddTool(MCPServer *server, NSString *name, NSString *description, NSString *argument,
                    BOOL required, Lookup lookup) {
    NSDictionary *properties = argument ? @{argument: @{@"type": @"string", @"minLength": @1, @"maxLength": @128}} : @{};
    NSMutableDictionary *schema = [@{@"type": @"object", @"properties": properties,
                                     @"additionalProperties": @NO} mutableCopy];
    if (required) schema[@"required"] = @[argument];
    MCPTool *tool = [[MCPTool alloc] initWithName:name description:description inputSchema:schema
        handler:^(NSDictionary *arguments, MCPRequestContext *context, MCPToolCompletion finish) {
            NSString *failure = nil;
            NSDictionary *result = lookup(argument ? arguments[argument] : nil, &failure);
            finish(result ? [MCPToolResult structuredContent:result] :
                   [MCPToolResult errorText:failure ?: @"Inspection failed."], nil);
        }];
    return [server registerTool:tool error:NULL];
}

static BOOL RegisterTools(MCPServer *server, NSString *prefix, BOOL project, BOOL tests, BOOL database) {
    if (!AddTool(server, @"lookup_documentation", @"Read an installed SDK topic. Omit topic to list topics.",
                 @"topic", NO, ^NSDictionary *(NSString *topic, NSString **failure) {
        NSDictionary *docs = Documentation(prefix, topic);
        if (!docs) *failure = @"Unknown topic. Omit topic to list installed documentation.";
        return docs;
    })) return NO;
    if (!AddTool(server, @"list_migrations", @"List local SQL migration filenames in order.", nil, NO,
                 ^NSDictionary *(NSString *unused, NSString **failure) {
        NSArray *names = MigrationNames(failure);
        return names ? @{@"migrations": names} : nil;
    })) return NO;
    if (project) {
        if (!AddTool(server, @"list_routes", @"Build and run project registration to inspect routes and middleware.",
                     nil, NO, ^NSDictionary *(NSString *unused, NSString **failure) {
            NSDictionary *info = InspectProject(prefix, NO, NO, failure);
            return info ? @{@"routes": info[@"routes"]} : nil;
        })) return NO;
        if (!AddTool(server, @"project_context", @"Build and run project registration to list routes, modules, migrations and tool contracts.",
                     nil, NO, ^NSDictionary *(NSString *unused, NSString **failure) {
            return InspectProject(prefix, YES, NO, failure);
        })) return NO;
        if (!AddTool(server, @"describe_tool", @"Inspect an application's registered MCP tool by name without calling it.",
                     @"name", YES, ^NSDictionary *(NSString *name, NSString **failure) {
            NSDictionary *info = InspectProject(prefix, NO, NO, failure);
            if (!info) return nil;
            NSMutableArray *matches = [NSMutableArray array];
            for (NSDictionary *tool in info[@"tools"]) {
                if ([tool[@"name"] isEqual:name]) [matches addObject:tool];
            }
            if (!matches.count) {
                *failure = @"No matching application tool. Check project_context.";
                return nil;
            }
            return @{@"tools": matches};
        })) return NO;
    }
    if (database && !AddTool(server, @"describe_schema", @"Inspect SQLite or PostgreSQL column metadata with the configured development connection.",
                              nil, NO, ^NSDictionary *(NSString *unused, NSString **failure) {
        return DatabaseSchema(failure);
    })) return NO;
    if (tests && !AddTool(server, @"run_tests", @"Build and execute the project test suite in the test environment.",
                           nil, NO, ^NSDictionary *(NSString *unused, NSString **failure) {
        if (RunTests(prefix)) return @{@"passed": @YES};
        *failure = @"Build or tests failed or timed out. Run serverkit test locally for diagnostics.";
        return nil;
    })) return NO;
    return YES;
}

// One UTF-8 JSON-RPC object per line. Drain oversized lines without growing the buffer.
static BOOL ReadMessage(NSMutableData *line, BOOL *oversized) {
    for (;;) {
        int c = getchar();
        if (c == EOF) return line.length > 0;
        if (c == '\n') return YES;
        if (line.length >= 1024 * 1024) {
            *oversized = YES;
            continue;
        }
        uint8_t byte = (uint8_t)c;
        [line appendBytes:&byte length:1];
    }
}

int ServeMCP(NSString *prefix, BOOL project, BOOL tests, BOOL database) {
    MCPServer *server = [[MCPServer alloc] initWithName:@"serverkit-development" version:SDKVersion];
    server.toolCallTimeout = 150;
    if (!RegisterTools(server, prefix, project, tests, database)) return 1;
    NSString *version = MCPProtocolVersion2025_06_18;
    for (;;) {
        @autoreleasepool {
            NSMutableData *line = [NSMutableData data];
            BOOL oversized = NO;
            if (!ReadMessage(line, &oversized)) return ferror(stdin) ? 1 : 0;
            NSDictionary *message = oversized ? nil : SKJSONObjectWithData(line, NULL);
            __block NSDictionary *reply = nil;
            if (!message) {
                reply = @{@"jsonrpc": @"2.0", @"id": NSNull.null,
                          @"error": @{@"code": @(-32700), @"message": @"Parse error"}};
            } else {
                MCPRequestContext *context = [[MCPRequestContext alloc] initWithProtocolVersion:version
                    userInfo:nil deadline:[NSDate dateWithTimeIntervalSinceNow:150]];
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                [server handleMessage:message context:context completion:^(NSDictionary *response) {
                    reply = response;
                    dispatch_semaphore_signal(done);
                }];
                dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
#if !OS_OBJECT_USE_OBJC
                dispatch_release(done);
#endif
                if (!reply) continue;
                if (reply[@"result"][@"protocolVersion"]) version = reply[@"result"][@"protocolVersion"];
            }
            NSData *data = SKJSONDataWithObject(reply, 0, NULL);
            if (!data || fwrite(data.bytes, 1, data.length, stdout) != data.length ||
                putchar('\n') == EOF || fflush(stdout)) return 1;
        }
    }
}
