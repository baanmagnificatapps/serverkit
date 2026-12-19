#import <Foundation/Foundation.h>

@class SKApplication;

NS_ASSUME_NONNULL_BEGIN

/// Defines an application's routes without coupling dependency construction to
/// the executable entry point. Implementations should only register routes and
/// should receive controllers and middleware through their initializer.
@protocol SKRouteBuilder <NSObject>

- (void)registerRoutesOnApplication:(SKApplication *)application;

@end

NS_ASSUME_NONNULL_END
