#import <Foundation/Foundation.h>
#import <ServerKit/SKApplication.h>

@class SKTestResponse;

NS_ASSUME_NONNULL_BEGIN

@interface SKApplication (GeneratedApplication)
/// Available in generated app test targets. Runs main.m without listening.
+ (instancetype)testApplication;
@end

/// Synchronous, in-process HTTP helpers for application tests. These requests
/// use the real router, middleware, configuration, error handling, and request
/// executor without binding a network port.
@interface SKApplication (Testing)

- (SKTestResponse *)GET:(NSString *)path;
- (SKTestResponse *)GET:(NSString *)path headers:(NSDictionary<NSString *, NSString *> *)headers;
- (SKTestResponse *)DELETE:(NSString *)path;
- (SKTestResponse *)DELETE:(NSString *)path headers:(NSDictionary<NSString *, NSString *> *)headers;
- (SKTestResponse *)POST:(NSString *)path JSON:(id)JSONObject;
- (SKTestResponse *)PUT:(NSString *)path JSON:(id)JSONObject;
- (SKTestResponse *)PATCH:(NSString *)path JSON:(id)JSONObject;

- (SKTestResponse *)requestWithMethod:(NSString *)method
                                 path:(NSString *)path
                              headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                                 body:(nullable NSData *)body;

@end

NS_ASSUME_NONNULL_END
