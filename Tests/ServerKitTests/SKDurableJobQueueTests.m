#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>

@interface SKFakeDurableJobStore : NSObject <SKDurableJobStore>
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary<NSString *, id> *> *jobs;
@property (nonatomic, assign) BOOL schemaEnsured;
@property (nonatomic, assign) NSUInteger leaseRenewalCount;
@end

@implementation SKFakeDurableJobStore

- (instancetype)init {
    self = [super init];
    if (self) {
        _jobs = [NSMutableArray array];
    }
    return self;
}

- (BOOL)ensureSchemaWithError:(NSError **)error {
    self.schemaEnsured = YES;
    return YES;
}

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *,id> *)arguments
            maxAttempts:(NSUInteger)maxAttempts
                  runAt:(NSDate *)runAt
               priority:(NSInteger)priority
                  error:(NSError **)error {
    [self.jobs addObject:[@{
        @"id": [NSString stringWithFormat:@"%lu", (unsigned long)(self.jobs.count + 1)],
        @"name": jobName,
        @"arguments": arguments ?: @{},
        @"attempts": @0,
        @"maxAttempts": @(maxAttempts),
        @"runAt": runAt ?: [NSDate date],
        @"priority": @(priority),
        @"claimToken": @"",
        @"status": @"ready"
    } mutableCopy]];
    return YES;
}

- (SKDurableJob *)claimNextJobWithWorkerID:(NSString *)workerID error:(NSError **)error {
    NSDate *now = [NSDate date];
    for (NSMutableDictionary<NSString *, id> *record in self.jobs) {
        if (![record[@"status"] isEqual:@"ready"] ||
            [record[@"runAt"] compare:now] == NSOrderedDescending) {
            continue;
        }

        NSUInteger attempts = [record[@"attempts"] unsignedIntegerValue] + 1;
        NSString *claimToken = [[NSUUID UUID] UUIDString];
        record[@"attempts"] = @(attempts);
        record[@"status"] = @"running";
        record[@"lockedBy"] = workerID ?: @"";
        record[@"claimToken"] = claimToken;
        return [[SKDurableJob alloc] initWithJobID:record[@"id"]
                                       claimToken:claimToken
                                             name:record[@"name"]
                                        arguments:record[@"arguments"]
                                         attempts:attempts
                                      maxAttempts:[record[@"maxAttempts"] unsignedIntegerValue]];
    }
    return nil;
}

- (BOOL)markJobCompletedWithID:(NSString *)jobID
                     claimToken:(NSString *)claimToken
                          error:(NSError **)error {
    NSMutableDictionary<NSString *, id> *record = [self claimedRecordWithID:jobID claimToken:claimToken error:error];
    if (record == nil) {
        return NO;
    }
    record[@"status"] = @"completed";
    record[@"claimToken"] = @"";
    return YES;
}

- (BOOL)renewLeaseForJobID:(NSString *)jobID
                claimToken:(NSString *)claimToken
                     error:(NSError **)error {
    if ([self claimedRecordWithID:jobID claimToken:claimToken error:error] == nil) {
        return NO;
    }
    self.leaseRenewalCount += 1;
    return YES;
}

- (BOOL)retryJobWithID:(NSString *)jobID
            claimToken:(NSString *)claimToken
                 runAt:(NSDate *)runAt
          errorMessage:(NSString *)errorMessage
                 error:(NSError **)error {
    NSMutableDictionary<NSString *, id> *record = [self claimedRecordWithID:jobID claimToken:claimToken error:error];
    if (record == nil) {
        return NO;
    }
    record[@"status"] = @"ready";
    record[@"runAt"] = runAt ?: [NSDate date];
    record[@"lastError"] = errorMessage ?: @"";
    record[@"claimToken"] = @"";
    return YES;
}

- (BOOL)markJobFailedWithID:(NSString *)jobID
                 claimToken:(NSString *)claimToken
               errorMessage:(NSString *)errorMessage
                      error:(NSError **)error {
    NSMutableDictionary<NSString *, id> *record = [self claimedRecordWithID:jobID claimToken:claimToken error:error];
    if (record == nil) {
        return NO;
    }
    record[@"status"] = @"failed";
    record[@"lastError"] = errorMessage ?: @"";
    record[@"claimToken"] = @"";
    return YES;
}

- (NSMutableDictionary<NSString *, id> *)recordWithID:(NSString *)jobID {
    for (NSMutableDictionary<NSString *, id> *record in self.jobs) {
        if ([record[@"id"] isEqual:jobID]) {
            return record;
        }
    }
    return nil;
}

- (NSMutableDictionary<NSString *, id> *)claimedRecordWithID:(NSString *)jobID
                                                  claimToken:(NSString *)claimToken
                                                       error:(NSError **)error {
    NSMutableDictionary<NSString *, id> *record = [self recordWithID:jobID];
    if ([record[@"status"] isEqual:@"running"] &&
        [record[@"claimToken"] isEqual:claimToken ?: @""]) {
        return record;
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"ServerKitTests.FakeDurableJobStore"
                                     code:1
                                 userInfo:@{ NSLocalizedDescriptionKey: @"stale claim" }];
    }
    return nil;
}

@end

@interface SKDurableJobQueueTests : XCTestCase
@end

@implementation SKDurableJobQueueTests

- (void)testEnsuresSchemaAndEnqueuesDurableJob {
    SKFakeDurableJobStore *store = [[SKFakeDurableJobStore alloc] init];
    SKJobRegistry *registry = [[SKJobRegistry alloc] init];
    SKDurableJobQueue *queue = [[SKDurableJobQueue alloc] initWithStore:store
                                                               registry:registry
                                                               workerID:@"test-worker"];
    queue.logJobs = NO;
    queue.defaultMaxAttempts = 3;

    XCTAssertTrue([queue ensureSchemaWithError:NULL]);
    XCTAssertTrue(store.schemaEnsured);
    XCTAssertTrue([queue enqueueJobNamed:@"demo"
                               arguments:@{ @"id": @"42" }
                                   error:NULL]);

    NSDictionary<NSString *, id> *record = store.jobs.firstObject;
    XCTAssertEqualObjects(record[@"name"], @"demo");
    XCTAssertEqualObjects(record[@"arguments"][@"id"], @"42");
    XCTAssertEqualObjects(record[@"maxAttempts"], @3);
}

- (void)testRunOnceCompletesRegisteredJob {
    SKFakeDurableJobStore *store = [[SKFakeDurableJobStore alloc] init];
    SKJobRegistry *registry = [[SKJobRegistry alloc] init];
    __block NSString *handledID = nil;
    [registry registerJobNamed:@"demo" handler:^(NSDictionary<NSString *,id> *arguments) {
        handledID = arguments[@"id"];
    }];

    SKDurableJobQueue *queue = [[SKDurableJobQueue alloc] initWithStore:store
                                                               registry:registry
                                                               workerID:@"test-worker"];
    queue.logJobs = NO;
    XCTAssertTrue([queue enqueueJobNamed:@"demo" arguments:@{ @"id": @"42" } error:NULL]);
    XCTAssertTrue([queue runOnceWithError:NULL]);

    XCTAssertEqualObjects(handledID, @"42");
    XCTAssertEqualObjects(store.jobs.firstObject[@"status"], @"completed");
}

- (void)testRunOnceRetriesExceptionThenCompletesLater {
    SKFakeDurableJobStore *store = [[SKFakeDurableJobStore alloc] init];
    SKJobRegistry *registry = [[SKJobRegistry alloc] init];
    __block NSUInteger attempts = 0;
    [registry registerJobNamed:@"flaky" handler:^(__unused NSDictionary<NSString *,id> *arguments) {
        attempts += 1;
        if (attempts == 1) {
            [NSException raise:@"SKDurableJobTestException" format:@"first attempt"];
        }
    }];

    SKDurableJobQueue *queue = [[SKDurableJobQueue alloc] initWithStore:store
                                                               registry:registry
                                                               workerID:@"test-worker"];
    queue.logJobs = NO;
    queue.retryDelay = 0;
    XCTAssertTrue([queue enqueueJobNamed:@"flaky"
                               arguments:@{}
                             maxAttempts:2
                                   runAt:[NSDate date]
                                priority:0
                                   error:NULL]);

    XCTAssertTrue([queue runOnceWithError:NULL]);
    XCTAssertEqualObjects(store.jobs.firstObject[@"status"], @"ready");

    XCTAssertTrue([queue runOnceWithError:NULL]);
    XCTAssertEqualObjects(store.jobs.firstObject[@"status"], @"completed");
    XCTAssertEqual(attempts, (NSUInteger)2);
}

- (void)testRunOnceFailsUnknownJob {
    SKFakeDurableJobStore *store = [[SKFakeDurableJobStore alloc] init];
    SKJobRegistry *registry = [[SKJobRegistry alloc] init];
    SKDurableJobQueue *queue = [[SKDurableJobQueue alloc] initWithStore:store
                                                               registry:registry
                                                               workerID:@"test-worker"];
    queue.logJobs = NO;

    XCTAssertTrue([queue enqueueJobNamed:@"missing" arguments:@{} error:NULL]);
    XCTAssertTrue([queue runOnceWithError:NULL]);

    XCTAssertEqualObjects(store.jobs.firstObject[@"status"], @"failed");
}

- (void)testStoreRejectsStaleDurableJobClaimTransitions {
    SKFakeDurableJobStore *store = [[SKFakeDurableJobStore alloc] init];
    XCTAssertTrue([store enqueueJobNamed:@"demo"
                               arguments:@{}
                             maxAttempts:1
                                   runAt:[NSDate date]
                                priority:0
                                   error:NULL]);
    SKDurableJob *job = [store claimNextJobWithWorkerID:@"worker-1" error:NULL];
    NSError *error = nil;

    XCTAssertFalse([store markJobCompletedWithID:job.jobID claimToken:@"wrong-token" error:&error]);
    XCTAssertEqualObjects(store.jobs.firstObject[@"status"], @"running");
    XCTAssertEqualObjects(store.jobs.firstObject[@"claimToken"], job.claimToken);

    XCTAssertTrue([store markJobCompletedWithID:job.jobID claimToken:job.claimToken error:&error]);
    XCTAssertEqualObjects(store.jobs.firstObject[@"status"], @"completed");
}

- (void)testRegistryRejectsInvalidRegistration {
    SKJobRegistry *registry = [[SKJobRegistry alloc] init];
    XCTAssertThrowsSpecificNamed([registry registerJobNamed:@""
                                                   handler:^(__unused NSDictionary<NSString *,id> *arguments) {
    }],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testRegistryRejectsDuplicateRegistration {
    SKJobRegistry *registry = [[SKJobRegistry alloc] init];
    [registry registerJobNamed:@"demo" handler:^(__unused NSDictionary<NSString *,id> *arguments) {
    }];

    XCTAssertThrowsSpecificNamed([registry registerJobNamed:@"demo"
                                                   handler:^(__unused NSDictionary<NSString *,id> *arguments) {
    }],
                                 NSException,
                                 NSInvalidArgumentException);
}

@end
