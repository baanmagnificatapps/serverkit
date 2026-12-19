#import "../../Platform/SKPlatform.h"
#import <XCTest/XCTest.h>
#import <PostgresKit/PostgresKit.h>
#import <ServerKit/ServerKit.h>
#import <stdlib.h>

@interface PGKConnectionPool (Testing)
- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                       connectionFactory:(PGKConnection *(^)(void))connectionFactory;
@end

@interface PGKFakeConnection : PGKConnection
@property (nonatomic, strong) NSMutableArray<NSString *> *executedSQL;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_semaphore_t didStartExecution;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_semaphore_t mayFinishExecution;
@property (nonatomic, assign) BOOL shouldBlockExecution;
@property (nonatomic, assign) BOOL migrationLockAcquired;
@property (nonatomic, assign) NSUInteger migrationLockAcquireCount;
@property (nonatomic, assign) NSUInteger migrationLockReleaseCount;
@property (nonatomic, assign) NSUInteger disconnectCount;
@property (nonatomic, assign) NSUInteger resetCount;
@property (nonatomic, assign) BOOL resetShouldFail;
@end

@implementation PGKFakeConnection

- (instancetype)init {
    self = [super initWithConnectionString:@"postgres:///fake"];
    if (self) {
        _executedSQL = [NSMutableArray array];
    }
    return self;
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:[NSDate distantFuture] error:error];
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline
                 error:(NSError **)error {
    [self.executedSQL addObject:sql];
    if (self.didStartExecution != nil) {
        dispatch_semaphore_signal(self.didStartExecution);
    }
    if (self.shouldBlockExecution && self.mayFinishExecution != nil) {
        dispatch_semaphore_wait(self.mayFinishExecution, DISPATCH_TIME_FOREVER);
    }
    return [[DBKResult alloc] initWithRows:@[] rowsAffected:-1];
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    [self.executedSQL addObject:sql];
    return [[DBKResult alloc] initWithRows:@[] rowsAffected:-1];
}

- (BOOL)tryAcquireMigrationLockWithIdentifier:(long long)identifier
                                        error:(NSError **)error {
    self.migrationLockAcquireCount += 1;
    self.migrationLockAcquired = YES;
    return YES;
}

- (BOOL)releaseMigrationLockWithIdentifier:(long long)identifier
                                     error:(NSError **)error {
    self.migrationLockReleaseCount += 1;
    self.migrationLockAcquired = NO;
    return YES;
}

- (void)disconnect {
    self.disconnectCount += 1;
}

- (BOOL)resetSessionWithError:(NSError **)error {
    self.resetCount += 1;
    if (!self.resetShouldFail) {
        return YES;
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                     code:PGKConnectionErrorQueryFailed
                                 userInfo:@{ NSLocalizedDescriptionKey: @"reset failed" }];
    }
    return NO;
}

@end

@interface PGKConnectionTests : XCTestCase
@end

@implementation PGKConnectionTests

- (void)testConnectionStoresConnectionStringAndConformsToDatabaseProtocol {
    PGKConnection *connection =
        [[PGKConnection alloc] initWithConnectionString:@"postgres:///serverkit_test"];

    XCTAssertEqualObjects(connection.connectionString, @"postgres:///serverkit_test");
    XCTAssertEqualObjects(connection.applicationSchema, @"public");
    XCTAssertTrue([connection conformsToProtocol:@protocol(DBKDatabase)]);
}

- (void)testConnectionPoolStoresConnectionStringAndConformsToDatabaseProtocols {
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit_test"
                                        maximumConnections:3];

    XCTAssertEqualObjects(pool.connectionString, @"postgres:///serverkit_test");
    XCTAssertEqualObjects(pool.applicationSchema, @"public");
    XCTAssertEqual(pool.maximumConnections, (NSUInteger)3);
    XCTAssertEqualWithAccuracy(pool.checkoutTimeout, 5.0, 0.001);
    XCTAssertTrue([pool conformsToProtocol:@protocol(DBKDatabase)]);
    XCTAssertTrue([pool conformsToProtocol:@protocol(DBKScriptExecuting)]);
    XCTAssertTrue([pool conformsToProtocol:@protocol(DBKMigrationLocking)]);
}

- (void)testSupportsValidatedCustomApplicationSchemas {
    PGKConnection *connection =
        [[PGKConnection alloc] initWithConnectionString:@"postgres:///serverkit_test"
                                      applicationSchema:@"tenant_42"];
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit_test"
                                         maximumConnections:2
                                           applicationSchema:@"tenant_42"];

    XCTAssertEqualObjects(connection.applicationSchema, @"tenant_42");
    XCTAssertEqualObjects(pool.applicationSchema, @"tenant_42");
    XCTAssertThrowsSpecificNamed(
        [[PGKConnection alloc] initWithConnectionString:@"postgres:///serverkit_test"
                                      applicationSchema:@"public, pg_catalog"],
        NSException,
        NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed(
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit_test"
                                         maximumConnections:2
                                           applicationSchema:@"pg_catalog"],
        NSException,
        NSInvalidArgumentException);
}

- (void)testRejectsEmptyConnectionString {
    XCTAssertThrowsSpecificNamed([[PGKConnection alloc] initWithConnectionString:@""],
                                 NSException,
                                 NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[PGKConnectionPool alloc] initWithConnectionString:@""],
                                 NSException,
                                 NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                                                  maximumConnections:0],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testRejectsRemoteConnectionsWithoutVerifiedTLSByDefault {
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:@"postgres://db.example.com/serverkit"];
    NSError *error = nil;

    XCTAssertFalse([connection connectWithError:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);

    error = nil;
    PGKConnection *missingTrustRoot =
        [[PGKConnection alloc] initWithConnectionString:@"postgres://db.example.com/serverkit?sslmode=verify-full"];
    XCTAssertFalse([missingTrustRoot connectWithError:&error]);
    XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);

    XCTAssertNoThrow([[PGKConnection alloc] initWithConnectionString:@"postgres://db.example.com/serverkit?sslmode=verify-full&sslrootcert=/etc/postgresql/root.crt"]);
    XCTAssertNoThrow([[PGKConnection alloc] initWithConnectionString:@"postgres:///serverkit_test"]);
    XCTAssertNoThrow([[PGKConnection alloc] initWithConnectionString:@"postgres://127.0.0.1/serverkit"]);
}

- (void)testRejectsEmbeddedNULAtPostgresBoundariesBeforeConnecting {
    unichar nulCharacters[] = { 'a', 0, 'b' };
    NSString *value = [NSString stringWithCharacters:nulCharacters length:3];
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:@"postgres:///serverkit_test"];
    NSError *error = nil;

    XCTAssertNil([connection execute:@"SELECT $1" parameters:@[ value ] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput);

    error = nil;
    XCTAssertNil([connection execute:value parameters:@[] error:&error]);
    XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput);

    XCTAssertThrowsSpecificNamed([[PGKConnection alloc] initWithConnectionString:value],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testRejectsDuplicateSecuritySensitiveConnectionOptionsBeforeConnecting {
    PGKConnection *uriConnection =
        [[PGKConnection alloc] initWithConnectionString:@"postgres://localhost/serverkit?host=db.example.com&sslmode=verify-full&sslrootcert=/etc/postgresql/root.crt"];
    NSError *error = nil;

    XCTAssertNil([uriConnection execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput);

    PGKConnection *keywordConnection =
        [[PGKConnection alloc] initWithConnectionString:@"host=localhost host=db.example.com dbname=serverkit sslmode=verify-full sslrootcert=/etc/postgresql/root.crt"];
    error = nil;

    XCTAssertNil([keywordConnection execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput);

    PGKConnection *spacedKeywordConnection =
        [[PGKConnection alloc] initWithConnectionString:@"host = localhost host = db.example.com dbname=serverkit sslmode=verify-full sslrootcert=/etc/postgresql/root.crt"];
    error = nil;

    XCTAssertNil([spacedKeywordConnection execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput);
}

- (void)testRejectsInvalidConnectTimeoutBeforeConnecting {
    PGKConnection *connection =
        [[PGKConnection alloc] initWithConnectionString:@"postgres:///serverkit_test?connect_timeout=0"];
    NSError *error = nil;

    XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInvalidInput);
}

- (void)testRejectsRemoteHostWithSpacedKeywordSyntaxBeforeConnecting {
    PGKConnection *connection =
        [[PGKConnection alloc] initWithConnectionString:@"host = db.example.com dbname=serverkit"];
    NSError *error = nil;

    XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);
}

- (void)testRejectsMultiHostConnectionStringsBeforeConnecting {
    NSArray<NSString *> *connectionStrings = @[
        @"host='/missing/socket,203.0.113.1' port='5432,5432' dbname=serverkit sslmode=disable",
        @"postgres://localhost,203.0.113.1/serverkit?sslmode=disable",
        @"host=localhost hostaddr='127.0.0.1,203.0.113.1' dbname=serverkit"
    ];
    for (NSString *connectionString in connectionStrings) {
        PGKConnection *connection =
            [[PGKConnection alloc] initWithConnectionString:connectionString];
        NSError *error = nil;
        XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
        XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);
        XCTAssertTrue([error.localizedDescription containsString:@"multi-host"]);

        XCTAssertThrowsSpecificNamed(
            [[SKPostgresJobStore alloc] initWithConnectionString:connectionString],
            NSException,
            NSInvalidArgumentException);
    }
}

- (void)testRejectsImplicitLibPQEndpointEnvironmentBeforeConnecting {
    [self withTemporaryEnvironment:@{ @"PGHOST": @"db.example.com", @"PGSSLMODE": @"disable" }
                             block:^{
        PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:@"dbname=serverkit"];
        NSError *error = nil;

        XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
        XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
        XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);
        XCTAssertTrue([error.localizedDescription containsString:@"PGHOST"]);
    }];
}

- (void)testRejectsImplicitLibPQServiceEnvironmentBeforeConnecting {
    [self withTemporaryEnvironment:@{ @"PGSERVICE": @"production" }
                             block:^{
        PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:@"dbname=serverkit"];
        NSError *error = nil;

        XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
        XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
        XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);
        XCTAssertTrue([error.localizedDescription containsString:@"PGSERVICE"]);
    }];
}

- (void)testRejectsImplicitLibPQServiceFileEnvironmentBeforeConnecting {
    [self withTemporaryEnvironment:@{ @"PGSERVICEFILE": @"/tmp/postgres-service.conf" }
                             block:^{
        PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:@"dbname=serverkit"];
        NSError *error = nil;

        XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
        XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
        XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);
        XCTAssertTrue([error.localizedDescription containsString:@"PGSERVICEFILE"]);
    }];
}

- (void)testRejectsLibPQServiceConnectionStringBeforeConnecting {
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:@"service=production"];
    NSError *error = nil;

    XCTAssertNil([connection execute:@"SELECT 1" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorInsecureConfiguration);
    XCTAssertTrue([error.localizedDescription containsString:@"service="]);
}

- (void)testPostgresJobStoreRejectsImplicitLibPQEnvironmentAndServiceConfiguration {
    [self withTemporaryEnvironment:@{ @"PGHOST": @"db.example.com", @"PGSSLMODE": @"disable" }
                             block:^{
        XCTAssertThrowsSpecificNamed([[SKPostgresJobStore alloc] initWithConnectionString:@"dbname=serverkit"],
                                     NSException,
                                     NSInvalidArgumentException);
    }];

    XCTAssertThrowsSpecificNamed([[SKPostgresJobStore alloc] initWithConnectionString:@"service=production"],
                                 NSException,
                                 NSInvalidArgumentException);
}

- (void)testConnectionPoolFailsCleanlyWhenMaximumConnectionsAreBusy {
    PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
    connection.shouldBlockExecution = YES;
    connection.didStartExecution = dispatch_semaphore_create(0);
    connection.mayFinishExecution = dispatch_semaphore_create(0);
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:1
                                         connectionFactory:^PGKConnection *{
        return connection;
    }];
    pool.checkoutTimeout = 0.05;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [pool execute:@"SELECT first" parameters:@[] error:NULL];
    });
    XCTAssertEqual(dispatch_semaphore_wait(connection.didStartExecution,
                                          dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0);

    NSError *error = nil;
    XCTAssertNil([pool execute:@"SELECT second" parameters:@[] error:&error]);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorPoolExhausted);
    XCTAssertEqualObjects(error.localizedDescription, @"Postgres connection pool is exhausted.");

    dispatch_semaphore_signal(connection.mayFinishExecution);
}

- (void)testConnectionPoolCheckoutHonorsEarlierRequestDeadline {
    PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
    connection.shouldBlockExecution = YES;
    connection.didStartExecution = dispatch_semaphore_create(0);
    connection.mayFinishExecution = dispatch_semaphore_create(0);
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:1
                                         connectionFactory:^PGKConnection *{
        return connection;
    }];
    pool.checkoutTimeout = 2.0;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [pool execute:@"SELECT first" parameters:@[] error:NULL];
    });
    XCTAssertEqual(dispatch_semaphore_wait(connection.didStartExecution,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0);

    NSDate *startedAt = [NSDate date];
    NSError *error = nil;
    XCTAssertNil([pool execute:@"SELECT second"
                    parameters:@[]
                      deadline:[NSDate dateWithTimeIntervalSinceNow:0.05]
                         error:&error]);
    XCTAssertEqual(error.code, PGKConnectionErrorQueryCancelled);
    XCTAssertLessThan(-[startedAt timeIntervalSinceNow], 0.5);

    dispatch_semaphore_signal(connection.mayFinishExecution);
}

- (void)testConnectionPoolPinsMigrationLockConnectionToCurrentThread {
    NSMutableArray<PGKFakeConnection *> *createdConnections = [NSMutableArray array];
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:2
                                         connectionFactory:^PGKConnection *{
        PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
        [createdConnections addObject:connection];
        return connection;
    }];

    NSError *error = nil;
    XCTAssertTrue([pool tryAcquireMigrationLockWithIdentifier:123 error:&error]);
    XCTAssertNil(error);
    XCTAssertEqual(createdConnections.count, (NSUInteger)1);

    XCTAssertNotNil([pool execute:@"SELECT during_migration" parameters:@[] error:&error]);
    XCTAssertNotNil([pool executeScript:@"CREATE TABLE example (id INTEGER)" error:&error]);
    XCTAssertEqual(createdConnections.count, (NSUInteger)1);
    XCTAssertEqualObjects(createdConnections.firstObject.executedSQL,
                          (@[ @"SELECT during_migration", @"CREATE TABLE example (id INTEGER)" ]));

    XCTAssertTrue([pool releaseMigrationLockWithIdentifier:123 error:&error]);
    XCTAssertEqual(createdConnections.firstObject.migrationLockAcquireCount, (NSUInteger)1);
    XCTAssertEqual(createdConnections.firstObject.migrationLockReleaseCount, (NSUInteger)1);
}

- (void)testConnectionPoolShutdownDisconnectsConnections {
    PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:1
                                         connectionFactory:^PGKConnection *{
        return connection;
    }];

    XCTAssertNotNil([pool execute:@"SELECT one" parameters:@[] error:NULL]);
    [pool shutdownWithTimeout:0.25];
    XCTAssertEqual(connection.disconnectCount, (NSUInteger)1);
}

- (void)testConnectionPoolShutdownTimeoutRejectsNewWorkWithoutWaitingForActiveQuery {
    PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
    connection.shouldBlockExecution = YES;
    connection.didStartExecution = dispatch_semaphore_create(0);
    connection.mayFinishExecution = dispatch_semaphore_create(0);
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:1
                                         connectionFactory:^PGKConnection *{
        return connection;
    }];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [pool execute:@"SELECT blocked" parameters:@[] error:NULL];
    });
    XCTAssertEqual(dispatch_semaphore_wait(connection.didStartExecution,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0);

    NSDate *startedAt = [NSDate date];
    [pool shutdownWithTimeout:0.05];
    XCTAssertLessThan(-[startedAt timeIntervalSinceNow], 0.5);

    NSError *error = nil;
    XCTAssertNil([pool execute:@"SELECT rejected" parameters:@[] error:&error]);
    XCTAssertEqual(error.code, PGKConnectionErrorPoolStateInvalid);
    XCTAssertEqualObjects(error.localizedDescription, @"Postgres connection pool is shut down.");

    dispatch_semaphore_signal(connection.mayFinishExecution);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (connection.disconnectCount == 0 && deadline.timeIntervalSinceNow > 0.0) {
        [NSThread sleepForTimeInterval:0.005];
    }
    XCTAssertEqual(connection.disconnectCount, (NSUInteger)1);
    XCTAssertEqual(connection.resetCount, (NSUInteger)0);
}

- (void)testConnectionPoolResetsSessionBeforeReusingConnection {
    PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:1
                                         connectionFactory:^PGKConnection *{
        return connection;
    }];

    XCTAssertNotNil([pool execute:@"SELECT one" parameters:@[] error:NULL]);
    XCTAssertNotNil([pool execute:@"SELECT two" parameters:@[] error:NULL]);

    XCTAssertEqual(connection.resetCount, (NSUInteger)2);
    XCTAssertEqual(connection.disconnectCount, (NSUInteger)0);
}

- (void)testConnectionPoolDiscardsConnectionWhenSessionResetFails {
    NSMutableArray<PGKFakeConnection *> *createdConnections = [NSMutableArray array];
    PGKConnectionPool *pool =
        [[PGKConnectionPool alloc] initWithConnectionString:@"postgres:///serverkit"
                                        maximumConnections:1
                                         connectionFactory:^PGKConnection *{
        PGKFakeConnection *connection = [[PGKFakeConnection alloc] init];
        [createdConnections addObject:connection];
        return connection;
    }];

    PGKFakeConnection *first = nil;
    XCTAssertNotNil([pool execute:@"SELECT one" parameters:@[] error:NULL]);
    first = createdConnections.firstObject;
    first.resetShouldFail = YES;

    XCTAssertNotNil([pool execute:@"SELECT two" parameters:@[] error:NULL]);
    XCTAssertEqual(first.disconnectCount, (NSUInteger)1);

    XCTAssertNotNil([pool execute:@"SELECT three" parameters:@[] error:NULL]);
    XCTAssertEqual(createdConnections.count, (NSUInteger)2);
}

- (void)testAsyncConnectionRejectsAmbiguousOrInsecureEndpointsBeforeLoadingLibPQ {
    XCTAssertThrowsSpecificNamed([[PGKAsyncConnection alloc] initWithConnectionString:@"postgres:///database"],
                                 NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[PGKAsyncConnection alloc] initWithConnectionString:@"postgres://db.example/database"],
                                 NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[PGKAsyncConnection alloc] initWithConnectionString:@"postgres://localhost/database?host=elsewhere"],
                                 NSException, NSInvalidArgumentException);
    XCTAssertNoThrow([[PGKAsyncConnection alloc] initWithConnectionString:@"postgres://localhost/database"]);
    XCTAssertNoThrow([[PGKAsyncConnection alloc] initWithConnectionString:@"postgres://db.example/database?sslmode=verify-full&sslrootcert=%2Ftmp%2Fca.pem"]);
}

- (void)testAsyncConnectionRejectsEmbeddedNULAndUnsafeSchema {
    NSString *nulURI = [NSString stringWithFormat:@"postgres://localhost/data%Cbase", (unichar)0];
    XCTAssertThrowsSpecificNamed([[PGKAsyncConnection alloc] initWithConnectionString:nulURI],
                                 NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[PGKAsyncConnection alloc] initWithConnectionString:@"postgres://localhost/database"
                                                                    applicationSchema:@"pg_catalog"],
                                 NSException, NSInvalidArgumentException);
}

- (void)withTemporaryEnvironment:(NSDictionary<NSString *, NSString *> *)values
                           block:(dispatch_block_t)block {
    NSMutableDictionary<NSString *, NSString *> *previousValues = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *previouslyUnset = [NSMutableSet set];

    for (NSString *name in values) {
        const char *oldValue = getenv(name.UTF8String);
        if (oldValue != NULL) {
            previousValues[name] = [NSString stringWithUTF8String:oldValue] ?: @"";
        } else {
            [previouslyUnset addObject:name];
        }
        setenv(name.UTF8String, values[name].UTF8String, 1);
    }

    @try {
        block();
    } @finally {
        for (NSString *name in values) {
            if ([previouslyUnset containsObject:name]) {
                unsetenv(name.UTF8String);
            } else {
                setenv(name.UTF8String, previousValues[name].UTF8String, 1);
            }
        }
    }
}

@end
