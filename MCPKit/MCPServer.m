#import "../Platform/SKPlatform.h"
#import "MCPServer.h"

#import "MCPRequestContext.h"
#import "MCPResource.h"
#import "MCPTool.h"
#import "MCPToolResult.h"
#import "../Platform/SKNumber.h"
#import "../Platform/SKJSON.h"
#include <math.h>

NSString * const MCPErrorDomain = @"MCPKit.Error";
NSString * const MCPProtocolVersion2025_06_18 = @"2025-06-18";
NSString * const MCPProtocolVersion2025_03_26 = @"2025-03-26";

static const NSInteger MCPJSONRPCInvalidRequest = -32600;
static const NSInteger MCPJSONRPCMethodNotFound = -32601;
static const NSInteger MCPJSONRPCInvalidParams = -32602;
static const NSInteger MCPJSONRPCInternalError = -32603;

static BOOL MCPIsJSONBoolean(NSNumber *number) {
    return SKNumberIsBoolean(number);
}

static BOOL MCPValidRequestID(id value) {
    if ([value isKindOfClass:[NSString class]]) return YES;
    return [value isKindOfClass:[NSNumber class]] && !MCPIsJSONBoolean(value);
}

static NSDictionary<NSString *, id> *MCPErrorResponse(id requestID,
                                                       NSInteger code,
                                                       NSString *message,
                                                       NSDictionary *data) {
    NSMutableDictionary *error = [@{ @"code": @(code), @"message": message } mutableCopy];
    if (data != nil) error[@"data"] = data;
    return @{
        @"jsonrpc": @"2.0",
        @"id": MCPValidRequestID(requestID) ? requestID : [NSNull null],
        @"error": error,
    };
}

static NSDictionary<NSString *, id> *MCPResultResponse(id requestID, id result) {
    return @{ @"jsonrpc": @"2.0", @"id": requestID, @"result": result ?: @{} };
}

static BOOL MCPMatchesType(id value, NSString *type) {
    if ([type isEqualToString:@"object"]) return [value isKindOfClass:[NSDictionary class]];
    if ([type isEqualToString:@"array"]) return [value isKindOfClass:[NSArray class]];
    if ([type isEqualToString:@"string"]) return [value isKindOfClass:[NSString class]];
    if ([type isEqualToString:@"boolean"]) {
        return [value isKindOfClass:[NSNumber class]] && MCPIsJSONBoolean(value);
    }
    if ([type isEqualToString:@"number"]) {
        return [value isKindOfClass:[NSNumber class]] && !MCPIsJSONBoolean(value);
    }
    if ([type isEqualToString:@"integer"]) {
        if (![value isKindOfClass:[NSNumber class]] || MCPIsJSONBoolean(value)) return NO;
        double number = [value doubleValue];
        return isfinite(number) && floor(number) == number;
    }
    if ([type isEqualToString:@"null"]) return value == [NSNull null];
    return NO;
}

static BOOL MCPValidateSchemaValue(id value,
                                   NSDictionary<NSString *, id> *schema,
                                   NSString *path,
                                   NSString **failure) {
    for (NSDictionary *child in schema[@"allOf"] ?: @[]) {
        if (!MCPValidateSchemaValue(value, child, path, failure)) return NO;
    }
    NSArray *anyOf = schema[@"anyOf"];
    if (anyOf != nil) {
        BOOL matched = NO;
        for (NSDictionary *child in anyOf) {
            NSString *ignored = nil;
            if (MCPValidateSchemaValue(value, child, path, &ignored)) {
                matched = YES;
                break;
            }
        }
        if (!matched) {
            *failure = [NSString stringWithFormat:@"%@ does not match any allowed schema.", path];
            return NO;
        }
    }
    NSArray *oneOf = schema[@"oneOf"];
    if (oneOf != nil) {
        NSUInteger matches = 0;
        for (NSDictionary *child in oneOf) {
            NSString *ignored = nil;
            if (MCPValidateSchemaValue(value, child, path, &ignored)) matches += 1;
        }
        if (matches != 1) {
            *failure = [NSString stringWithFormat:@"%@ must match exactly one allowed schema.", path];
            return NO;
        }
    }
    NSDictionary *notSchema = schema[@"not"];
    if (notSchema != nil) {
        NSString *ignored = nil;
        if (MCPValidateSchemaValue(value, notSchema, path, &ignored)) {
            *failure = [NSString stringWithFormat:@"%@ matches a forbidden schema.", path];
            return NO;
        }
    }

    id typeValue = schema[@"type"];
    if ([typeValue isKindOfClass:[NSString class]]) {
        if (!MCPMatchesType(value, typeValue)) {
            *failure = [NSString stringWithFormat:@"%@ must be %@.", path, typeValue];
            return NO;
        }
    } else if ([typeValue isKindOfClass:[NSArray class]]) {
        BOOL matched = NO;
        for (id candidate in typeValue) {
            if ([candidate isKindOfClass:[NSString class]] && MCPMatchesType(value, candidate)) {
                matched = YES;
                break;
            }
        }
        if (!matched) {
            *failure = [NSString stringWithFormat:@"%@ has an invalid type.", path];
            return NO;
        }
    }

    NSArray *allowedValues = schema[@"enum"];
    if ([allowedValues isKindOfClass:[NSArray class]] && ![allowedValues containsObject:value]) {
        *failure = [NSString stringWithFormat:@"%@ is not an allowed value.", path];
        return NO;
    }
    id constant = schema[@"const"];
    if (constant != nil && ![constant isEqual:value]) {
        *failure = [NSString stringWithFormat:@"%@ does not match the required value.", path];
        return NO;
    }

    if ([value isKindOfClass:[NSDictionary class]]) {
        NSDictionary *object = value;
        NSNumber *minimumProperties = schema[@"minProperties"];
        NSNumber *maximumProperties = schema[@"maxProperties"];
        if (minimumProperties != nil && object.count < minimumProperties.unsignedIntegerValue) {
            *failure = [NSString stringWithFormat:@"%@ has too few properties.", path];
            return NO;
        }
        if (maximumProperties != nil && object.count > maximumProperties.unsignedIntegerValue) {
            *failure = [NSString stringWithFormat:@"%@ has too many properties.", path];
            return NO;
        }
        NSArray *required = schema[@"required"];
        if ([required isKindOfClass:[NSArray class]]) {
            for (id key in required) {
                if ([key isKindOfClass:[NSString class]] && object[key] == nil) {
                    *failure = [NSString stringWithFormat:@"%@.%@ is required.", path, key];
                    return NO;
                }
            }
        }

        NSDictionary *properties = schema[@"properties"];
        if (![properties isKindOfClass:[NSDictionary class]]) properties = @{};
        id additionalProperties = schema[@"additionalProperties"];
        if ([additionalProperties isEqual:@NO]) {
            for (id key in object) {
                if (![key isKindOfClass:[NSString class]] || properties[key] == nil) {
                    *failure = [NSString stringWithFormat:@"%@ contains an unexpected property.", path];
                    return NO;
                }
            }
        } else if ([additionalProperties isKindOfClass:[NSDictionary class]]) {
            for (NSString *key in object) {
                if (properties[key] == nil &&
                    !MCPValidateSchemaValue(object[key], additionalProperties,
                                            [NSString stringWithFormat:@"%@.%@", path, key], failure)) {
                    return NO;
                }
            }
        }
        for (NSString *key in properties) {
            id propertySchema = properties[key];
            if (object[key] != nil && [propertySchema isKindOfClass:[NSDictionary class]] &&
                !MCPValidateSchemaValue(object[key], propertySchema,
                                        [NSString stringWithFormat:@"%@.%@", path, key], failure)) {
                return NO;
            }
        }
    }

    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *array = value;
        NSNumber *minimumItems = schema[@"minItems"];
        NSNumber *maximumItems = schema[@"maxItems"];
        if (minimumItems != nil && array.count < minimumItems.unsignedIntegerValue) {
            *failure = [NSString stringWithFormat:@"%@ has too few items.", path];
            return NO;
        }
        if (maximumItems != nil && array.count > maximumItems.unsignedIntegerValue) {
            *failure = [NSString stringWithFormat:@"%@ has too many items.", path];
            return NO;
        }
        if ([schema[@"uniqueItems"] isEqual:@YES]) {
            for (NSUInteger left = 0; left < array.count; left++) {
                for (NSUInteger right = left + 1; right < array.count; right++) {
                    if ([array[left] isEqual:array[right]]) {
                        *failure = [NSString stringWithFormat:@"%@ must contain unique items.", path];
                        return NO;
                    }
                }
            }
        }
    }

    if ([value isKindOfClass:[NSArray class]] && [schema[@"items"] isKindOfClass:[NSDictionary class]]) {
        NSUInteger index = 0;
        for (id item in value) {
            if (!MCPValidateSchemaValue(item, schema[@"items"],
                                        [NSString stringWithFormat:@"%@[%lu]", path,
                                         (unsigned long)index], failure)) {
                return NO;
            }
            index += 1;
        }
    }

    if ([value isKindOfClass:[NSString class]]) {
        NSNumber *minimum = schema[@"minLength"];
        NSNumber *maximum = schema[@"maxLength"];
        if ([minimum isKindOfClass:[NSNumber class]] && [value length] < minimum.unsignedIntegerValue) {
            *failure = [NSString stringWithFormat:@"%@ is too short.", path];
            return NO;
        }
        if ([maximum isKindOfClass:[NSNumber class]] && [value length] > maximum.unsignedIntegerValue) {
            *failure = [NSString stringWithFormat:@"%@ is too long.", path];
            return NO;
        }
        if ([schema[@"format"] isEqual:@"date-time"]) {
            NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
            formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
            NSDate *date = [formatter dateFromString:value];
            formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
            if (!date && ![formatter dateFromString:value]) {
                *failure = [NSString stringWithFormat:@"%@ must be an ISO 8601 date-time.", path];
                return NO;
            }
        }
        NSString *pattern = schema[@"pattern"];
        if (pattern != nil) {
            NSRegularExpression *expression =
                [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
            if ([expression firstMatchInString:value options:0
                                          range:NSMakeRange(0, [value length])] == nil) {
                *failure = [NSString stringWithFormat:@"%@ has an invalid format.", path];
                return NO;
            }
        }
    }

    if ([value isKindOfClass:[NSNumber class]] && !MCPIsJSONBoolean(value)) {
        NSNumber *minimum = schema[@"minimum"];
        NSNumber *maximum = schema[@"maximum"];
        if ([minimum isKindOfClass:[NSNumber class]] && [value compare:minimum] == NSOrderedAscending) {
            *failure = [NSString stringWithFormat:@"%@ is below the minimum.", path];
            return NO;
        }
        if ([maximum isKindOfClass:[NSNumber class]] && [value compare:maximum] == NSOrderedDescending) {
            *failure = [NSString stringWithFormat:@"%@ exceeds the maximum.", path];
            return NO;
        }
        NSNumber *exclusiveMinimum = schema[@"exclusiveMinimum"];
        NSNumber *exclusiveMaximum = schema[@"exclusiveMaximum"];
        if (exclusiveMinimum != nil && [value compare:exclusiveMinimum] != NSOrderedDescending) {
            *failure = [NSString stringWithFormat:@"%@ is not above the exclusive minimum.", path];
            return NO;
        }
        if (exclusiveMaximum != nil && [value compare:exclusiveMaximum] != NSOrderedAscending) {
            *failure = [NSString stringWithFormat:@"%@ is not below the exclusive maximum.", path];
            return NO;
        }
    }
    return YES;
}

@interface MCPServer ()
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_queue_t registryQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, MCPTool *> *mutableTools;
@property (nonatomic, strong) NSMutableDictionary<NSString *, MCPResource *> *mutableResources;
@end

@implementation MCPServer

+ (NSArray<NSString *> *)supportedProtocolVersions {
    return @[MCPProtocolVersion2025_06_18, MCPProtocolVersion2025_03_26];
}

- (void)dealloc { SKDispatchRelease(_registryQueue); }

- (instancetype)initWithName:(NSString *)name version:(NSString *)version {
    if (name.length == 0 || version.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP servers require a name and version."];
    }
    self = [super init];
    if (self) {
        _name = [name copy];
        _version = [version copy];
        _toolCallTimeout = 30.0;
        _maximumResourceTextLength = 5 * 1024 * 1024;
        _registryQueue = dispatch_queue_create("com.serverkit.mcp.registry",
                                               DISPATCH_QUEUE_CONCURRENT);
        _mutableTools = [[NSMutableDictionary alloc] init];
        _mutableResources = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (BOOL)registerResource:(MCPResource *)resource error:(NSError **)error {
    if (resource == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Resource cannot be nil."];
    }
    if ([resource.text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] >
        self.maximumResourceTextLength) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:MCPErrorDomain
                                         code:MCPErrorResourceTooLarge
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"The MCP resource exceeds the configured size limit."}];
        }
        return NO;
    }
    __block BOOL added = NO;
    dispatch_barrier_sync(self.registryQueue, ^{
        if (self.mutableResources[resource.URI] == nil) {
            self.mutableResources[resource.URI] = resource;
            added = YES;
        }
    });
    if (!added && error != NULL) {
        *error = [NSError errorWithDomain:MCPErrorDomain
                                     code:MCPErrorDuplicateResource
                                 userInfo:@{NSLocalizedDescriptionKey:
                                                @"An MCP resource with that URI is already registered."}];
    }
    return added;
}

- (BOOL)registerTool:(MCPTool *)tool error:(NSError **)error {
    if (tool == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Tool cannot be nil."];
    }
    __block BOOL added = NO;
    dispatch_barrier_sync(self.registryQueue, ^{
        if (self.mutableTools[tool.name] == nil) {
            self.mutableTools[tool.name] = tool;
            added = YES;
        }
    });
    if (!added && error != NULL) {
        *error = [NSError errorWithDomain:MCPErrorDomain
                                     code:MCPErrorDuplicateTool
                                 userInfo:@{NSLocalizedDescriptionKey:
                                                @"An MCP tool with that name is already registered."}];
    }
    return added;
}

- (NSDictionary<NSString *, MCPResource *> *)resourceSnapshot {
    __block NSDictionary *snapshot = nil;
    dispatch_sync(self.registryQueue, ^{ snapshot = [self.mutableResources copy]; });
    return snapshot;
}

- (NSDictionary<NSString *, MCPTool *> *)toolSnapshot {
    __block NSDictionary *snapshot = nil;
    dispatch_sync(self.registryQueue, ^{ snapshot = [self.mutableTools copy]; });
    return snapshot;
}

- (NSArray<NSDictionary *> *)toolDefinitions {
    NSDictionary<NSString *, MCPTool *> *snapshot = [self toolSnapshot];
    NSArray *names = [[snapshot allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *tools = [NSMutableArray arrayWithCapacity:names.count];
    for (NSString *name in names) {
        MCPTool *tool = snapshot[name];
        NSMutableDictionary *definition = [@{
            @"name": tool.name,
            @"description": tool.toolDescription,
            @"inputSchema": tool.inputSchema,
        } mutableCopy];
        if (tool.title.length > 0) definition[@"title"] = tool.title;
        if (tool.outputSchema != nil) definition[@"outputSchema"] = tool.outputSchema;
        if (tool.annotations != nil) definition[@"annotations"] = tool.annotations;
        if (tool.securitySchemes != nil) definition[@"securitySchemes"] = tool.securitySchemes;
        if (tool.metadata != nil) definition[@"_meta"] = tool.metadata;
        [tools addObject:definition];
    }
    return tools;
}

- (NSDictionary<NSString *, id> *)initializeResultForParams:(NSDictionary *)params {
    NSString *requested = [params[@"protocolVersion"] isKindOfClass:[NSString class]]
        ? params[@"protocolVersion"] : nil;
    NSString *selected = [[MCPServer supportedProtocolVersions] containsObject:requested]
        ? requested : MCPProtocolVersion2025_06_18;
    NSMutableDictionary *serverInfo = [@{ @"name": self.name, @"version": self.version } mutableCopy];
    if (self.title.length > 0) serverInfo[@"title"] = self.title;
    NSMutableDictionary *capabilities = [@{ @"tools": @{} } mutableCopy];
    if ([self resourceSnapshot].count > 0) {
        capabilities[@"resources"] = @{ @"subscribe": @NO, @"listChanged": @NO };
    }
    NSMutableDictionary *result = [@{
        @"protocolVersion": selected,
        @"capabilities": capabilities,
        @"serverInfo": serverInfo,
    } mutableCopy];
    if (self.instructions.length > 0) result[@"instructions"] = self.instructions;
    return result;
}

- (void)handleMessage:(NSDictionary<NSString *, id> *)message
               context:(MCPRequestContext *)context
            completion:(MCPMessageCompletion)completion {
    if (completion == nil) return;
    if (![message isKindOfClass:[NSDictionary class]] || context == nil) {
        completion(MCPErrorResponse(nil, MCPJSONRPCInvalidRequest, @"Invalid Request", nil));
        return;
    }

    id requestID = message[@"id"];
    NSString *method = [message[@"method"] isKindOfClass:[NSString class]] ? message[@"method"] : nil;
    BOOL hasID = requestID != nil;
    if (![message[@"jsonrpc"] isEqual:@"2.0"] || method.length == 0 ||
        (hasID && !MCPValidRequestID(requestID))) {
        completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidRequest, @"Invalid Request", nil));
        return;
    }

    id rawParams = message[@"params"];
    if (rawParams != nil && ![rawParams isKindOfClass:[NSDictionary class]]) {
        completion(hasID ? MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                            @"Invalid params", nil) : nil);
        return;
    }
    NSDictionary *params = rawParams ?: @{};

    // MCP defines named notification methods. Never execute a request method
    // without an id, because doing so could hide the outcome of a side effect.
    if (!hasID) {
        completion(nil);
        return;
    }

    if ([method isEqualToString:@"initialize"]) {
        NSString *protocolVersion = [params[@"protocolVersion"] isKindOfClass:[NSString class]]
            ? params[@"protocolVersion"] : nil;
        NSDictionary *clientInfo = [params[@"clientInfo"] isKindOfClass:[NSDictionary class]]
            ? params[@"clientInfo"] : nil;
        NSDictionary *capabilities = [params[@"capabilities"] isKindOfClass:[NSDictionary class]]
            ? params[@"capabilities"] : nil;
        if (protocolVersion.length == 0 || clientInfo == nil || capabilities == nil ||
            ![clientInfo[@"name"] isKindOfClass:[NSString class]] ||
            ![clientInfo[@"version"] isKindOfClass:[NSString class]]) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Invalid initialize parameters", nil));
            return;
        }
        completion(MCPResultResponse(requestID, [self initializeResultForParams:params]));
        return;
    }

    if ([method isEqualToString:@"ping"]) {
        completion(MCPResultResponse(requestID, @{}));
        return;
    }

    if ([method isEqualToString:@"tools/list"]) {
        if (params[@"cursor"] != nil) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Invalid cursor", nil));
            return;
        }
        completion(MCPResultResponse(requestID, @{ @"tools": [self toolDefinitions] }));
        return;
    }

    if ([method isEqualToString:@"resources/list"]) {
        if (params[@"cursor"] != nil) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Invalid cursor", nil));
            return;
        }
        NSDictionary<NSString *, MCPResource *> *snapshot = [self resourceSnapshot];
        NSArray *URIs = [[snapshot allKeys] sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray *resources = [NSMutableArray arrayWithCapacity:URIs.count];
        for (NSString *URI in URIs) {
            MCPResource *resource = snapshot[URI];
            NSMutableDictionary *definition = [@{
                @"uri": resource.URI,
                @"name": resource.name,
                @"mimeType": resource.MIMEType,
            } mutableCopy];
            if (resource.title.length > 0) definition[@"title"] = resource.title;
            if (resource.resourceDescription.length > 0) {
                definition[@"description"] = resource.resourceDescription;
            }
            if (resource.annotations != nil) definition[@"annotations"] = resource.annotations;
            if (resource.metadata != nil) definition[@"_meta"] = resource.metadata;
            [resources addObject:definition];
        }
        completion(MCPResultResponse(requestID, @{ @"resources": resources }));
        return;
    }

    if ([method isEqualToString:@"resources/read"]) {
        NSString *URI = [params[@"uri"] isKindOfClass:[NSString class]] ? params[@"uri"] : nil;
        if (URI.length == 0) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Invalid resource URI", nil));
            return;
        }
        MCPResource *resource = [self resourceSnapshot][URI];
        if (resource == nil) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Unknown resource", nil));
            return;
        }
        if ([resource.text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] >
            self.maximumResourceTextLength) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInternalError,
                                        @"Internal error", nil));
            return;
        }
        NSMutableDictionary *content = [@{
            @"uri": resource.URI,
            @"mimeType": resource.MIMEType,
            @"text": resource.text,
        } mutableCopy];
        if (resource.contentMetadata != nil) content[@"_meta"] = resource.contentMetadata;
        completion(MCPResultResponse(requestID, @{ @"contents": @[content] }));
        return;
    }

    if ([method isEqualToString:@"tools/call"]) {
        NSString *name = [params[@"name"] isKindOfClass:[NSString class]] ? params[@"name"] : nil;
        id argumentsValue = params[@"arguments"] ?: @{};
        if (name.length == 0 || ![argumentsValue isKindOfClass:[NSDictionary class]]) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Invalid tool arguments", nil));
            return;
        }
        id requestMetadata = params[@"_meta"];
        if (requestMetadata != nil && ![requestMetadata isKindOfClass:[NSDictionary class]]) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Invalid request metadata", nil));
            return;
        }
        MCPTool *tool = [self toolSnapshot][name];
        if (tool == nil) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        @"Unknown tool", nil));
            return;
        }
        NSString *failure = nil;
        if (!MCPValidateSchemaValue(argumentsValue, tool.inputSchema, @"arguments", &failure)) {
            completion(MCPErrorResponse(requestID, MCPJSONRPCInvalidParams,
                                        failure ?: @"Invalid tool arguments", nil));
            return;
        }

        NSLock *completionLock = [[NSLock alloc] init];
        __block BOOL completed = NO;
        void (^finish)(MCPToolResult *, NSError *) = ^(MCPToolResult *result, NSError *error) {
            [completionLock lock];
            if (completed) {
                [completionLock unlock];
                return;
            }
            completed = YES;
            [completionLock unlock];

            if (result == nil || error != nil) {
                result = [MCPToolResult errorText:@"Tool execution failed."];
            }
            if (tool.outputSchema != nil) {
                NSString *outputFailure = nil;
                if (result.structuredContent == nil ||
                    !MCPValidateSchemaValue(result.structuredContent, tool.outputSchema,
                                            @"structuredContent", &outputFailure)) {
                    result = [MCPToolResult errorText:@"Tool execution failed."];
                }
            }
            NSMutableDictionary *payload = [@{
                @"content": result.content,
                @"isError": @(result.isError),
            } mutableCopy];
            if (result.structuredContent != nil) payload[@"structuredContent"] = result.structuredContent;
            if (result.metadata != nil) payload[@"_meta"] = result.metadata;
            if (!SKJSONObjectIsValid(payload)) {
                completion(MCPErrorResponse(requestID, MCPJSONRPCInternalError,
                                            @"Internal error", nil));
                return;
            }
            completion(MCPResultResponse(requestID, payload));
        };

        NSTimeInterval remaining = [context.deadline timeIntervalSinceNow];
        NSTimeInterval timeout = MIN(MAX(0.0, self.toolCallTimeout), MAX(0.0, remaining));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            finish(nil, [NSError errorWithDomain:MCPErrorDomain code:MCPErrorInvalidToolResult
                                         userInfo:nil]);
        });
        @try {
            MCPRequestContext *toolContext = [[MCPRequestContext alloc]
                initWithProtocolVersion:context.protocolVersion
                                userInfo:context.userInfo
                         requestMetadata:requestMetadata
                                deadline:context.deadline];
            tool.handler(argumentsValue, toolContext, finish);
        } @catch (__unused NSException *exception) {
            finish(nil, [NSError errorWithDomain:MCPErrorDomain code:MCPErrorInvalidToolResult
                                         userInfo:nil]);
        }
        return;
    }

    completion(MCPErrorResponse(requestID, MCPJSONRPCMethodNotFound,
                                @"Method not found", nil));
}

@end
