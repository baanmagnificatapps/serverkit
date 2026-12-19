#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

@interface SKJobQueueTests : XCTestCase
@end

@implementation SKJobQueueTests

- (void)testBoundedQueueRejectsWhenPendingCapacityIsFull {
    SKJobQueue *queue = [[SKJobQueue alloc] initWithMaxConcurrentJobs:1 maxPendingJobs:1];
    queue.logJobs = NO;
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t releaseJob = dispatch_semaphore_create(0);

    XCTAssertTrue([queue enqueue:^{
        dispatch_semaphore_signal(started);
        dispatch_semaphore_wait(releaseJob, DISPATCH_TIME_FOREVER);
    }]);

    XCTAssertEqual(dispatch_semaphore_wait(started,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);
    XCTAssertEqual(queue.pendingJobCount, (NSUInteger)1);
    XCTAssertFalse([queue enqueue:^{
    }]);

    dispatch_semaphore_signal(releaseJob);
    [queue waitUntilAllJobsAreFinished];
    XCTAssertEqual(queue.pendingJobCount, (NSUInteger)0);
}

- (void)testRetriesFailingJobsInMemory {
    SKJobQueue *queue = [[SKJobQueue alloc] initWithMaxConcurrentJobs:1 maxPendingJobs:2];
    queue.logJobs = NO;
    __block NSUInteger attempts = 0;

    XCTAssertTrue([queue enqueue:^{
        attempts += 1;
        if (attempts < 3) {
            [NSException raise:@"SKJobQueueTestException" format:@"attempt failed"];
        }
    } maxRetryAttempts:2]);

    [queue waitUntilAllJobsAreFinished];
    XCTAssertEqual(attempts, (NSUInteger)3);
    XCTAssertEqual(queue.pendingJobCount, (NSUInteger)0);
}

- (void)testShutdownRejectsNewJobs {
    SKJobQueue *queue = [[SKJobQueue alloc] initWithMaxConcurrentJobs:1 maxPendingJobs:2];
    queue.logJobs = NO;
    [queue shutdown];

    XCTAssertFalse([queue enqueue:^{
        XCTFail(@"Shutdown queue must not run new jobs.");
    }]);
}

- (void)testTimedWaitReportsWhetherJobsDrained {
    SKJobQueue *queue = [[SKJobQueue alloc] initWithMaxConcurrentJobs:1 maxPendingJobs:1];
    queue.logJobs = NO;
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t releaseJob = dispatch_semaphore_create(0);

    XCTAssertTrue([queue enqueue:^{
        dispatch_semaphore_signal(started);
        dispatch_semaphore_wait(releaseJob, DISPATCH_TIME_FOREVER);
    }]);
    XCTAssertEqual(dispatch_semaphore_wait(started,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);

    [queue shutdown];
    XCTAssertFalse([queue waitUntilAllJobsAreFinishedWithTimeout:0.05]);
    dispatch_semaphore_signal(releaseJob);
    XCTAssertTrue([queue waitUntilAllJobsAreFinishedWithTimeout:1.0]);
    XCTAssertEqual(queue.pendingJobCount, (NSUInteger)0);
}

@end
