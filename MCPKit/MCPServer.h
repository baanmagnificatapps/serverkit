#import <Foundation/Foundation.h>

@class MCPRequestContext;
@class MCPResource;
@class MCPTool;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const MCPErrorDomain;
FOUNDATION_EXPORT NSString * const MCPProtocolVersion2025_06_18;
FOUNDATION_EXPORT NSString * const MCPProtocolVersion2025_03_26;

typedef NS_ENUM(NSInteger, MCPErrorCode) {
    MCPErrorDuplicateTool = 1,
    MCPErrorInvalidToolResult = 2,
    MCPErrorDuplicateResource = 3,
    MCPErrorResourceTooLarge = 4,
};

typedef void (^MCPMessageCompletion)(NSDictionary<NSString *, id> * _Nullable response);

/// Transport-independent MCP server core. This release implements the
/// initialization-based protocol through 2025-06-18, tools, and resources.
@interface MCPServer : NSObject

@property (class, nonatomic, copy, readonly) NSArray<NSString *> *supportedProtocolVersions;

@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSString *version;
@property (nonatomic, copy, nullable) NSString *title;
@property (nonatomic, copy, nullable) NSString *instructions;

/// Maximum time allowed for a tool handler to call its completion. Defaults to
/// 30 seconds. The request context deadline can shorten this limit.
@property (nonatomic, assign) NSTimeInterval toolCallTimeout;

/// Maximum UTF-8 byte size of a registered text resource. Defaults to 5 MiB.
@property (nonatomic, assign) NSUInteger maximumResourceTextLength;

- (instancetype)initWithName:(NSString *)name
                      version:(NSString *)version NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

/// Registers a tool. Names are unique and tool snapshots are listed in stable
/// lexical order. Registration is thread-safe.
- (BOOL)registerTool:(MCPTool *)tool error:(NSError * _Nullable * _Nullable)error;

/// Registers a static text resource. URIs are unique and listed in stable
/// lexical order. Registration is thread-safe.
- (BOOL)registerResource:(MCPResource *)resource
                   error:(NSError * _Nullable * _Nullable)error;

/// Handles one decoded JSON-RPC object. Notifications produce a nil response.
/// The completion is always called exactly once.
- (void)handleMessage:(NSDictionary<NSString *, id> *)message
               context:(MCPRequestContext *)context
            completion:(MCPMessageCompletion)completion;

@end

NS_ASSUME_NONNULL_END
