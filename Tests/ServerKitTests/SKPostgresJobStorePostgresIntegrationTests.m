#import <XCTest/XCTest.h>

#import <DatabaseKit/DatabaseKit.h>
#import <PostgresKit/PostgresKit.h>
#import <ServerKit/ServerKit.h>

@interface SKPostgresJobStorePostgresIntegrationTests : XCTestCase
@end

@implementation SKPostgresJobStorePostgresIntegrationTests

- (void)testDurableJobLifecycleAgainstPostgres {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *queueName = [self uniqueNameWithPrefix:@"durable"];
    SKPostgresJobStore *store = [[SKPostgresJobStore alloc] initWithConnectionString:databaseURL
                                                                           queueName:queueName];
    PGKConnectionPool *database = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                   maximumConnections:2];
    NSError *error = nil;

    @try {
        XCTAssertTrue([store ensureSchemaWithError:&error]);
        XCTAssertNil(error);

        XCTAssertTrue([store enqueueJobNamed:@"integration.echo"
                                   arguments:@{ @"message": @"hello" }
                                 maxAttempts:3
                                       runAt:[NSDate dateWithTimeIntervalSinceNow:-1]
                                    priority:5
                                       error:&error]);
        XCTAssertNil(error);

        SKDurableJob *job = [store claimNextJobWithWorkerID:@"worker-a" error:&error];
        XCTAssertNil(error);
        XCTAssertNotNil(job);
        XCTAssertEqualObjects(job.name, @"integration.echo");
        XCTAssertEqualObjects(job.arguments[@"message"], @"hello");
        XCTAssertEqual(job.attempts, (NSUInteger)1);
        XCTAssertEqual(job.maxAttempts, (NSUInteger)3);
        XCTAssertTrue(job.claimToken.length > 0);
        XCTAssertTrue([store renewLeaseForJobID:job.jobID
                                    claimToken:job.claimToken
                                         error:&error]);
        XCTAssertNil(error);

        NSError *staleError = nil;
        XCTAssertFalse([store markJobCompletedWithID:job.jobID
                                          claimToken:@"stale-token"
                                               error:&staleError]);
        XCTAssertNotNil(staleError);

        XCTAssertTrue([store markJobCompletedWithID:job.jobID
                                         claimToken:job.claimToken
                                              error:&error]);
        XCTAssertNil(error);

        DBKResult *result = [database execute:@"SELECT status FROM serverkit.serverkit_jobs WHERE id = $1::bigint"
                                   parameters:@[ job.jobID ]
                                        error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"status"], @"completed");

        result = [database execute:@"SELECT COUNT(*) AS count FROM serverkit.serverkit_successful_runs WHERE job_id = $1::bigint"
                        parameters:@[ job.jobID ]
                             error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"count"], @"1");
    } @finally {
        [self cleanupQueue:queueName database:database];
        [database disconnectAll];
    }
}

- (void)testExpiredLeaseIsRecoveredAndRotatesClaimToken {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *queueName = [self uniqueNameWithPrefix:@"lease"];
    SKPostgresJobStore *store = [[SKPostgresJobStore alloc] initWithConnectionString:databaseURL
                                                                           queueName:queueName];
    PGKConnectionPool *database = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                   maximumConnections:2];
    NSError *error = nil;

    @try {
        XCTAssertTrue([store ensureSchemaWithError:&error]);
        XCTAssertTrue([store enqueueJobNamed:@"integration.lease"
                                   arguments:@{}
                                 maxAttempts:3
                                       runAt:[NSDate dateWithTimeIntervalSinceNow:-1]
                                    priority:0
                                       error:&error]);
        SKDurableJob *firstClaim = [store claimNextJobWithWorkerID:@"worker-a" error:&error];
        XCTAssertNotNil(firstClaim);

        XCTAssertNotNil([database execute:
            @"UPDATE serverkit.serverkit_jobs SET lease_expires_at = now() - interval '1 second' "
             "WHERE id = $1::bigint"
                                 parameters:@[ firstClaim.jobID ]
                                      error:&error]);

        XCTAssertNil([store claimNextJobWithWorkerID:@"worker-b" error:&error]);
        SKDurableJob *recoveredClaim = [store claimNextJobWithWorkerID:@"worker-b" error:&error];
        XCTAssertNotNil(recoveredClaim);
        XCTAssertEqualObjects(recoveredClaim.jobID, firstClaim.jobID);
        XCTAssertNotEqualObjects(recoveredClaim.claimToken, firstClaim.claimToken);
        XCTAssertEqual(recoveredClaim.attempts, (NSUInteger)2);

        NSError *staleError = nil;
        XCTAssertFalse([store markJobCompletedWithID:firstClaim.jobID
                                          claimToken:firstClaim.claimToken
                                               error:&staleError]);
        XCTAssertNotNil(staleError);
        XCTAssertTrue([store markJobCompletedWithID:recoveredClaim.jobID
                                         claimToken:recoveredClaim.claimToken
                                              error:&error]);
    } @finally {
        [self cleanupQueue:queueName database:database];
        [database disconnectAll];
    }
}

- (void)testRetryAndFailureLifecycleAgainstPostgres {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *queueName = [self uniqueNameWithPrefix:@"retry"];
    SKPostgresJobStore *store = [[SKPostgresJobStore alloc] initWithConnectionString:databaseURL
                                                                           queueName:queueName];
    PGKConnectionPool *database = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                   maximumConnections:2];
    NSError *error = nil;

    @try {
        XCTAssertTrue([store ensureSchemaWithError:&error]);
        XCTAssertNil(error);
        XCTAssertTrue([store enqueueJobNamed:@"integration.retry"
                                   arguments:@{ @"step": @"one" }
                                 maxAttempts:2
                                       runAt:[NSDate dateWithTimeIntervalSinceNow:-1]
                                    priority:0
                                       error:&error]);
        XCTAssertNil(error);

        SKDurableJob *firstClaim = [store claimNextJobWithWorkerID:@"worker-a" error:&error];
        XCTAssertNil(error);
        XCTAssertNotNil(firstClaim);

        XCTAssertTrue([store retryJobWithID:firstClaim.jobID
                                 claimToken:firstClaim.claimToken
                                      runAt:[NSDate dateWithTimeIntervalSinceNow:-1]
                               errorMessage:@"try again"
                                      error:&error]);
        XCTAssertNil(error);

        SKDurableJob *secondClaim = [store claimNextJobWithWorkerID:@"worker-b" error:&error];
        XCTAssertNil(error);
        XCTAssertNotNil(secondClaim);
        XCTAssertEqualObjects(secondClaim.jobID, firstClaim.jobID);
        XCTAssertEqual(secondClaim.attempts, (NSUInteger)2);
        XCTAssertNotEqualObjects(secondClaim.claimToken, firstClaim.claimToken);

        NSError *staleError = nil;
        XCTAssertFalse([store markJobFailedWithID:firstClaim.jobID
                                       claimToken:firstClaim.claimToken
                                     errorMessage:@"stale failure"
                                            error:&staleError]);
        XCTAssertNotNil(staleError);

        XCTAssertTrue([store markJobFailedWithID:secondClaim.jobID
                                      claimToken:secondClaim.claimToken
                                    errorMessage:@"final failure"
                                           error:&error]);
        XCTAssertNil(error);

        DBKResult *result = [database execute:@"SELECT status, last_error FROM serverkit.serverkit_jobs WHERE id = $1::bigint"
                                   parameters:@[ secondClaim.jobID ]
                                        error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"status"], @"failed");
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"last_error"], @"final failure");

        result = [database execute:@"SELECT COUNT(*) AS count FROM serverkit.serverkit_failed_runs WHERE job_id = $1::bigint"
                        parameters:@[ secondClaim.jobID ]
                             error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"count"], @"1");
    } @finally {
        [self cleanupQueue:queueName database:database];
        [database disconnectAll];
    }
}

- (void)testRecurringJobDefinitionSchedulingAndCompletionAgainstPostgres {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *queueName = [self uniqueNameWithPrefix:@"recurring"];
    NSString *definitionKey = [self uniqueNameWithPrefix:@"definition"];
    SKPostgresJobStore *store = [[SKPostgresJobStore alloc] initWithConnectionString:databaseURL
                                                                           queueName:queueName];
    PGKConnectionPool *database = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                   maximumConnections:2];
    NSError *error = nil;

    @try {
        XCTAssertTrue([store ensureRecurringSchemaWithError:&error]);
        XCTAssertNil(error);

        SKRecurringJobDefinition *definition =
            [[SKRecurringJobDefinition alloc] initWithKey:definitionKey
                                                  jobName:@"integration.recurring"
                                                 schedule:@"1 * * * * *"
                                                arguments:@{ @"kind": @"heartbeat" }
                                                queueName:queueName
                                                 priority:7
                                              maxAttempts:4
                                                   active:YES];
        NSDate *runAt = [NSDate dateWithTimeIntervalSinceNow:-1];

        XCTAssertTrue([store upsertRecurringJobDefinition:definition error:&error]);
        XCTAssertNil(error);
        XCTAssertTrue([store scheduleRecurringJobExecutionForDefinition:definition runAt:runAt error:&error]);
        XCTAssertNil(error);
        XCTAssertTrue([store scheduleRecurringJobExecutionForDefinition:definition runAt:runAt error:&error]);
        XCTAssertNil(error);

        DBKResult *result = [database execute:@"SELECT COUNT(*) AS count FROM serverkit.serverkit_scheduled_executions WHERE definition_key = $1"
                                   parameters:@[ definitionKey ]
                                        error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"count"], @"1");

        result = [database execute:@"SELECT COUNT(*) AS count FROM serverkit.serverkit_jobs WHERE queue_name = $1 AND job_name = $2"
                        parameters:@[ queueName, @"integration.recurring" ]
                             error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"count"], @"1");

        SKDurableJob *job = [store claimNextJobWithWorkerID:@"worker-a" error:&error];
        XCTAssertNil(error);
        XCTAssertNotNil(job);
        XCTAssertEqualObjects(job.name, @"integration.recurring");
        XCTAssertEqualObjects(job.arguments[@"kind"], @"heartbeat");
        XCTAssertEqual(job.maxAttempts, (NSUInteger)4);

        XCTAssertTrue([store markJobCompletedWithID:job.jobID
                                         claimToken:job.claimToken
                                              error:&error]);
        XCTAssertNil(error);

        result = [database execute:@"SELECT status FROM serverkit.serverkit_scheduled_executions WHERE definition_key = $1"
                        parameters:@[ definitionKey ]
                             error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"status"], @"completed");
    } @finally {
        [self cleanupQueue:queueName database:database];
        [database execute:@"DELETE FROM serverkit.serverkit_job_definitions WHERE definition_key = $1"
               parameters:@[ definitionKey ]
                    error:NULL];
        [database disconnectAll];
    }
}

- (NSString *)postgresIntegrationDatabaseURL {
    NSString *databaseURL = [[[NSProcessInfo processInfo] environment]
                             objectForKey:@"SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL"];
    if (databaseURL.length == 0) {
        XCTSkip(@"Set SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL to run Postgres job store integration tests.");
    }
    return databaseURL;
}

- (NSString *)uniqueNameWithPrefix:(NSString *)prefix {
    NSString *suffix = [[[NSUUID UUID] UUIDString] lowercaseString];
    suffix = [suffix stringByReplacingOccurrencesOfString:@"-" withString:@""];
    suffix = [suffix substringToIndex:MIN(suffix.length, (NSUInteger)24)];
    return [NSString stringWithFormat:@"sk_%@_%@", prefix, suffix];
}

- (void)cleanupQueue:(NSString *)queueName database:(PGKConnectionPool *)database {
    [database execute:@"DELETE FROM serverkit.serverkit_successful_runs WHERE queue_name = $1"
           parameters:@[ queueName ]
                error:NULL];
    [database execute:@"DELETE FROM serverkit.serverkit_failed_runs WHERE queue_name = $1"
           parameters:@[ queueName ]
                error:NULL];
    [database execute:@"DELETE FROM serverkit.serverkit_jobs WHERE queue_name = $1"
           parameters:@[ queueName ]
                error:NULL];
    [database execute:@"DELETE FROM serverkit.serverkit_scheduled_executions WHERE queue_name = $1"
           parameters:@[ queueName ]
                error:NULL];
    [database execute:@"DELETE FROM serverkit.serverkit_job_definitions WHERE queue_name = $1"
           parameters:@[ queueName ]
                error:NULL];
}

@end
