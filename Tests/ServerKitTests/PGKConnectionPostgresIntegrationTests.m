#import <XCTest/XCTest.h>

#import <DatabaseKit/DatabaseKit.h>
#import <PostgresKit/PostgresKit.h>

static NSString *DBKPostgresModelContextRecordTableName = nil;

@interface DBKPostgresModelContextRecord : NSObject <DBKPersistableModel>
@property (nonatomic, strong) id recordID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *message;
@property (nonatomic, copy) NSString *createdAt;
@property (nonatomic, assign) NSUInteger beforeSaveCount;
@property (nonatomic, assign) NSUInteger afterSaveCount;
@property (nonatomic, assign) NSUInteger beforeDeleteCount;
@property (nonatomic, assign) NSUInteger afterDeleteCount;
@end

@implementation DBKPostgresModelContextRecord

+ (NSString *)tableName {
    return DBKPostgresModelContextRecordTableName;
}

+ (NSString *)primaryKeyColumn {
    return @"id";
}

+ (NSSet<NSString *> *)writableColumns {
    return [NSSet setWithArray:@[ @"title", @"message" ]];
}

+ (NSSet<NSString *> *)persistenceScopeColumns {
    return [NSSet set];
}

+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{
        @"id": @"recordID",
        @"title": @"title",
        @"message": @"message",
        @"created_at": @"createdAt"
    };
}

- (BOOL)beforeSave:(NSError **)error {
    self.beforeSaveCount += 1;
    return YES;
}

- (void)afterSave {
    self.afterSaveCount += 1;
}

- (BOOL)beforeDelete:(NSError **)error {
    self.beforeDeleteCount += 1;
    return YES;
}

- (void)afterDelete {
    self.afterDeleteCount += 1;
}

@end

@interface PGKConnectionPostgresIntegrationTests : XCTestCase
@end

@implementation PGKConnectionPostgresIntegrationTests

- (void)testDefaultAndCustomSearchPathsSupportUnqualifiedApplicationTables {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *publicTable = [self uniqueTableNameWithPrefix:@"default_schema"];
    NSString *customSchema = [self uniqueTableNameWithPrefix:@"schema"];
    NSString *customTable = [self uniqueTableNameWithPrefix:@"custom_schema"];
    PGKConnection *bootstrap = [[PGKConnection alloc] initWithConnectionString:databaseURL];
    NSError *error = nil;

    @try {
        NSString *createPublicSQL =
            [NSString stringWithFormat:@"CREATE TABLE %@ (id INTEGER PRIMARY KEY)", publicTable];
        DBKResult *createPublicResult = [bootstrap executeScript:createPublicSQL error:&error];
        XCTAssertNotNil(createPublicResult);
        XCTAssertNil(error);
        DBKResult *publicResult =
            [bootstrap execute:[NSString stringWithFormat:@"SELECT COUNT(*) AS count FROM %@", publicTable]
                     parameters:@[]
                          error:&error];
        XCTAssertNotNil(publicResult);
        XCTAssertNil(error);

        NSString *createSchemaSQL = [NSString stringWithFormat:@"CREATE SCHEMA %@", customSchema];
        DBKResult *createSchemaResult = [bootstrap executeScript:createSchemaSQL error:&error];
        XCTAssertNotNil(createSchemaResult);
        XCTAssertNil(error);

        PGKConnection *custom =
            [[PGKConnection alloc] initWithConnectionString:databaseURL
                                          applicationSchema:customSchema];
        @try {
            NSString *createCustomSQL =
                [NSString stringWithFormat:@"CREATE TABLE %@ (id INTEGER PRIMARY KEY)", customTable];
            DBKResult *createCustomResult = [custom executeScript:createCustomSQL error:&error];
            XCTAssertNotNil(createCustomResult);
            XCTAssertNil(error);
            DBKResult *schemaResult = [custom execute:@"SELECT current_schema() AS schema"
                                           parameters:@[]
                                                error:&error];
            XCTAssertNil(error);
            XCTAssertEqualObjects([schemaResult.rows.firstObject stringForColumn:@"schema"],
                                  customSchema);
        } @finally {
            [custom disconnect];
        }
    } @finally {
        [bootstrap executeScript:[NSString stringWithFormat:@"DROP TABLE IF EXISTS public.%@", publicTable]
                            error:NULL];
        [bootstrap executeScript:[NSString stringWithFormat:@"DROP SCHEMA IF EXISTS %@ CASCADE", customSchema]
                            error:NULL];
        [bootstrap disconnect];
    }
}

- (void)testConnectionExecutesParameterizedQueriesAgainstPostgres {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *tableName = [self uniqueTableNameWithPrefix:@"pgk_connection"];
    NSString *qualifiedTableName = [@"public." stringByAppendingString:tableName];
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:databaseURL];
    NSError *error = nil;

    @try {
        DBKResult *createResult =
            [connection executeScript:[NSString stringWithFormat:@"CREATE TABLE %@ (id INTEGER PRIMARY KEY, name TEXT NOT NULL, note TEXT)", qualifiedTableName]
                                error:&error];
        XCTAssertNotNil(createResult);
        XCTAssertNil(error);

        DBKResult *insertResult =
            [connection execute:[NSString stringWithFormat:@"INSERT INTO %@ (id, name, note) VALUES ($1::integer, $2, $3)", qualifiedTableName]
                     parameters:@[ @1, @"O'Reilly", [NSNull null] ]
                          error:&error];
        XCTAssertNotNil(insertResult);
        XCTAssertNil(error);

        DBKResult *result = [connection execute:[NSString stringWithFormat:@"SELECT name, note FROM %@ WHERE id = $1::integer", qualifiedTableName]
                                     parameters:@[ @1 ]
                                          error:&error];
        XCTAssertNil(error);
        XCTAssertEqual(result.rows.count, (NSUInteger)1);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"name"], @"O'Reilly");
        XCTAssertNil([result.rows.firstObject valueForColumn:@"note"]);
    } @finally {
        [connection executeScript:[NSString stringWithFormat:@"DROP TABLE IF EXISTS %@", qualifiedTableName]
                            error:NULL];
        [connection disconnect];
    }
}

- (void)testAsyncConnectionExecutesParameterizedQueryWithoutBlockingAWorker {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    PGKAsyncConnection *connection =
        [[PGKAsyncConnection alloc] initWithConnectionString:databaseURL];
    XCTestExpectation *completed = [self expectationWithDescription:@"async query completed"];

    [connection execute:@"SELECT $1::text AS value"
             parameters:@[ @"async-value" ]
               deadline:[NSDate dateWithTimeIntervalSinceNow:5]
             completion:^(DBKResult *result, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"value"], @"async-value");
        [completed fulfill];
    }];

    [self waitForExpectations:@[ completed ] timeout:10];
    [connection disconnect];
}

- (void)testAsyncConnectionDeadlineCancelsAndAllowsALaterQuery {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    PGKAsyncConnection *connection =
        [[PGKAsyncConnection alloc] initWithConnectionString:databaseURL];
    XCTestExpectation *cancelled = [self expectationWithDescription:@"query cancelled"];

    [connection execute:@"SELECT pg_sleep(1)"
             parameters:@[]
               deadline:[NSDate dateWithTimeIntervalSinceNow:0.05]
             completion:^(DBKResult *result, NSError *error) {
        XCTAssertNil(result);
        XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
        XCTAssertEqual(error.code, PGKConnectionErrorQueryCancelled);
        [cancelled fulfill];
    }];
    [self waitForExpectations:@[ cancelled ] timeout:5];

    XCTestExpectation *reconnected = [self expectationWithDescription:@"connection recovered"];
    [connection execute:@"SELECT 1 AS value"
             parameters:@[]
               deadline:[NSDate dateWithTimeIntervalSinceNow:5]
             completion:^(DBKResult *result, NSError *error) {
        XCTAssertNil(error);
        XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"value"], @"1");
        [reconnected fulfill];
    }];
    [self waitForExpectations:@[ reconnected ] timeout:10];
    [connection disconnect];
}

- (void)testConnectionDeadlineCancelsLongRunningPostgresQuery {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    PGKConnection *connection = [[PGKConnection alloc] initWithConnectionString:databaseURL];
    connection.statementTimeout = 5.0;
    NSError *error = nil;

    DBKResult *result = [connection execute:@"SELECT pg_sleep(1)"
                                 parameters:@[]
                                   deadline:[NSDate dateWithTimeIntervalSinceNow:0.05]
                                      error:&error];

    XCTAssertNil(result);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorQueryCancelled);
    XCTAssertFalse(connection.isHealthy);
    [connection disconnect];
}

- (void)testConnectionPoolExecutesQueriesAndFailsCleanlyWhenExhausted {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    PGKConnectionPool *pool = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                               maximumConnections:1];
    pool.checkoutTimeout = 0.05;
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *backgroundError = nil;
        dispatch_semaphore_signal(started);
        [pool execute:@"SELECT pg_sleep(0.25)" parameters:@[] error:&backgroundError];
        dispatch_semaphore_signal(finished);
    });

    dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
    [NSThread sleepForTimeInterval:0.05];

    NSError *error = nil;
    DBKResult *result = [pool execute:@"SELECT 1 AS value" parameters:@[] error:&error];
    XCTAssertNil(result);
    XCTAssertEqualObjects(error.domain, PGKConnectionErrorDomain);
    XCTAssertEqual(error.code, PGKConnectionErrorPoolExhausted);

    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    error = nil;
    result = [pool execute:@"SELECT 2 AS value" parameters:@[] error:&error];
    XCTAssertNil(error);
    XCTAssertEqualObjects([result.rows.firstObject stringForColumn:@"value"], @"2");
    [pool disconnectAll];
}

- (void)testModelContextPersistsUpdatesAndDeletesAgainstPostgres {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *tableName = [self uniqueTableNameWithPrefix:@"model_context"];
    NSString *qualifiedTableName = [@"public." stringByAppendingString:tableName];
    DBKPostgresModelContextRecordTableName = qualifiedTableName;
    PGKConnectionPool *pool = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                               maximumConnections:2];
    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:pool];
    NSError *error = nil;

    @try {
        DBKResult *createResult =
            [pool executeScript:[NSString stringWithFormat:
                @"CREATE TABLE %@ ("
                 "id BIGSERIAL PRIMARY KEY, "
                 "title TEXT NOT NULL, "
                 "message TEXT, "
                 "created_at TIMESTAMPTZ NOT NULL DEFAULT now())",
                qualifiedTableName]
                         error:&error];
        XCTAssertNotNil(createResult);
        XCTAssertNil(error);

        DBKPostgresModelContextRecord *record = [[DBKPostgresModelContextRecord alloc] init];
        record.title = @"Hello";
        record.message = @"First";
        XCTAssertTrue([context save:record error:&error]);
        XCTAssertNil(error);
        XCTAssertNotNil(record.recordID);
        XCTAssertNotNil(record.createdAt);
        XCTAssertEqual(record.beforeSaveCount, (NSUInteger)1);
        XCTAssertEqual(record.afterSaveCount, (NSUInteger)1);

        record.title = @"Updated";
        record.message = nil;
        XCTAssertTrue([context save:record error:&error]);
        XCTAssertNil(error);
        XCTAssertEqual(record.beforeSaveCount, (NSUInteger)2);
        XCTAssertEqual(record.afterSaveCount, (NSUInteger)2);

        DBKResult *selected =
            [pool execute:[NSString stringWithFormat:@"SELECT title, message FROM %@ WHERE id = $1::bigint",
                                                     qualifiedTableName]
               parameters:@[ record.recordID ]
                    error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([selected.rows.firstObject stringForColumn:@"title"], @"Updated");
        XCTAssertNil([selected.rows.firstObject valueForColumn:@"message"]);

        XCTAssertTrue([context deleteModel:record error:&error]);
        XCTAssertNil(error);
        XCTAssertEqual(record.beforeDeleteCount, (NSUInteger)1);
        XCTAssertEqual(record.afterDeleteCount, (NSUInteger)1);

        DBKResult *count =
            [pool execute:[NSString stringWithFormat:@"SELECT COUNT(*) AS count FROM %@",
                                                     qualifiedTableName]
               parameters:@[]
                    error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([count.rows.firstObject stringForColumn:@"count"], @"0");
    } @finally {
        [pool executeScript:[NSString stringWithFormat:@"DROP TABLE IF EXISTS %@", qualifiedTableName]
                      error:NULL];
        [pool disconnectAll];
        DBKPostgresModelContextRecordTableName = nil;
    }
}

- (NSString *)postgresIntegrationDatabaseURL {
    NSString *databaseURL = [[[NSProcessInfo processInfo] environment]
                             objectForKey:@"SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL"];
    if (databaseURL.length == 0) {
        XCTSkip(@"Set SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL to run PostgresKit integration tests.");
    }
    return databaseURL;
}

- (NSString *)uniqueTableNameWithPrefix:(NSString *)prefix {
    NSString *suffix = [[[NSUUID UUID] UUIDString] lowercaseString];
    suffix = [suffix stringByReplacingOccurrencesOfString:@"-" withString:@""];
    suffix = [suffix substringToIndex:MIN(suffix.length, (NSUInteger)24)];
    return [NSString stringWithFormat:@"sk_%@_%@", prefix, suffix];
}

@end
