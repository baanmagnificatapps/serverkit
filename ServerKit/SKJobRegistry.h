#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^SKDurableJobHandler)(NSDictionary<NSString *, id> *arguments);

/// Maps durable job names to executable handlers in the current process.
@interface SKJobRegistry : NSObject

- (void)registerJobNamed:(NSString *)name handler:(SKDurableJobHandler)handler;
- (nullable SKDurableJobHandler)handlerForJobNamed:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
