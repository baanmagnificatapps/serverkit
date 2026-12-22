#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

#include <unistd.h>

@interface SKExecutorTests : XCTestCase
@end

@implementation SKExecutorTests

- (void)testInlineExecutorRunsSynchronously {
    SKInlineExecutor *executor = [[SKInlineExecutor alloc] init];
    __block int count = 0;
    [executor submit:^{
        count++;
    }];
    [executor submit:^{
        count++;
    }];
    XCTAssertEqual(count, 2);
}

- (void)testOperationQueueExecutorRespectsMaxConcurrency {
    SKOperationQueueExecutor *executor =
        [[SKOperationQueueExecutor alloc] initWithMaxConcurrentRequests:2];

    __block int active = 0;
    __block int peak = 0;
    NSLock *lock = [[NSLock alloc] init];
    dispatch_group_t group = dispatch_group_create();

    for (int i = 0; i < 6; i++) {
        dispatch_group_enter(group);
        [executor submit:^{
            [lock lock];
            active++;
            if (active > peak) {
                peak = active;
            }
            [lock unlock];

            [NSThread sleepForTimeInterval:0.05];

            [lock lock];
            active--;
            [lock unlock];

            dispatch_group_leave(group);
        }];
    }

    long result = dispatch_group_wait(group,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)));
    XCTAssertEqual(result, 0L, @"Timed out waiting for executor to finish");
    XCTAssertEqual(peak, 2, @"Expected exactly 2 concurrent blocks for maxConcurrentRequests = 2");
}

- (void)testOperationCompletionIsObservableForBothSubmissionPaths {
    SKOperationQueueExecutor *executor =
        [[SKOperationQueueExecutor alloc] initWithMaxConcurrentRequests:2];
    executor.queue.suspended = YES;
    [executor submit:^{}];
    XCTAssertTrue([executor trySubmit:^{}]);
    NSArray<NSOperation *> *operations = executor.queue.operations;
    XCTAssertEqual(operations.count, (NSUInteger)2);
    for (NSOperation *operation in operations) {
        XCTAssertFalse([[operation valueForKey:@"isFinished"] boolValue]);
        XCTAssertFalse([[operation valueForKey:@"isCancelled"] boolValue]);
    }
    executor.queue.suspended = NO;
    [executor.queue waitUntilAllOperationsAreFinished];
    for (NSOperation *operation in operations) {
        XCTAssertTrue(operation.isFinished);
        XCTAssertTrue([[operation valueForKey:@"isFinished"] boolValue]);
        XCTAssertFalse([[operation valueForKey:@"isExecuting"] boolValue]);
    }
}

- (void)testBoundedSubmissionRejectsWorkInsteadOfGrowingTheQueue {
    SKOperationQueueExecutor *executor =
        [[SKOperationQueueExecutor alloc] initWithMaxConcurrentRequests:1];
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);

    XCTAssertTrue([executor trySubmit:^{
        dispatch_semaphore_signal(started);
        dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
    }]);
    XCTAssertEqual(dispatch_semaphore_wait(started,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);
    XCTAssertFalse([executor trySubmit:^{}]);
    XCTAssertEqual(executor.queue.operationCount, (NSUInteger)1);

    dispatch_semaphore_signal(release);
    [executor.queue waitUntilAllOperationsAreFinished];
    XCTAssertTrue([executor trySubmit:^{}]);
    [executor.queue waitUntilAllOperationsAreFinished];
}


- (void)testDispatchExecutorBoundsTrySubmitAndTracksInFlightWork {
    SKDispatchExecutor *executor = [[SKDispatchExecutor alloc] initWithMaxConcurrentRequests:2];
    XCTAssertEqual(executor.maxConcurrentRequests, 2);
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    dispatch_group_t group = dispatch_group_create();

    for (int i = 0; i < 2; i++) {
        dispatch_group_enter(group);
        XCTAssertTrue([executor trySubmit:^{
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
            dispatch_group_leave(group);
        }]);
    }
    for (int i = 0; i < 2; i++) {
        XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0L);
    }
    XCTAssertEqual(executor.inFlightCount, 2);
    __block BOOL rejectedRan = NO;
    XCTAssertFalse([executor trySubmit:^{ rejectedRan = YES; }]);
    XCTAssertEqual(executor.inFlightCount, 2);

    // -submit: is not bounded: internal notifications still run while full.
    dispatch_semaphore_t unbounded = dispatch_semaphore_create(0);
    [executor submit:^{ dispatch_semaphore_signal(unbounded); }];
    XCTAssertEqual(dispatch_semaphore_wait(unbounded, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0L);

    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0L);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (executor.inFlightCount != 0 && deadline.timeIntervalSinceNow > 0) usleep(1000);
    XCTAssertEqual(executor.inFlightCount, 0);
    XCTAssertFalse(rejectedRan);

    dispatch_semaphore_t accepted = dispatch_semaphore_create(0);
    XCTAssertTrue([executor trySubmit:^{ dispatch_semaphore_signal(accepted); }]);
    XCTAssertEqual(dispatch_semaphore_wait(accepted, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0L);
}

- (void)testDispatchExecutorRunsAdmittedWorkConcurrently {
    SKDispatchExecutor *executor = [[SKDispatchExecutor alloc] initWithMaxConcurrentRequests:4];
    __block int active = 0;
    __block int peak = 0;
    NSLock *lock = [[NSLock alloc] init];
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 4; i++) {
        dispatch_group_enter(group);
        XCTAssertTrue([executor trySubmit:^{
            [lock lock];
            active++;
            peak = MAX(peak, active);
            [lock unlock];
            [NSThread sleepForTimeInterval:0.1];
            [lock lock];
            active--;
            [lock unlock];
            dispatch_group_leave(group);
        }]);
    }
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
    XCTAssertGreaterThan(peak, 1);
}

@end
