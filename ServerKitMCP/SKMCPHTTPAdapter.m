#import "SKMCPHTTPAdapter.h"
#import "../ServerKit/SKApplication+InspectionInternal.h"
#import "../MCPKit/MCPServer+InspectionInternal.h"

#import <MCPKit/MCPKit.h>
#import <ServerKit/ServerKit.h>
#import "../Platform/SKNumber.h"
#import "../Platform/SKJSON.h"

MCPTool *SKMCPToolForRoute(SKRoute *route, NSString *name, MCPToolHandler handler) {
    NSDictionary *contract = route.contract;
    NSDictionary *result = [contract[@"responses"] allValues].firstObject;
    NSDictionary *output = result[@"content"][@"application/json"][@"schema"];
    if (!contract || route.bodyMode == SKRouteBodyModeStreaming || (result[@"content"] && ![output[@"type"] isEqual:@"object"])) {
        [NSException raise:NSInvalidArgumentException format:@"MCP tools require a described, non-streaming JSON route."];
    }
    NSMutableDictionary *properties = [NSMutableDictionary dictionary];
    NSMutableDictionary *path = [NSMutableDictionary dictionary];
    for (NSString *part in [route.pathPattern componentsSeparatedByString:@"/"]) {
        if (![part hasPrefix:@":"]) continue;
        NSString *key = [part substringFromIndex:1];
        if (!key.length || path[key])
            [NSException raise:NSInvalidArgumentException format:@"Ambiguous MCP path parameter."];
        path[key] = @{@"type": @"string", @"minLength": @1};
    }
    if (path.count) properties[@"path"] = @{@"type": @"object", @"properties": path,
        @"required": [path.allKeys sortedArrayUsingSelector:@selector(compare:)], @"additionalProperties": @NO};
    NSDictionary *body = contract[@"requestBody"][@"content"][@"application/json"][@"schema"];
    if (body) properties[@"body"] = body;
    NSDictionary *input = @{@"type": @"object", @"properties": properties, @"additionalProperties": @NO,
                            @"required": [properties.allKeys sortedArrayUsingSelector:@selector(compare:)]};
    return [[MCPTool alloc] initWithName:name title:nil description:contract[@"summary"] inputSchema:input
                            outputSchema:output annotations:nil handler:handler];
}

static BOOL SKMCPIsBoolean(id value) {
    return [value isKindOfClass:[NSNumber class]] && SKNumberIsBoolean(value);
}

static NSDictionary<NSString *, id> *SKMCPJSONRPCError(id requestID,
                                                        NSInteger code,
                                                        NSString *message,
                                                        NSDictionary *data) {
    NSMutableDictionary *error = [@{ @"code": @(code), @"message": message } mutableCopy];
    if (data != nil) error[@"data"] = data;
    id safeID = ([requestID isKindOfClass:[NSString class]] ||
                 ([requestID isKindOfClass:[NSNumber class]] && !SKMCPIsBoolean(requestID)))
        ? requestID : [NSNull null];
    return @{ @"jsonrpc": @"2.0", @"id": safeID, @"error": error };
}

static NSDictionary<NSString *, NSString *> *SKMCPSecurityHeaders(void) {
    return @{ @"Cache-Control": @"no-store", @"X-Content-Type-Options": @"nosniff" };
}

static SKResponse *SKMCPJSONResponse(id object, NSInteger status) {
    NSError *error = nil;
    NSData *body = SKJSONDataWithObject(object, 0, &error);
    if (body == nil) {
        body = [@"{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}"
            dataUsingEncoding:NSUTF8StringEncoding];
        status = 500;
    }
    return [SKResponse responseWithStatus:status
                                     body:body
                              contentType:@"application/json"
                                  headers:SKMCPSecurityHeaders()];
}

static SKResponse *SKMCPEmptyResponse(NSInteger status,
                                      NSDictionary<NSString *, NSString *> *extraHeaders) {
    NSMutableDictionary *headers = [SKMCPSecurityHeaders() mutableCopy];
    [headers addEntriesFromDictionary:extraHeaders ?: @{}];
    return [SKResponse responseWithStatus:status
                                     body:[NSData data]
                              contentType:@"application/json"
                                  headers:headers];
}

static NSString *SKMCPNormalizedOrigin(NSString *origin) {
    if (origin.length == 0 || [origin isEqualToString:@"null"]) return nil;
    NSURLComponents *components = [NSURLComponents componentsWithString:origin];
    NSString *scheme = components.scheme.lowercaseString;
    if ((! [scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) ||
        components.host.length == 0 || components.user.length > 0 ||
        components.password.length > 0 || components.query.length > 0 ||
        components.fragment.length > 0 ||
        (components.path.length > 0 && ![components.path isEqualToString:@"/"])) {
        return nil;
    }
    NSString *host = components.host.lowercaseString;
    if ([host containsString:@":"] && ![host hasPrefix:@"["]) {
        host = [NSString stringWithFormat:@"[%@]", host];
    }
    return components.port != nil
        ? [NSString stringWithFormat:@"%@://%@:%@", scheme, host, components.port]
        : [NSString stringWithFormat:@"%@://%@", scheme, host];
}

static BOOL SKMCPAccepts(NSString *header, NSString *mediaType) {
    for (NSString *entry in [header componentsSeparatedByString:@","]) {
        NSArray<NSString *> *pieces = [entry componentsSeparatedByString:@";"];
        NSString *candidate = [pieces.firstObject stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
        BOOL disabled = NO;
        for (NSUInteger index = 1; index < pieces.count; index++) {
            NSString *parameter = [pieces[index] stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]].lowercaseString;
            if ([parameter isEqualToString:@"q=0"] || [parameter isEqualToString:@"q=0.0"]) {
                disabled = YES;
            }
        }
        if (!disabled && [candidate isEqualToString:mediaType]) {
            return YES;
        }
    }
    return NO;
}

@interface SKMCPHTTPAdapter ()
@property (nonatomic, copy) NSSet<NSString *> *normalizedAllowedOrigins;
@end

@implementation SKMCPHTTPAdapter

- (instancetype)initWithServer:(MCPServer *)server {
    return [self initWithServer:server endpointPath:@"/mcp"];
}

- (instancetype)initWithServer:(MCPServer *)server endpointPath:(NSString *)endpointPath {
    if (server == nil || endpointPath.length == 0 || ![endpointPath hasPrefix:@"/"] ||
        [endpointPath containsString:@"?"] || [endpointPath containsString:@"#"]) {
        [NSException raise:NSInvalidArgumentException
                    format:@"The MCP adapter requires a server and an absolute endpoint path."];
    }
    self = [super init];
    if (self) {
        _server = server;
        _endpointPath = [endpointPath copy];
        _allowedOrigins = [NSSet set];
        _normalizedAllowedOrigins = [NSSet set];
    }
    return self;
}

- (void)setAllowedOrigins:(NSSet<NSString *> *)allowedOrigins {
    NSMutableSet *normalized = [NSMutableSet setWithCapacity:allowedOrigins.count];
    for (id value in allowedOrigins ?: [NSSet set]) {
        NSString *origin = [value isKindOfClass:[NSString class]] ? SKMCPNormalizedOrigin(value) : nil;
        if (origin == nil) {
            [NSException raise:NSInvalidArgumentException
                        format:@"MCP allowed origins must be exact HTTP(S) origins without paths or wildcards."];
        }
        [normalized addObject:origin];
    }
    _allowedOrigins = [allowedOrigins copy] ?: [NSSet set];
    self.normalizedAllowedOrigins = [normalized copy];
}

- (BOOL)requestHasAllowedOrigin:(SKRequest *)request {
    NSString *originHeader = [request headerValueForName:@"Origin"];
    if (originHeader.length == 0) return YES;
    NSString *origin = SKMCPNormalizedOrigin(originHeader);
    return origin != nil && [self.normalizedAllowedOrigins containsObject:origin];
}

- (void)registerRoutesOnApplication:(SKApplication *)application {
    if (application == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Application cannot be nil."];
    }

    SKMCPHTTPAdapter *adapter = self;
    SKToolInspector inspect = ^NSArray *{
        NSMutableArray *tools = [NSMutableArray array];
        for (NSDictionary *tool in adapter.server.toolDefinitions) {
            // Only publish the contract. Exclude application metadata and security configuration.
            NSMutableDictionary *item = [@{@"endpoint": adapter.endpointPath} mutableCopy];
            for (NSString *key in @[@"name", @"description", @"inputSchema", @"outputSchema"]) {
                if (tool[key]) item[key] = tool[key];
            }
            [tools addObject:item];
        }
        return tools;
    };
    [application sk_registerToolInspector:inspect];
    SKAsyncRouteHandler post = ^(SKRequest *request, SKRouteCompletion completion) {
        if (![adapter requestHasAllowedOrigin:request]) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(nil, -32600,
                                                           @"Origin not allowed", nil), 403));
            return;
        }

        NSString *contentType = [[request headerValueForName:@"Content-Type"]
            componentsSeparatedByString:@";"].firstObject.lowercaseString;
        contentType = [contentType stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![contentType isEqualToString:@"application/json"]) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(nil, -32600,
                                                           @"Content-Type must be application/json", nil), 415));
            return;
        }

        NSString *accept = [request headerValueForName:@"Accept"];
        if (!SKMCPAccepts(accept, @"application/json") ||
            !SKMCPAccepts(accept, @"text/event-stream")) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(nil, -32600,
                                                           @"Accept must include application/json and text/event-stream", nil), 406));
            return;
        }

        if (request.jsonBodyError != nil) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(nil, -32700, @"Parse error", nil), 400));
            return;
        }
        NSDictionary *message = [request JSONBodyObject];
        if (message == nil) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(nil, -32600, @"Invalid Request", nil), 400));
            return;
        }

        NSString *versionHeader = [request headerValueForName:@"MCP-Protocol-Version"];
        NSString *protocolVersion = versionHeader.length > 0
            ? versionHeader : MCPProtocolVersion2025_03_26;
        if (![[MCPServer supportedProtocolVersions] containsObject:protocolVersion]) {
            NSDictionary *data = @{
                @"supported": [MCPServer supportedProtocolVersions],
                @"requested": protocolVersion,
            };
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(message[@"id"], -32602,
                                                           @"Unsupported protocol version", data), 400));
            return;
        }

        NSDictionary *userInfo = @{};
        @try {
            if (adapter.contextProvider != nil) userInfo = adapter.contextProvider(request) ?: @{};
        } @catch (__unused NSException *exception) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(message[@"id"], -32603,
                                                           @"Internal error", nil), 500));
            return;
        }
        if (![userInfo isKindOfClass:[NSDictionary class]]) {
            completion(SKMCPJSONResponse(SKMCPJSONRPCError(message[@"id"], -32603,
                                                           @"Internal error", nil), 500));
            return;
        }

        MCPRequestContext *context = [[MCPRequestContext alloc]
            initWithProtocolVersion:protocolVersion
                           userInfo:userInfo
                           deadline:request.deadline];
        MCPMessageCompletion finish = ^(NSDictionary *response) {
            completion(response != nil ? SKMCPJSONResponse(response, 200)
                                       : SKMCPEmptyResponse(202, nil));
        };
        [adapter.server handleMessage:message context:context completion:finish];
    };
    [application post:self.endpointPath asyncHandler:post];

    SKAsyncRouteHandler unsupported = ^(__unused SKRequest *request,
                                        SKRouteCompletion completion) {
        completion(SKMCPEmptyResponse(405, @{ @"Allow": @"POST" }));
    };
    [application get:self.endpointPath asyncHandler:unsupported];
    [application delete:self.endpointPath asyncHandler:unsupported];
}

@end
