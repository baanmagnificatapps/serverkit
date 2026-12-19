#import "../Platform/SKPlatform.h"
#import "SKDurableJobQueue.h"

static NSString *SKDurableJobErrorMessageFromException(NSException *exception) {
    return [NSString stringWithFormat:@"%@: %@",
            exception.name ?: @"NSException",
            exception.reason ?: @""];
}

@implementation SKDurableJobQueue

- (instancetype)initWithStore:(id<SKDurableJobStore>)store registry:(SKJobRegistry *)registry {
    NSString *workerID = [NSString stringWithFormat:@"%@-%@",
                          [[NSProcessInfo processInfo] hostName],
                          [[NSUUID UUID] UUIDString]];
    return [self initWithStore:store registry:registry workerID:workerID];
}

- (instancetype)initWithStore:(id<SKDurableJobStore>)store
                     registry:(SKJobRegistry *)registry
                     workerID:(NSString *)workerID {
    if (store == nil || registry == nil || workerID.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Durable job queue requires a store, registry, and worker ID."];
    }

    self = [super init];
    if (self) {
        _store = store;
        _registry = registry;
        _workerID = [workerID copy];
        _defaultMaxAttempts = 1;
        _retryDelay = 5.0;
        _leaseHeartbeatInterval = 20.0;
        _logJobs = YES;
    }
    return self;
}

- (BOOL)ensureSchemaWithError:(NSError **)error {
    return [self.store ensureSchemaWithError:error];
}

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *, id> *)arguments
                  error:(NSError **)error {
    return [self enqueueJobNamed:jobName
                       arguments:arguments
                     maxAttempts:self.defaultMaxAttempts
                           runAt:[NSDate date]
                        priority:0
                           error:error];
}

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *, id> *)arguments
            maxAttempts:(NSUInteger)maxAttempts
                  runAt:(NSDate *)runAt
               priority:(NSInteger)priority
                  error:(NSError **)error {
    NSUInteger attempts = MAX((NSUInteger)1, maxAttempts);
    BOOL enqueued = [self.store enqueueJobNamed:jobName
                                      arguments:arguments ?: @{}
                                    maxAttempts:attempts
                                          runAt:runAt ?: [NSDate date]
                                       priority:priority
                                          error:error];
    if (enqueued) {
        [self log:[NSString stringWithFormat:@"enqueued durable job %@", jobName]];
    }
    return enqueued;
}

- (BOOL)runOnceWithError:(NSError **)error {
    SKDurableJob *job = [self.store claimNextJobWithWorkerID:self.workerID error:error];
    if (job == nil) {
        return NO;
    }

    SKDurableJobHandler handler = [self.registry handlerForJobNamed:job.name];
    if (handler == nil) {
        NSString *message = [NSString stringWithFormat:@"No handler registered for durable job %@",
                             job.name];
        [self log:message];
        return [self.store markJobFailedWithID:job.jobID
                                    claimToken:job.claimToken
                                  errorMessage:message
                                         error:error];
    }

    NSTimeInterval heartbeatInterval = MAX(1.0, self.leaseHeartbeatInterval);
    dispatch_queue_t heartbeatQueue =
        dispatch_queue_create("serverkit.durable-job.lease", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t heartbeat =
        dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, heartbeatQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_timer(heartbeat,
                              dispatch_time(DISPATCH_TIME_NOW,
                                            (int64_t)(heartbeatInterval * NSEC_PER_SEC)),
                              (uint64_t)(heartbeatInterval * NSEC_PER_SEC),
                              (uint64_t)(0.25 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(heartbeat, ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        NSError *renewalError = nil;
        if (![strongSelf.store renewLeaseForJobID:job.jobID
                                      claimToken:job.claimToken
                                           error:&renewalError]) {
            [strongSelf log:[NSString stringWithFormat:
                @"lost durable job lease for %@: %@",
                job.name,
                renewalError.localizedDescription ?: @"claim is no longer active"]];
        }
    });
    dispatch_resume(heartbeat);

    __block NSException *handlerException = nil;
    @try {
        [self log:[NSString stringWithFormat:@"started durable job %@ attempt %lu",
                   job.name,
                   (unsigned long)job.attempts]];
        handler(job.arguments);
    } @catch (NSException *exception) {
        handlerException = exception;
    } @finally {
        dispatch_source_cancel(heartbeat);
        dispatch_sync(heartbeatQueue, ^{});
        SKDispatchRelease(heartbeat);
        SKDispatchRelease(heartbeatQueue);
    }

    if (handlerException == nil) {
        if (![self.store markJobCompletedWithID:job.jobID
                                     claimToken:job.claimToken
                                          error:error]) {
            return NO;
        }
        [self log:[NSString stringWithFormat:@"completed durable job %@", job.name]];
    } else {
        NSString *message = SKDurableJobErrorMessageFromException(handlerException);
        if (job.attempts < job.maxAttempts) {
            NSDate *retryAt = [NSDate dateWithTimeIntervalSinceNow:self.retryDelay];
            if (![self.store retryJobWithID:job.jobID
                                 claimToken:job.claimToken
                                      runAt:retryAt
                               errorMessage:message
                                      error:error]) {
                return NO;
            }
            [self log:[NSString stringWithFormat:@"retrying durable job %@ after %@",
                       job.name,
                       message]];
        } else {
            if (![self.store markJobFailedWithID:job.jobID
                                      claimToken:job.claimToken
                                    errorMessage:message
                                           error:error]) {
                return NO;
            }
            [self log:[NSString stringWithFormat:@"failed durable job %@ after %@",
                       job.name,
                       message]];
        }
    }

    return YES;
}

- (void)runUntilStopped:(BOOL (^)(void))shouldStop
           pollInterval:(NSTimeInterval)pollInterval {
    NSTimeInterval interval = MAX(0.05, pollInterval);
    while (shouldStop == nil || !shouldStop()) {
        @autoreleasepool {
            NSError *error = nil;
            BOOL worked = [self runOnceWithError:&error];
            if (!worked) {
                if (error != nil) {
                    [self log:[NSString stringWithFormat:@"durable job runner error: %@",
                               error.localizedDescription]];
                }
                [NSThread sleepForTimeInterval:interval];
            }
        }
    }
}

- (void)log:(NSString *)message {
    if (self.logJobs) {
        NSLog(@"ServerKit %@", message);
    }
}

@end
