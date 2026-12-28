#import <Foundation/Foundation.h>

@class SKRequest;
@class SKResponse;

NS_ASSUME_NONNULL_BEGIN

/// An asynchronous route handler. Completion is thread-safe and must be called
/// exactly once. Waiting for I/O does not occupy a request-executor thread.
typedef void (^SKRouteCompletion)(SKResponse *response);
typedef void (^SKAsyncRouteHandler)(SKRequest *request, SKRouteCompletion completion);

typedef NS_ENUM(NSUInteger, SKRouteBodyMode) {
    SKRouteBodyModeBuffered = 0,
    SKRouteBodyModeStreaming = 1
};

typedef void (^SKUploadChunkCompletion)(NSError * _Nullable error);
typedef void (^SKUploadFinishCompletion)(SKResponse *response);

/// Application-owned upload sink. It owns storage, encryption, quota checks,
/// final publication, and cleanup of partial artifacts.
@protocol SKUploadReceiver <NSObject>
- (void)receiveData:(NSData *)data completion:(SKUploadChunkCompletion)completion;
- (void)finishWithCompletion:(SKUploadFinishCompletion)completion;
- (void)cancelWithError:(NSError *)error;
@end

/// Pass either a rejection response, or a receiver and an effective byte limit.
typedef void (^SKStreamingRouteAdmissionCompletion)(
    SKResponse * _Nullable rejectionResponse,
    id<SKUploadReceiver> _Nullable receiver,
    unsigned long long maximumBodyBytes);
typedef void (^SKStreamingRouteHandler)(SKRequest *request,
                                        SKStreamingRouteAdmissionCompletion completion);

/// A single registered route: an HTTP method, a path pattern, and a handler.
@interface SKRoute : NSObject

/// Explicit OpenAPI operation metadata, if supplied at registration.
@property (nonatomic, copy, readonly, nullable) NSDictionary *contract;
@property (nonatomic, copy, readonly) NSString *method;
@property (nonatomic, copy, readonly) NSString *pathPattern;
@property (nonatomic, copy, readonly) SKAsyncRouteHandler asyncHandler;
@property (nonatomic, assign, readonly) SKRouteBodyMode bodyMode;
@property (nonatomic, copy, readonly, nullable) SKStreamingRouteHandler streamingHandler;
@property (nonatomic, copy, readonly) NSArray *middleware;

- (instancetype)init NS_UNAVAILABLE;

- (instancetype)initWithMethod:(NSString *)method
                   pathPattern:(NSString *)pathPattern
                  asyncHandler:(SKAsyncRouteHandler)handler;

- (instancetype)initWithMethod:(NSString *)method
                   pathPattern:(NSString *)pathPattern
                    middleware:(NSArray *)middleware
                  asyncHandler:(SKAsyncRouteHandler)handler NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithMethod:(NSString *)method
                   pathPattern:(NSString *)pathPattern
                 streamHandler:(SKStreamingRouteHandler)handler
                    middleware:(NSArray *)middleware NS_DESIGNATED_INITIALIZER;

/// Returns YES when `path` matches this route's pattern. Any `:parameter`
/// segments are extracted into `parameters`.
- (BOOL)matchesPath:(NSString *)path
         parameters:(NSMutableDictionary<NSString *, NSString *> *)parameters;

@end

NS_ASSUME_NONNULL_END
