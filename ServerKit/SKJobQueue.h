#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A synchronous in-process background job.
typedef void (^SKJobBlock)(void);

/// Runs background jobs on a bounded NSOperationQueue separate from request
/// handling. Jobs are in-memory only: pending work is not persisted across
/// process restarts.
@interface SKJobQueue : NSObject

/// Maximum number of jobs that run concurrently. Defaults to 2.
@property (nonatomic, assign) NSInteger maxConcurrentJobs;

/// Maximum number of accepted jobs, including running and waiting jobs.
/// Defaults to 100.
@property (nonatomic, assign) NSUInteger maxPendingJobs;

/// Number of retries after the initial attempt when a job raises an exception.
/// Defaults to 0.
@property (nonatomic, assign) NSUInteger defaultMaxRetryAttempts;

/// Whether enqueue/start/success/retry/failure events are logged. Defaults to YES.
@property (nonatomic, assign) BOOL logJobs;

/// Number of jobs currently running or waiting to run.
@property (nonatomic, assign, readonly) NSUInteger pendingJobCount;

- (instancetype)init;
- (instancetype)initWithMaxConcurrentJobs:(NSInteger)maxConcurrentJobs
                           maxPendingJobs:(NSUInteger)maxPendingJobs;

/// Enqueues a job using defaultMaxRetryAttempts. Returns NO when the queue is
/// saturated or has been shut down.
- (BOOL)enqueue:(SKJobBlock)job;

/// Enqueues a job with an explicit retry count. Returns NO when the queue is
/// saturated or has been shut down.
- (BOOL)enqueue:(SKJobBlock)job maxRetryAttempts:(NSUInteger)maxRetryAttempts;

/// Prevents new jobs from being accepted. Already accepted jobs are allowed to
/// finish unless the process exits.
- (void)shutdown;

/// Blocks until all accepted jobs finish.
- (void)waitUntilAllJobsAreFinished;

/// Blocks until all accepted jobs finish or the timeout expires.
- (BOOL)waitUntilAllJobsAreFinishedWithTimeout:(NSTimeInterval)timeout;

@end

NS_ASSUME_NONNULL_END
