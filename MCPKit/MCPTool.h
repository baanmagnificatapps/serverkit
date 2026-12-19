#import <Foundation/Foundation.h>

@class MCPRequestContext;
@class MCPToolResult;

NS_ASSUME_NONNULL_BEGIN

typedef void (^MCPToolCompletion)(MCPToolResult * _Nullable result,
                                  NSError * _Nullable error);
typedef void (^MCPToolHandler)(NSDictionary<NSString *, id> *arguments,
                               MCPRequestContext *context,
                               MCPToolCompletion completion);

/// A model-visible MCP tool definition and its application-owned handler.
/// Schemas are checked at initialization and unsupported validation keywords
/// are rejected instead of being silently ignored.
@interface MCPTool : NSObject

@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, copy, readonly) NSString *toolDescription;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *inputSchema;
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *outputSchema;
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *annotations;
@property (nonatomic, copy, readonly, nullable) NSArray<NSDictionary<NSString *, id> *> *securitySchemes;
/// Protocol extension metadata emitted as `_meta` in `tools/list`.
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *metadata;
@property (nonatomic, copy, readonly) MCPToolHandler handler;

- (instancetype)initWithName:(NSString *)name
                        title:(nullable NSString *)title
                  description:(NSString *)description
                  inputSchema:(NSDictionary<NSString *, id> *)inputSchema
                 outputSchema:(nullable NSDictionary<NSString *, id> *)outputSchema
                  annotations:(nullable NSDictionary<NSString *, id> *)annotations
              securitySchemes:(nullable NSArray<NSDictionary<NSString *, id> *> *)securitySchemes
                     metadata:(nullable NSDictionary<NSString *, id> *)metadata
                      handler:(MCPToolHandler)handler NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithName:(NSString *)name
                        title:(nullable NSString *)title
                  description:(NSString *)description
                  inputSchema:(NSDictionary<NSString *, id> *)inputSchema
                 outputSchema:(nullable NSDictionary<NSString *, id> *)outputSchema
                  annotations:(nullable NSDictionary<NSString *, id> *)annotations
                      handler:(MCPToolHandler)handler;

- (instancetype)initWithName:(NSString *)name
                  description:(NSString *)description
                  inputSchema:(NSDictionary<NSString *, id> *)inputSchema
                      handler:(MCPToolHandler)handler;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
