#import <Foundation/Foundation.h>

#import <ServerKit/SKManagedProcess.h>
#import <ServerKit/SKProcessManagerConfiguration.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const SKProcessManagerErrorDomain;

typedef NS_ENUM(NSInteger, SKProcessManagerErrorCode) {
    SKProcessManagerErrorInvalidConfiguration = 1,
    SKProcessManagerErrorLaunchFailed = 2,
    SKProcessManagerErrorRestartFailed = 3
};

/// Supervises multiple worker processes for Rails/Puma-style deployments: it
/// starts `workerCount` workers, restarts failed workers with backoff and a
/// restart circuit, optionally shares descriptors (such as one listening
/// socket) with every worker, tracks worker readiness over a private control
/// socket, and can replace workers one at a time (rolling restart).
@interface SKProcessManager : NSObject

@property (nonatomic, copy, readonly) SKProcessManagerConfiguration *configuration;
@property (nonatomic, strong, readonly) id<SKProcessLauncher> launcher;
@property (nonatomic, assign, readonly, getter=isRunning) BOOL running;
@property (nonatomic, assign, readonly) NSUInteger runningWorkerCount;
/// Current workers that reported ready on their control channel. Always 0
/// unless the configuration provides worker control channels.
@property (nonatomic, assign, readonly) NSUInteger readyWorkerCount;
/// Called on a background queue when a worker's restart circuit opens (it
/// failed too often and will not be restarted).
@property (atomic, copy, nullable) void (^restartCircuitOpenedHandler)(NSString *workerIdentifier);

- (instancetype)initWithConfiguration:(SKProcessManagerConfiguration *)configuration;
- (instancetype)initWithConfiguration:(SKProcessManagerConfiguration *)configuration
                             launcher:(id<SKProcessLauncher>)launcher;

- (BOOL)startWithError:(NSError **)error;
- (void)stop;

/// Waits until at least `count` current workers have reported ready, the
/// manager stops, or `timeout` passes. Requires worker control channels.
- (BOOL)waitForReadyWorkerCount:(NSUInteger)count timeout:(NSTimeInterval)timeout;

/// Replaces every worker, one at a time: start a replacement with the same
/// identity, wait until it reports ready, then stop the old worker gracefully.
/// The shared listener stays open throughout, so no connection is refused.
/// Stops at the first replacement that fails to become ready (the old worker
/// keeps serving). Blocks the calling thread; call it off the main thread.
/// Requires worker control channels.
- (BOOL)performRollingRestartWithError:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
