#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SKProcessRestartPolicy) {
    SKProcessRestartPolicyNever = 0,
    SKProcessRestartPolicyOnFailure = 1,
    SKProcessRestartPolicyAlways = 2
};

/// Configuration for the multi-process supervisor. Arguments are passed
/// directly to the launcher (posix_spawn by default); ServerKit never invokes a
/// shell. Every worker receives SERVERKIT_WORKER_ID ("web.1"...),
/// SERVERKIT_WORKER_INDEX (0-based) and SERVERKIT_WORKER_COUNT.
@interface SKProcessManagerConfiguration : NSObject <NSCopying>

@property (nonatomic, copy) NSString *executablePath;
@property (nonatomic, copy) NSArray<NSString *> *arguments;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *environment;
@property (nonatomic, assign) NSUInteger workerCount;
@property (nonatomic, assign) SKProcessRestartPolicy restartPolicy;
@property (nonatomic, assign) NSTimeInterval initialRestartDelay;
@property (nonatomic, assign) NSTimeInterval maximumRestartDelay;
@property (nonatomic, assign) NSTimeInterval restartWindow;
@property (nonatomic, assign) NSUInteger maximumRestartsInWindow;
@property (nonatomic, assign) NSTimeInterval minimumHealthyRuntime;
/// Fractional random variation applied to restart delays. Range: 0...0.5.
@property (nonatomic, assign) double restartJitter;
@property (nonatomic, assign) NSTimeInterval gracefulShutdownTimeout;
@property (nonatomic, assign) BOOL logProcessLifecycle;

/// Parent descriptors every worker inherits, in order, as descriptors 3, 4, ...
/// (for example a listening socket shared by all workers). Requires a launcher
/// that supports descriptor inheritance, such as the default
/// SKSpawnProcessLauncher. Defaults to none.
@property (nonatomic, copy) NSArray<NSNumber *> *inheritedDescriptors;

/// When YES, each worker gets a private control socket as the next descriptor
/// after inheritedDescriptors, announced in SERVERKIT_WORKER_CONTROL_FD. A
/// worker writes "READY\n" on it once it serves requests, and sees end-of-file
/// if the supervisor goes away. Readiness drives -waitForReadyWorkers... and
/// rolling restarts. Defaults to NO.
@property (nonatomic, assign) BOOL providesWorkerControlChannel;

/// When YES, worker stdout and stderr lines are prefixed with "[web.N] " and
/// written to the supervisor's stdout and stderr. Defaults to NO.
@property (nonatomic, assign) BOOL prefixesWorkerOutput;

/// How long a rolling restart waits for each replacement worker to report
/// ready. Defaults to 30 seconds.
@property (nonatomic, assign) NSTimeInterval readinessTimeout;

+ (instancetype)configurationWithExecutablePath:(NSString *)executablePath
                                      arguments:(NSArray<NSString *> *)arguments;

- (instancetype)initWithExecutablePath:(NSString *)executablePath
                             arguments:(NSArray<NSString *> *)arguments;

@end

NS_ASSUME_NONNULL_END
