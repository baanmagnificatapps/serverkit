#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Transport-neutral metadata for one MCP request. Transports should place only
/// application-approved values in `userInfo`; headers and credentials are not
/// copied into the context automatically.
@interface MCPRequestContext : NSObject

@property (nonatomic, copy, readonly) NSString *protocolVersion;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *userInfo;
/// Untrusted `_meta` supplied by the MCP client for this operation. It may be
/// used for presentation hints, never authentication or authorization.
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *requestMetadata;
@property (nonatomic, strong, readonly) NSDate *deadline;

- (instancetype)initWithProtocolVersion:(NSString *)protocolVersion
                                userInfo:(nullable NSDictionary<NSString *, id> *)userInfo
                         requestMetadata:(nullable NSDictionary<NSString *, id> *)requestMetadata
                                deadline:(NSDate *)deadline NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithProtocolVersion:(NSString *)protocolVersion
                                userInfo:(nullable NSDictionary<NSString *, id> *)userInfo
                                deadline:(NSDate *)deadline;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
