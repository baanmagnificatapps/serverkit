#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const MCPAppResourceMIMEType;

/// A registered UTF-8 text resource. MCP Apps use a versioned `ui://` URI and
/// the `text/html;profile=mcp-app` MIME type for executable UI templates.
@interface MCPResource : NSObject

@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly, nullable) NSString *title;
@property (nonatomic, copy, readonly) NSString *URI;
@property (nonatomic, copy, readonly, nullable) NSString *resourceDescription;
@property (nonatomic, copy, readonly) NSString *MIMEType;
@property (nonatomic, copy, readonly) NSString *text;
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *annotations;
/// Metadata emitted on the resource descriptor returned by `resources/list`.
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *metadata;
/// Metadata emitted on the content item returned by `resources/read`.
@property (nonatomic, copy, readonly, nullable) NSDictionary<NSString *, id> *contentMetadata;

- (instancetype)initWithName:(NSString *)name
                        title:(nullable NSString *)title
                          URI:(NSString *)URI
                  description:(nullable NSString *)description
                     MIMEType:(NSString *)MIMEType
                         text:(NSString *)text
                  annotations:(nullable NSDictionary<NSString *, id> *)annotations
                     metadata:(nullable NSDictionary<NSString *, id> *)metadata
              contentMetadata:(nullable NSDictionary<NSString *, id> *)contentMetadata
    NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithName:(NSString *)name
                          URI:(NSString *)URI
                     MIMEType:(NSString *)MIMEType
                         text:(NSString *)text
              contentMetadata:(nullable NSDictionary<NSString *, id> *)contentMetadata;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
