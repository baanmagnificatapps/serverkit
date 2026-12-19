#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Protocol boundary for template rendering. ServerKit should depend on this
/// shape only through optional integration points, keeping ViewKit replaceable.
@protocol VKTemplateRenderer <NSObject>

- (nullable NSString *)renderTemplateNamed:(NSString *)templateName
                                    locals:(NSDictionary<NSString *, id> *)locals
                                     error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
