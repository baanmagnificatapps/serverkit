#import "SKJobQueue.h"
#import "SKBlockOperationPrivate.h"

@interface SKJobQueue ()
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) NSCondition *stateCondition;
@property (nonatomic, assign) NSUInteger mutablePendingJobCount;
@property (nonatomic, assign) unsigned long long nextJobID;
@property (nonatomic, assign, getter=isShutdown) BOOL shutdown;
@end

@implementation SKJobQueue

- (instancetype)init {
    return [self initWithMaxConcurrentJobs:2 maxPendingJobs:100];
}

- (instancetype)initWithMaxConcurrentJobs:(NSInteger)maxConcurrentJobs
                           maxPendingJobs:(NSUInteger)maxPendingJobs {
    self = [super init];
    if (self) {
        _queue = [[NSOperationQueue alloc] init];
        _queue.name = @"com.serverkit.job-queue";
        _queue.maxConcurrentOperationCount = MAX(1, maxConcurrentJobs);
        _stateCondition = [[NSCondition alloc] init];
        _maxPendingJobs = MAX((NSUInteger)1, maxPendingJobs);
        _logJobs = YES;
    }
    return self;
}

- (void)setMaxConcurrentJobs:(NSInteger)maxConcurrentJobs {
    self.queue.maxConcurrentOperationCount = MAX(1, maxConcurrentJobs);
}

- (NSInteger)maxConcurrentJobs {
    return self.queue.maxConcurrentOperationCount;
}

- (void)setMaxPendingJobs:(NSUInteger)maxPendingJobs {
    _maxPendingJobs = MAX((NSUInteger)1, maxPendingJobs);
}

- (NSUInteger)pendingJobCount {
    [self.stateCondition lock];
    NSUInteger count = self.mutablePendingJobCount;
    [self.stateCondition unlock];
    return count;
}

// Borrow only until the immediate typed copy. ARC's implicit parameter
// retain can otherwise leak a copy of a caller's stack block on libobjc2.
- (BOOL)enqueue:(SKJobBlock __unsafe_unretained)job {
    SKJobBlock ownedJob = job;
    return [self enqueue:ownedJob maxRetryAttempts:self.defaultMaxRetryAttempts];
}

- (BOOL)enqueue:(SKJobBlock __unsafe_unretained)job maxRetryAttempts:(NSUInteger)maxRetryAttempts {
    if (job == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Job block cannot be nil."];
    }

    SKJobBlock copiedJob = [job copy];
    unsigned long long jobID = 0;
    [self.stateCondition lock];
    if (self.isShutdown || self.mutablePendingJobCount >= self.maxPendingJobs) {
        [self.stateCondition unlock];
        return NO;
    }
    self.mutablePendingJobCount += 1;
    self.nextJobID += 1;
    jobID = self.nextJobID;
    [self.stateCondition unlock];

    [self logJobID:jobID message:@"enqueued"];
    SKAddBlockOperation(self.queue, ^{
        @try {
            [self performJob:copiedJob jobID:jobID maxRetryAttempts:maxRetryAttempts];
        } @finally {
            [self.stateCondition lock];
            self.mutablePendingJobCount -= 1;
            [self.stateCondition broadcast];
            [self.stateCondition unlock];
        }
    });
    return YES;
}

- (void)performJob:(SKJobBlock)job
             jobID:(unsigned long long)jobID
  maxRetryAttempts:(NSUInteger)maxRetryAttempts {
    NSUInteger maxAttempts = maxRetryAttempts + 1;
    for (NSUInteger attempt = 1; attempt <= maxAttempts; attempt += 1) {
        @autoreleasepool {
            @try {
                [self logJobID:jobID
                       message:[NSString stringWithFormat:@"started attempt %lu",
                                (unsigned long)attempt]];
                job();
                [self logJobID:jobID
                       message:[NSString stringWithFormat:@"succeeded attempt %lu",
                                (unsigned long)attempt]];
                return;
            } @catch (NSException *exception) {
                if (attempt < maxAttempts) {
                    [self logJobID:jobID
                           message:[NSString stringWithFormat:
                                    @"retrying after exception %@: %@",
                                    exception.name,
                                    exception.reason ?: @""]];
                    continue;
                }
                [self logJobID:jobID
                       message:[NSString stringWithFormat:
                                @"failed after %lu attempt(s): %@ %@",
                                (unsigned long)attempt,
                                exception.name,
                                exception.reason ?: @""]];
            }
        }
    }
}

- (void)shutdown {
    [self.stateCondition lock];
    self.shutdown = YES;
    [self.stateCondition broadcast];
    [self.stateCondition unlock];
}

- (void)waitUntilAllJobsAreFinished {
    [self.queue waitUntilAllOperationsAreFinished];
}

- (BOOL)waitUntilAllJobsAreFinishedWithTimeout:(NSTimeInterval)timeout {
    if (timeout < 0.0) {
        timeout = 0.0;
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [self.stateCondition lock];
    while (self.mutablePendingJobCount > 0) {
        if (timeout == 0.0 || ![self.stateCondition waitUntilDate:deadline]) {
            BOOL drained = self.mutablePendingJobCount == 0;
            [self.stateCondition unlock];
            return drained;
        }
    }
    [self.stateCondition unlock];
    return YES;
}

- (void)logJobID:(unsigned long long)jobID message:(NSString *)message {
    if (!self.logJobs) {
        return;
    }
    NSString *escaped = [[message stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                         stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    escaped = [[escaped stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"]
               stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    NSLog(@"ServerKit event=job_lifecycle job_id=%llu message=\"%@\"", jobID, escaped);
}

@end
