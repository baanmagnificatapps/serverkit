#import <Foundation/Foundation.h>

#import <ServerKit/SKDurableJob.h>
#import <ServerKit/SKJobRegistry.h>

NS_ASSUME_NONNULL_BEGIN

/// Durable background job queue. Web processes enqueue jobs; a separate runner
/// process repeatedly calls -runOnceWithError: or -runUntilStopped:pollInterval:.
@interface SKDurableJobQueue : NSObject

@property (nonatomic, strong, readonly) id<SKDurableJobStore> store;
@property (nonatomic, strong, readonly) SKJobRegistry *registry;
@property (nonatomic, copy, readonly) NSString *workerID;
@property (nonatomic, assign) NSUInteger defaultMaxAttempts;
@property (nonatomic, assign) NSTimeInterval retryDelay;
/// Interval between lease renewals while a handler is running.
@property (nonatomic, assign) NSTimeInterval leaseHeartbeatInterval;
@property (nonatomic, assign) BOOL logJobs;

- (instancetype)initWithStore:(id<SKDurableJobStore>)store registry:(SKJobRegistry *)registry;
- (instancetype)initWithStore:(id<SKDurableJobStore>)store
                     registry:(SKJobRegistry *)registry
                     workerID:(NSString *)workerID;

- (BOOL)ensureSchemaWithError:(NSError **)error;

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *, id> *)arguments
                  error:(NSError **)error;

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *, id> *)arguments
            maxAttempts:(NSUInteger)maxAttempts
                  runAt:(NSDate *)runAt
               priority:(NSInteger)priority
                  error:(NSError **)error;

/// Claims and performs at most one job. Returns YES when a job was claimed,
/// even if the job itself failed and was retried or marked failed.
- (BOOL)runOnceWithError:(NSError **)error;

/// Runs until the stop block returns YES. Use this from a separate worker
/// command or process, not from a request handler.
- (void)runUntilStopped:(BOOL (^)(void))shouldStop
           pollInterval:(NSTimeInterval)pollInterval;

@end

NS_ASSUME_NONNULL_END
