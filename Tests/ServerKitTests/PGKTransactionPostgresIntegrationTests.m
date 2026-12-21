#import <XCTest/XCTest.h>

#import <DatabaseKit/DatabaseKit.h>
#import <PostgresKit/PostgresKit.h>

@interface PGKTransactionPostgresIntegrationTests : XCTestCase
@property (nonatomic, copy) NSString *tableName;
@property (nonatomic, strong) PGKConnection *admin;
@end

@implementation PGKTransactionPostgresIntegrationTests

- (void)setUp {
    [super setUp];
    NSString *databaseURL = [[[NSProcessInfo processInfo] environment]
                             objectForKey:@"SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL"];
    if (databaseURL.length == 0) {
        return;
    }
    NSString *suffix = [[[[NSUUID UUID] UUIDString] lowercaseString]
                        stringByReplacingOccurrencesOfString:@"-" withString:@""];
    self.tableName = [NSString stringWithFormat:@"public.sk_transaction_%@",
                      [suffix substringToIndex:24]];
    self.admin = [[PGKConnection alloc] initWithConnectionString:databaseURL];
    NSError *error = nil;
    NSString *createSQL =
        [NSString stringWithFormat:@"CREATE TABLE %@ (id INTEGER PRIMARY KEY, note TEXT, claimed_by TEXT)",
                                   self.tableName];
    XCTAssertNotNil([self.admin executeScript:createSQL error:&error], @"%@", error);
}

- (void)tearDown {
    if (self.tableName != nil) {
        [self.admin executeScript:[NSString stringWithFormat:@"DROP TABLE IF EXISTS %@", self.tableName]
                            error:NULL];
        [self.admin disconnect];
    }
    [super tearDown];
}

#pragma mark - Commit and rollback

- (void)testPoolTransactionCommitsAllStatementsTogether {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:2];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        return [self insertID:1 using:transaction error:blockError] &&
               [self insertID:2 using:transaction error:blockError];
    } error:&error];

    XCTAssertTrue(committed, @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[ @"1", @"2" ]));
    [pool disconnectAll];
}

- (void)testFailingStatementRollsBackEarlierWorkAndKeepsSQLState {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    [self insertDirectlyID:5];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        return [self insertID:1 using:transaction error:blockError] &&
               [self insertID:5 using:transaction error:blockError];
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqualObjects(PGKErrorSQLState(error), @"23505");
    XCTAssertTrue(PGKErrorIsUniqueViolation(error, nil));
    XCTAssertEqualObjects([self rowIDs], (@[ @"5" ]));
    [pool disconnectAll];
}

- (void)testBlockReturningYesAfterFailedStatementStillRollsBack {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    [self insertDirectlyID:5];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        [self insertID:1 using:transaction error:NULL];
        [self insertID:5 using:transaction error:NULL];
        return YES;
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqual(error.code, PGKConnectionErrorTransactionAborted);
    XCTAssertTrue(PGKErrorIsUniqueViolation(error, nil));
    XCTAssertEqualObjects([self rowIDs], (@[ @"5" ]));
    [pool disconnectAll];
}

- (void)testBlockReturningNoWithoutErrorRollsBack {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        [self insertID:1 using:transaction error:NULL];
        return NO;
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorTransactionAborted);
    XCTAssertEqualObjects([self rowIDs], (@[]));
    [pool disconnectAll];
}

- (void)testBlockErrorIsReturnedUnchanged {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSError *applicationError = [NSError errorWithDomain:@"App" code:42 userInfo:nil];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        [self insertID:1 using:transaction error:NULL];
        *blockError = applicationError;
        return NO;
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqualObjects(error, applicationError);
    XCTAssertEqualObjects([self rowIDs], (@[]));
    [pool disconnectAll];
}

- (void)testExceptionRollsBackReturnsConnectionAndPropagates {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    pool.checkoutTimeout = 0.5;

    XCTAssertThrowsSpecificNamed(
        [pool performTransactionWithOptions:nil
                                   deadline:[self deadline]
                                      block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
            [self insertID:1 using:transaction error:NULL];
            [NSException raise:@"PGKTestException" format:@"boom"];
            return YES;
        } error:NULL],
        NSException, @"PGKTestException");

    XCTAssertEqualObjects([self rowIDs], (@[]));
    NSError *error = nil;
    XCTAssertNotNil([pool execute:@"SELECT 1" parameters:@[] error:&error], @"%@", error);
    [pool disconnectAll];
}

- (void)testDirectConnectionTransactionCommitsAndConnectionStaysUsable {
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:[self databaseURL]];
    NSError *error = nil;

    BOOL committed = [connection performTransactionWithOptions:nil
                                                      deadline:[self deadline]
                                                         block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        return [self insertID:7 using:transaction error:blockError];
    } error:&error];

    XCTAssertTrue(committed, @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[ @"7" ]));
    XCTAssertTrue(connection.isHealthy);
    XCTAssertNotNil([connection execute:@"SELECT 1" parameters:@[] error:&error], @"%@", error);
    [connection disconnect];
}

- (void)testReadOnlyTransactionRejectsWrites {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
    options.readOnly = YES;
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:options
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        return [self insertID:1 using:transaction error:blockError];
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqualObjects(PGKErrorSQLState(error), @"25006");
    [pool disconnectAll];
}

#pragma mark - Settings

- (void)testLocalSettingsAreVisibleOnlyInsideTheTransaction {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
    options.localSettings = @{ @"app.organization_id": @"org-123" };
    __block NSString *inside = nil;
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:options
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        DBKResult *result = [transaction execute:@"SELECT current_setting('app.organization_id', true) AS value"
                                      parameters:@[]
                                           error:blockError];
        inside = [result.rows.firstObject stringForColumn:@"value"];
        return result != nil;
    } error:&error];

    XCTAssertTrue(committed, @"%@", error);
    XCTAssertEqualObjects(inside, @"org-123");
    DBKResult *after = [pool execute:@"SELECT current_setting('app.organization_id', true) AS value"
                          parameters:@[]
                               error:&error];
    NSString *afterValue = [after.rows.firstObject stringForColumn:@"value"];
    XCTAssertTrue(afterValue.length == 0, @"setting leaked: %@", afterValue);
    [pool disconnectAll];
}

- (void)testFailedTenantTransactionReturnsCleanConnectionToNextBorrower {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    @try {
        for (NSString *tenant in @[@"alpha", @"beta", @"gamma"]) {
            DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
            options.localSettings = @{@"app.tenant": tenant};
            NSError *error = nil;
            __block NSString *inside = nil;
            BOOL committed = [pool performTransactionWithOptions:options deadline:self.deadline
                block:^BOOL(id<DBKTransaction> tx, NSError **blockError) {
                    DBKResult *row = [tx execute:@"SELECT current_setting('app.tenant') AS owner"
                                        parameters:@[] error:blockError];
                    inside = [row.rows.firstObject stringForColumn:@"owner"];
                    if (![self insertID:1 using:tx error:blockError]) return NO;
                    return [self insertID:1 using:tx error:blockError];
                } error:&error];
            XCTAssertFalse(committed);
            XCTAssertEqualObjects(PGKErrorSQLState(error), @"23505");
            XCTAssertEqualObjects(inside, tenant);
            DBKResult *next = [pool execute:@"SELECT current_setting('app.tenant', true) AS owner"
                                parameters:@[] error:NULL];
            XCTAssertEqual(next.rows.count, 1u);
            XCTAssertEqual([next.rows.firstObject stringForColumn:@"owner"].length, 0u);
            XCTAssertEqual(self.rowIDs.count, 0u);
        }
    } @finally {
        [pool disconnectAll];
    }
}

- (void)testInvalidSettingNamesAreRejectedBeforeAnySQL {
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///pgk_never_connected"
                                         maximumConnections:1];
    for (NSString *name in @[ @"role", @"search_path", @"app.x'y", @"app.a.b", @"1app.x", @"app.x; DROP" ]) {
        DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
        options.localSettings = @{ name: @"value" };
        __block BOOL blockRan = NO;
        NSError *error = nil;

        BOOL committed = [pool performTransactionWithOptions:options
                                                    deadline:[NSDate dateWithTimeIntervalSinceNow:5]
                                                       block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
            blockRan = YES;
            return YES;
        } error:&error];

        XCTAssertFalse(committed, @"%@", name);
        XCTAssertFalse(blockRan, @"%@", name);
        XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput, @"%@", name);
    }
}

- (void)testTransactionOptionsClampAttemptsAndCopy {
    DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
    XCTAssertEqual(options.maximumAttempts, (NSUInteger)1);
    options.maximumAttempts = 0;
    XCTAssertEqual(options.maximumAttempts, (NSUInteger)1);
    options.maximumAttempts = 50;
    XCTAssertEqual(options.maximumAttempts, (NSUInteger)10);
    options.isolationLevel = DBKIsolationLevelSerializable;
    options.localSettings = @{ @"app.a": @"b" };

    DBKTransactionOptions *copy = [options copy];
    XCTAssertEqual(copy.maximumAttempts, (NSUInteger)10);
    XCTAssertEqual(copy.isolationLevel, DBKIsolationLevelSerializable);
    XCTAssertEqualObjects(copy.localSettings, (@{ @"app.a": @"b" }));
}

#pragma mark - Savepoints

- (void)testSavepointRecoversFromUniqueViolation {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSString *constraint = [[self.tableName componentsSeparatedByString:@"."].lastObject
                            stringByAppendingString:@"_pkey"];
    __block NSError *savepointError = nil;
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        if (![self insertID:1 using:transaction error:blockError]) {
            return NO;
        }
        NSError *innerError = nil;
        BOOL inserted = [transaction performSavepoint:^BOOL(id<DBKTransaction> nested, NSError **nestedError) {
            return [self insertID:1 using:nested error:nestedError];
        } error:&innerError];
        savepointError = innerError;
        if (inserted) {
            return NO;
        }
        return [self insertID:2 using:transaction error:blockError];
    } error:&error];

    XCTAssertTrue(committed, @"%@", error);
    XCTAssertTrue(PGKErrorIsUniqueViolation(savepointError, constraint), @"%@", savepointError);
    XCTAssertEqualObjects([self rowIDs], (@[ @"1", @"2" ]));
    [pool disconnectAll];
}

- (void)testSavepointBlockReturningNoUndoesOnlyItsWork {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        [self insertID:1 using:transaction error:NULL];
        [transaction performSavepoint:^BOOL(id<DBKTransaction> nested, NSError **nestedError) {
            [self insertID:2 using:nested error:NULL];
            return NO;
        } error:NULL];
        return [self insertID:3 using:transaction error:blockError];
    } error:&error];

    XCTAssertTrue(committed, @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[ @"1", @"3" ]));
    [pool disconnectAll];
}

#pragma mark - Concurrency and retry

- (void)testSkipLockedClaimsDistinctRowsConcurrently {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:2];
    for (NSInteger rowID = 1; rowID <= 3; rowID += 1) {
        [self insertDirectlyID:rowID];
    }
    dispatch_group_t group = dispatch_group_create();
    dispatch_semaphore_t claimed = dispatch_semaphore_create(0);
    dispatch_semaphore_t proceed = dispatch_semaphore_create(0);
    NSMutableArray<NSString *> *claims = [NSMutableArray array];
    NSLock *claimsLock = [[NSLock alloc] init];
    NSString *claimSQL = [NSString stringWithFormat:
        @"SELECT id FROM %@ WHERE claimed_by IS NULL ORDER BY id FOR UPDATE SKIP LOCKED LIMIT 1",
        self.tableName];
    NSString *markSQL = [NSString stringWithFormat:@"UPDATE %@ SET claimed_by = $1 WHERE id = $2::integer",
                         self.tableName];

    for (NSString *worker in @[ @"a", @"b" ]) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *workerError = nil;
            BOOL committed = [pool performTransactionWithOptions:nil
                                                        deadline:[self deadline]
                                                           block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
                DBKResult *row = [transaction execute:claimSQL parameters:@[] error:blockError];
                NSString *rowID = [row.rows.firstObject stringForColumn:@"id"];
                if (rowID == nil) {
                    return NO;
                }
                dispatch_semaphore_signal(claimed);
                dispatch_semaphore_wait(proceed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
                [claimsLock lock];
                [claims addObject:rowID];
                [claimsLock unlock];
                return [transaction execute:markSQL parameters:@[ worker, rowID ] error:blockError] != nil;
            } error:&workerError];
            XCTAssertTrue(committed, @"%@", workerError);
        });
    }

    // Both transactions hold a row lock at the same time before either commits.
    XCTAssertEqual(dispatch_semaphore_wait(claimed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTAssertEqual(dispatch_semaphore_wait(claimed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    dispatch_semaphore_signal(proceed);
    dispatch_semaphore_signal(proceed);
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);

    XCTAssertEqual(claims.count, (NSUInteger)2);
    XCTAssertEqual([NSSet setWithArray:claims].count, (NSUInteger)2);
    [pool disconnectAll];
}

- (void)testSerializationFailureIsRetriedWhenAllowed {
    __block NSUInteger attempts = 0;
    NSError *error = nil;
    BOOL committed = [self runWriteSkewWithMaximumAttempts:3 attempts:&attempts error:&error];

    XCTAssertTrue(committed, @"%@", error);
    XCTAssertEqual(attempts, (NSUInteger)2);
    XCTAssertEqual([self rowIDs].count, (NSUInteger)2);
}

- (void)testSerializationFailureIsReturnedWithoutRetry {
    __block NSUInteger attempts = 0;
    NSError *error = nil;
    BOOL committed = [self runWriteSkewWithMaximumAttempts:1 attempts:&attempts error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqual(attempts, (NSUInteger)1);
    XCTAssertTrue(PGKErrorIsSerializationFailure(error), @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[ @"200" ]));
}

- (void)testNonSerializationErrorsAreNotRetried {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    [self insertDirectlyID:1];
    DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
    options.maximumAttempts = 5;
    __block NSUInteger attempts = 0;
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:options
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        attempts = transaction.attempt;
        return [self insertID:1 using:transaction error:blockError];
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqual(attempts, (NSUInteger)1);
    XCTAssertTrue(PGKErrorIsUniqueViolation(error, nil));
    [pool disconnectAll];
}

#pragma mark - Commit outcome, deadlines, health

- (void)testTerminatedBackendBeforeCommitReportsUnknownOutcome {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        DBKResult *pid = [transaction execute:@"SELECT pg_backend_pid() AS pid" parameters:@[] error:blockError];
        if (pid == nil || ![self insertID:9 using:transaction error:blockError]) {
            return NO;
        }
        NSString *backend = [pid.rows.firstObject stringForColumn:@"pid"];
        [self.admin execute:@"SELECT pg_terminate_backend($1::integer)" parameters:@[ backend ] error:NULL];
        [self waitForBackendToExit:backend];
        return YES;
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqual(error.code, PGKConnectionErrorCommitOutcomeUnknown, @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[]));
    XCTAssertNotNil([pool execute:@"SELECT 1" parameters:@[] error:&error], @"%@", error);
    [pool disconnectAll];
}

- (void)testDeadlineExpiringInsideBlockRollsBackWithoutUnknownOutcome {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSError *error = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[NSDate dateWithTimeIntervalSinceNow:0.5]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        if (![self insertID:1 using:transaction error:blockError]) {
            return NO;
        }
        [NSThread sleepForTimeInterval:0.7];
        return YES;
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqual(error.code, PGKConnectionErrorQueryCancelled, @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[]));
    XCTAssertNotNil([pool execute:@"SELECT 1" parameters:@[] error:&error], @"%@", error);
    [pool disconnectAll];
}

- (void)testServerErrorKeepsConnectionAndHidesDetail {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    [self insertDirectlyID:1];
    NSError *error = nil;
    NSString *before = [[pool execute:@"SELECT pg_backend_pid() AS pid" parameters:@[] error:&error].rows.firstObject
                        stringForColumn:@"pid"];

    NSString *insertSQL = [NSString stringWithFormat:@"INSERT INTO %@ (id) VALUES ($1::integer)", self.tableName];
    XCTAssertNil([pool execute:insertSQL parameters:@[ @1 ] error:&error]);
    XCTAssertEqualObjects(PGKErrorSQLState(error), @"23505");
    XCTAssertNotNil(error.userInfo[PGKConstraintNameErrorKey]);
    XCTAssertTrue([PGKErrorDiagnosticDetail(error) containsString:@"already exists"]);
    XCTAssertFalse([error.description containsString:@"Key (id)"], @"%@", error.description);
    XCTAssertFalse([error.localizedDescription containsString:@"Key (id)"]);

    NSError *afterError = nil;
    NSString *after = [[pool execute:@"SELECT pg_backend_pid() AS pid" parameters:@[] error:&afterError].rows.firstObject
                       stringForColumn:@"pid"];
    XCTAssertNotNil(before);
    XCTAssertEqualObjects(before, after);
    [pool disconnectAll];
}

#pragma mark - Misuse

- (void)testTransactionControlInsideBlockIsRejected {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    for (NSString *sql in @[ @"COMMIT", @"  -- comment\n rollback", @"/* x */ BEGIN", @"SAVEPOINT s1",
                             @"SET TRANSACTION ISOLATION LEVEL SERIALIZABLE", @"END" ]) {
        __block NSError *statementError = nil;
        NSError *error = nil;
        BOOL committed = [pool performTransactionWithOptions:nil
                                                    deadline:[self deadline]
                                                       block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
            [self insertID:1 using:transaction error:NULL];
            NSError *inner = nil;
            [transaction execute:sql parameters:@[] error:&inner];
            statementError = inner;
            return YES;
        } error:&error];

        XCTAssertFalse(committed, @"%@", sql);
        XCTAssertEqual(statementError.code, PGKConnectionErrorTransactionMisuse, @"%@", sql);
        XCTAssertEqualObjects([self rowIDs], (@[]), @"%@", sql);
    }
    [pool disconnectAll];
}

- (void)testTransactionControlLaterInScriptIsCaughtByStatusCheck {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    NSError *error = nil;
    NSString *script = [NSString stringWithFormat:@"INSERT INTO %@ (id) VALUES (1); COMMIT", self.tableName];

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        return [transaction executeScript:script error:blockError] != nil;
    } error:&error];

    XCTAssertFalse(committed);
    XCTAssertEqual(error.code, PGKConnectionErrorTransactionMisuse);
    [pool disconnectAll];
}

- (void)testHandleUsedAfterBlockIsRejected {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:1];
    __block id<DBKTransaction> escaped = nil;
    [pool performTransactionWithOptions:nil
                               deadline:[self deadline]
                                  block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        escaped = transaction;
        return YES;
    } error:NULL];

    NSError *error = nil;
    XCTAssertNil([escaped execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqual(error.code, PGKConnectionErrorTransactionMisuse);
    [pool disconnectAll];
}

- (void)testPoolCalledInsideItsOwnTransactionIsRejected {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:2];
    __block NSError *executeError = nil;
    __block NSError *nestedError = nil;

    BOOL committed = [pool performTransactionWithOptions:nil
                                                deadline:[self deadline]
                                                   block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        NSError *inner = nil;
        [pool execute:@"SELECT 1" parameters:@[] error:&inner];
        executeError = inner;
        inner = nil;
        [pool performTransactionWithOptions:nil deadline:[self deadline]
                                      block:^BOOL(id<DBKTransaction> nested, NSError **nestedBlockError) {
            return YES;
        } error:&inner];
        nestedError = inner;
        return YES;
    } error:NULL];

    XCTAssertTrue(committed);
    XCTAssertEqual(executeError.code, PGKConnectionErrorTransactionMisuse);
    XCTAssertEqual(nestedError.code, PGKConnectionErrorTransactionMisuse);
    NSError *error = nil;
    XCTAssertNotNil([pool execute:@"SELECT 1" parameters:@[] error:&error], @"%@", error);
    [pool disconnectAll];
}

- (void)testDirectConnectionCalledInsideItsOwnTransactionFailsInsteadOfDeadlocking {
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:[self databaseURL]];
    __block NSError *executeError = nil;

    [connection performTransactionWithOptions:nil
                                     deadline:[self deadline]
                                        block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        NSError *inner = nil;
        [connection execute:@"SELECT 1" parameters:@[] error:&inner];
        executeError = inner;
        return YES;
    } error:NULL];

    XCTAssertEqual(executeError.code, PGKConnectionErrorTransactionMisuse);
    [connection disconnect];
}

#pragma mark - Sessions

- (void)testSessionKeepsAdvisoryLockAcrossTransactionsAndReleasesIt {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:2];
    long long lockID = 7700000 + (long long)arc4random_uniform(100000);
    NSError *error = nil;

    BOOL ok = [pool performWithSessionDeadline:[self deadline]
                                         block:^BOOL(id<DBKSession> session, NSError **blockError) {
        if ([session execute:@"SELECT pg_advisory_lock($1::bigint)" parameters:@[ @(lockID) ] error:blockError] == nil) {
            return NO;
        }
        for (NSInteger rowID = 1; rowID <= 2; rowID += 1) {
            BOOL committed = [session performTransactionWithOptions:nil
                                                           deadline:[self deadline]
                                                              block:^BOOL(id<DBKTransaction> transaction, NSError **transactionError) {
                return [self insertID:rowID using:transaction error:transactionError];
            } error:blockError];
            if (!committed) {
                return NO;
            }
        }
        DBKResult *held = [self.admin execute:@"SELECT pg_try_advisory_lock($1::bigint) AS acquired"
                                   parameters:@[ @(lockID) ]
                                        error:blockError];
        XCTAssertEqualObjects([held.rows.firstObject stringForColumn:@"acquired"], @"f");
        return YES;
    } error:&error];

    XCTAssertTrue(ok, @"%@", error);
    XCTAssertEqualObjects([self rowIDs], (@[ @"1", @"2" ]));
    DBKResult *released = [self.admin execute:@"SELECT pg_try_advisory_lock($1::bigint) AS acquired"
                                   parameters:@[ @(lockID) ]
                                        error:&error];
    XCTAssertEqualObjects([released.rows.firstObject stringForColumn:@"acquired"], @"t");
    [self.admin execute:@"SELECT pg_advisory_unlock($1::bigint)" parameters:@[ @(lockID) ] error:NULL];
    [pool disconnectAll];
}

#pragma mark - Helpers

- (BOOL)runWriteSkewWithMaximumAttempts:(NSUInteger)maximumAttempts
                               attempts:(NSUInteger *)attemptsOut
                                  error:(NSError **)errorOut {
    PGKConnectionPool *pool = [self poolWithMaximumConnections:2];
    DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
    options.isolationLevel = DBKIsolationLevelSerializable;
    options.maximumAttempts = maximumAttempts;
    NSString *countSQL = [NSString stringWithFormat:@"SELECT COUNT(*) AS count FROM %@", self.tableName];
    dispatch_semaphore_t firstRead = dispatch_semaphore_create(0);
    dispatch_semaphore_t otherCommitted = dispatch_semaphore_create(0);
    __block NSUInteger attempts = 0;
    __block NSError *firstError = nil;
    __block BOOL firstCommitted = NO;

    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        firstCommitted = [pool performTransactionWithOptions:options
                                                    deadline:[self deadline]
                                                       block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
            attempts = transaction.attempt;
            if ([transaction execute:countSQL parameters:@[] error:blockError] == nil) {
                return NO;
            }
            if (transaction.attempt == 1) {
                dispatch_semaphore_signal(firstRead);
                dispatch_semaphore_wait(otherCommitted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
            }
            return [self insertID:100 using:transaction error:blockError];
        } error:&error];
        firstError = error;
    });

    XCTAssertEqual(dispatch_semaphore_wait(firstRead, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    DBKTransactionOptions *otherOptions = [DBKTransactionOptions defaultOptions];
    otherOptions.isolationLevel = DBKIsolationLevelSerializable;
    NSError *otherError = nil;
    BOOL otherCommittedOK = [pool performTransactionWithOptions:otherOptions
                                                       deadline:[self deadline]
                                                          block:^BOOL(id<DBKTransaction> transaction, NSError **blockError) {
        return [transaction execute:countSQL parameters:@[] error:blockError] != nil &&
               [self insertID:200 using:transaction error:blockError];
    } error:&otherError];
    XCTAssertTrue(otherCommittedOK, @"%@", otherError);
    dispatch_semaphore_signal(otherCommitted);
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);

    [pool disconnectAll];
    *attemptsOut = attempts;
    *errorOut = firstError;
    return firstCommitted;
}

- (BOOL)insertID:(NSInteger)rowID using:(id<DBKDeadlineDatabase>)database error:(NSError **)error {
    NSString *sql = [NSString stringWithFormat:@"INSERT INTO %@ (id) VALUES ($1::integer)", self.tableName];
    return [database execute:sql parameters:@[ @(rowID) ] error:error] != nil;
}

- (void)insertDirectlyID:(NSInteger)rowID {
    NSError *error = nil;
    XCTAssertTrue([self insertID:rowID using:self.admin error:&error], @"%@", error);
}

- (NSArray<NSString *> *)rowIDs {
    NSError *error = nil;
    DBKResult *result = [self.admin execute:[NSString stringWithFormat:@"SELECT id FROM %@ ORDER BY id", self.tableName]
                                 parameters:@[]
                                      error:&error];
    XCTAssertNotNil(result, @"%@", error);
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (DBKRow *row in result.rows) {
        [ids addObject:[row stringForColumn:@"id"]];
    }
    return ids;
}

- (void)waitForBackendToExit:(NSString *)backend {
    for (NSUInteger poll = 0; poll < 100; poll += 1) {
        DBKResult *result = [self.admin execute:@"SELECT COUNT(*) AS count FROM pg_stat_activity WHERE pid = $1::integer"
                                     parameters:@[ backend ]
                                          error:NULL];
        if ([[result.rows.firstObject stringForColumn:@"count"] isEqualToString:@"0"]) {
            return;
        }
        [NSThread sleepForTimeInterval:0.02];
    }
}

- (PGKConnectionPool *)poolWithMaximumConnections:(NSUInteger)maximumConnections {
    return [[PGKConnectionPool alloc] initWithConnectionString:[self databaseURL]
                                            maximumConnections:maximumConnections];
}

- (NSDate *)deadline {
    return [NSDate dateWithTimeIntervalSinceNow:10];
}

- (NSString *)databaseURL {
    NSString *databaseURL = [[[NSProcessInfo processInfo] environment]
                             objectForKey:@"SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL"];
    if (databaseURL.length == 0) {
        XCTSkip(@"Set SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL to run PostgresKit integration tests.");
    }
    return databaseURL;
}

@end
