#import "MCPRequestContext.h"
#import "../Platform/SKJSON.h"

@implementation MCPRequestContext

- (instancetype)initWithProtocolVersion:(NSString *)protocolVersion
                                userInfo:(NSDictionary<NSString *, id> *)userInfo
                         requestMetadata:(NSDictionary<NSString *, id> *)requestMetadata
                                deadline:(NSDate *)deadline {
    if (protocolVersion.length == 0 || deadline == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP request contexts require a protocol version and deadline."];
    }
    if (requestMetadata != nil && !SKJSONObjectIsValid(requestMetadata)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"MCP request metadata must contain valid JSON values."];
    }

    self = [super init];
    if (self) {
        _protocolVersion = [protocolVersion copy];
        _userInfo = [userInfo copy] ?: @{};
        _requestMetadata = [requestMetadata copy] ?: @{};
        _deadline = deadline;
    }
    return self;
}

- (instancetype)initWithProtocolVersion:(NSString *)protocolVersion
                                userInfo:(NSDictionary<NSString *, id> *)userInfo
                                deadline:(NSDate *)deadline {
    return [self initWithProtocolVersion:protocolVersion
                                userInfo:userInfo
                         requestMetadata:nil
                                deadline:deadline];
}

@end
