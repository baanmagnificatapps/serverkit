#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The result of an MCP tool invocation. Content blocks and structured content
/// must be valid JSON values.
@interface MCPToolResult : NSObject

@property (nonatomic, copy, readonly) NSArray<NSDictionary<NSString *, id> *> *content;
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *structuredContent;
/// Component-only data emitted as `_meta`; hosts do not expose it to the model.
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *metadata;
@property (nonatomic, assign, readonly, getter=isError) BOOL error;

+ (instancetype)text:(NSString *)text;
+ (instancetype)errorText:(NSString *)text;
+ (instancetype)structuredContent:(NSDictionary<NSString *, id> *)structuredContent;

- (instancetype)initWithContent:(NSArray<NSDictionary<NSString *, id> *> *)content
               structuredContent:(nullable NSDictionary<NSString *, id> *)structuredContent
                         isError:(BOOL)isError;

- (instancetype)initWithContent:(NSArray<NSDictionary<NSString *, id> *> *)content
               structuredContent:(nullable NSDictionary<NSString *, id> *)structuredContent
                        metadata:(nullable NSDictionary<NSString *, id> *)metadata
                         isError:(BOOL)isError NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
