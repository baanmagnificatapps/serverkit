#import <XCTest/XCTest.h>

#import <DatabaseKit/DatabaseKit.h>
#import <PostgresKit/PostgresKit.h>

@interface DBKSQLMigratorPostgresIntegrationTests : XCTestCase
@end

@implementation DBKSQLMigratorPostgresIntegrationTests

- (void)testAppliesSQLMigrationsAgainstPostgresAndDetectsChecksumDrift {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];

    NSString *suffix = [[[NSUUID UUID] UUIDString] lowercaseString];
    suffix = [suffix stringByReplacingOccurrencesOfString:@"-" withString:@""];
    suffix = [suffix substringToIndex:MIN(suffix.length, (NSUInteger)24)];
    NSString *tableName = [@"sk_migration_integration_" stringByAppendingString:suffix];
    NSString *qualifiedTableName = [@"public." stringByAppendingString:tableName];
    long long baseVersion = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
    NSString *firstVersion = [NSString stringWithFormat:@"%lld01", baseVersion];
    NSString *secondVersion = [NSString stringWithFormat:@"%lld02", baseVersion];
    NSString *migrationsPath = [self makeMigrationsDirectoryWithTableName:tableName
                                                              firstVersion:firstVersion
                                                             secondVersion:secondVersion];

    PGKConnectionPool *database = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                   maximumConnections:2];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database
                                                         migrationsPath:migrationsPath];
    NSError *error = nil;

    @try {
        NSUInteger appliedCount = 0;
        XCTAssertTrue([migrator migrateWithAppliedCount:&appliedCount error:&error]);
        XCTAssertNil(error);
        XCTAssertEqual(appliedCount, (NSUInteger)2);

        DBKResult *countResult =
            [database execute:[NSString stringWithFormat:@"SELECT COUNT(*) AS count FROM %@", tableName]
                   parameters:@[]
                        error:&error];
        XCTAssertNil(error);
        XCTAssertEqualObjects([countResult.rows.firstObject stringForColumn:@"count"], @"2");

        DBKResult *trackingResult =
            [database execute:@"SELECT version FROM serverkit.serverkit_schema_migrations WHERE version IN ($1, $2) ORDER BY version"
                   parameters:@[ firstVersion, secondVersion ]
                        error:&error];
        XCTAssertNil(error);
        XCTAssertEqual(trackingResult.rows.count, (NSUInteger)2);
        XCTAssertEqualObjects([trackingResult.rows[0] stringForColumn:@"version"], firstVersion);
        XCTAssertEqualObjects([trackingResult.rows[1] stringForColumn:@"version"], secondVersion);

        appliedCount = 99;
        XCTAssertTrue([migrator migrateWithAppliedCount:&appliedCount error:&error]);
        XCTAssertNil(error);
        XCTAssertEqual(appliedCount, (NSUInteger)0);

        NSString *changedSQL = [NSString stringWithFormat:@"CREATE TABLE %@ (id INTEGER PRIMARY KEY);", qualifiedTableName];
        NSString *changedMigrationPath =
            [migrationsPath stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@_create_integration_table.sql", firstVersion]];
        BOOL changedMigrationWritten = [changedSQL writeToFile:changedMigrationPath
                                                    atomically:YES
                                                      encoding:NSUTF8StringEncoding
                                                         error:&error];
        XCTAssertTrue(changedMigrationWritten);
        XCTAssertNil([migrator pendingMigrationsWithError:&error]);
        XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
        XCTAssertEqual(error.code, DBKSQLMigratorErrorChangedAppliedMigration);
    } @finally {
        [database execute:[NSString stringWithFormat:@"DROP TABLE IF EXISTS %@", qualifiedTableName]
               parameters:@[]
                    error:NULL];
        [database execute:@"DELETE FROM serverkit.serverkit_schema_migrations WHERE version IN ($1, $2)"
               parameters:@[ firstVersion, secondVersion ]
                    error:NULL];
        [database disconnectAll];
    }
}

- (void)testFailsCleanlyWhenPostgresMigrationLockIsHeld {
    NSString *databaseURL = [self postgresIntegrationDatabaseURL];
    NSString *migrationsPath = [self makeMigrationsDirectoryWithTableName:@"sk_migration_lock_test"
                                                              firstVersion:@"202609040001"
                                                             secondVersion:@"202609040002"];

    PGKConnection *lockHolder = [[PGKConnection alloc] initWithConnectionString:databaseURL];
    PGKConnectionPool *migrationDatabase = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                            maximumConnections:2];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:migrationDatabase
                                                         migrationsPath:migrationsPath];

    @try {
        NSError *error = nil;
        XCTAssertTrue([lockHolder tryAcquireMigrationLockWithIdentifier:DBKSQLMigratorDefaultLockIdentifier
                                                                  error:&error]);
        XCTAssertNil(error);

        XCTAssertFalse([migrator migrateWithError:&error]);
        XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
        XCTAssertEqual(error.code, DBKSQLMigratorErrorMigrationLockUnavailable);
        XCTAssertEqualObjects(error.localizedDescription, @"Another ServerKit migration is already running.");
    } @finally {
        [lockHolder releaseMigrationLockWithIdentifier:DBKSQLMigratorDefaultLockIdentifier
                                                error:NULL];
        [lockHolder disconnect];
        [migrationDatabase disconnectAll];
    }
}

- (NSString *)postgresIntegrationDatabaseURL {
    NSString *databaseURL = [[[NSProcessInfo processInfo] environment]
                             objectForKey:@"SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL"];
    if (databaseURL.length == 0) {
        XCTSkip(@"Set SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL to run Postgres migration integration tests.");
    }
    return databaseURL;
}

- (NSString *)makeMigrationsDirectoryWithTableName:(NSString *)tableName
                                      firstVersion:(NSString *)firstVersion
                                     secondVersion:(NSString *)secondVersion {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"serverkit-postgres-migrations-%@",
                       [[NSUUID UUID] UUIDString]]];
    BOOL directoryCreated = [[NSFileManager defaultManager] createDirectoryAtPath:path
                                                      withIntermediateDirectories:YES
                                                                       attributes:nil
                                                                            error:NULL];
    XCTAssertTrue(directoryCreated);

    NSString *createSQL =
        [NSString stringWithFormat:@"CREATE TABLE %@ (id INTEGER PRIMARY KEY, name TEXT NOT NULL);",
                                   tableName];
    NSString *seedSQL =
        [NSString stringWithFormat:
            @"INSERT INTO %@ (id, name) VALUES (1, 'alpha');\n"
             "INSERT INTO %@ (id, name) VALUES (2, 'beta');",
            tableName,
            tableName];

    NSString *createPath =
        [path stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@_create_integration_table.sql", firstVersion]];
    NSString *seedPath =
        [path stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@_seed_integration_table.sql", secondVersion]];
    XCTAssertTrue([createSQL writeToFile:createPath
                              atomically:YES
                                encoding:NSUTF8StringEncoding
                                   error:NULL]);
    XCTAssertTrue([seedSQL writeToFile:seedPath
                            atomically:YES
                              encoding:NSUTF8StringEncoding
                                 error:NULL]);
    return path;
}

@end
