#import <Foundation/Foundation.h>

#import <ServerKit/SKMiddleware.h>
#import <ServerKit/SKRoute.h>

NS_ASSUME_NONNULL_BEGIN

/// Registers related asynchronous routes under a shared path prefix and
/// middleware chain.
@interface SKRouteGroup : NSObject

@property (nonatomic, copy, readonly) NSString *pathPrefix;

- (instancetype)init NS_UNAVAILABLE;

- (void)get:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)post:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)put:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)patch:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)delete:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;

- (void)get:(NSString *)path
  middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler;
- (void)post:(NSString *)path
   middleware:(NSArray<id<SKMiddleware>> *)middleware
 asyncHandler:(SKAsyncRouteHandler)handler;
- (void)put:(NSString *)path
  middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler;
- (void)patch:(NSString *)path
    middleware:(NSArray<id<SKMiddleware>> *)middleware
  asyncHandler:(SKAsyncRouteHandler)handler;
- (void)delete:(NSString *)path
     middleware:(NSArray<id<SKMiddleware>> *)middleware
   asyncHandler:(SKAsyncRouteHandler)handler;

/// Registers raw-body streaming upload routes.
- (void)post:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler;
- (void)put:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler;
- (void)post:(NSString *)path
   middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler;
- (void)put:(NSString *)path
  middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler;

@end

NS_ASSUME_NONNULL_END
