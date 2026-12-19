#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Executes submitted work blocks. Implementations decide where the blocks run
/// and how many run concurrently.
@protocol SKExecutor <NSObject>
- (void)submit:(void (^)(void))work;

/// Submits only when bounded capacity is available. Returns NO without
/// enqueueing when the executor is saturated.
- (BOOL)trySubmit:(void (^)(void))work;
@end

/// ServerKit's default request executor. Blocks run on a concurrent GCD queue;
/// -trySubmit: admits at most `maxConcurrentRequests` blocks in flight at once
/// and returns NO beyond that (ServerKit answers 503). -submit: is unbounded and
/// is used for short internal notifications. Autoreleased objects are drained
/// after every block.
@interface SKDispatchExecutor : NSObject <SKExecutor>

@property (nonatomic, assign, readonly) NSInteger maxConcurrentRequests;
/// Blocks admitted by -trySubmit: that have not finished yet.
@property (nonatomic, assign, readonly) NSInteger inFlightCount;

- (instancetype)init;
- (instancetype)initWithMaxConcurrentRequests:(NSInteger)count NS_DESIGNATED_INITIALIZER;

- (void)submit:(void (^)(void))work;
- (BOOL)trySubmit:(void (^)(void))work;

@end

/// Runs submitted blocks on a bounded NSOperationQueue: at most
/// `maxConcurrentRequests` blocks run at once, for -submit: as well. This was
/// the default before SKDispatchExecutor; it remains available for apps that
/// want -submit: bounded too.
@interface SKOperationQueueExecutor : NSObject <SKExecutor>

@property (nonatomic, strong, readonly) NSOperationQueue *queue;
@property (nonatomic, assign) NSInteger maxConcurrentRequests;

- (instancetype)init;
- (instancetype)initWithMaxConcurrentRequests:(NSInteger)count;

- (void)submit:(void (^)(void))work;
- (BOOL)trySubmit:(void (^)(void))work;

@end

/// Runs submitted blocks synchronously on the calling thread. Useful for tests
/// and single-threaded debugging.
@interface SKInlineExecutor : NSObject <SKExecutor>
- (void)submit:(void (^)(void))work;
- (BOOL)trySubmit:(void (^)(void))work;
@end

NS_ASSUME_NONNULL_END
