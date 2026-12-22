#import <XCTest/XCTest.h>
#import <DatabaseKit/DatabaseKit.h>
#import <PostgresKit/PostgresKit.h>

@interface DBKFakeMigrationDatabase : NSObject <DBKDatabase, DBKScriptExecuting, DBKMigrationLocking, DBKMigrationStorage>
@property (nonatomic, strong) NSMutableArray<NSString *> *commands;
@property (nonatomic, strong) NSMutableArray<NSString *> *scripts;
@property (nonatomic, strong) NSMutableArray<NSString *> *events;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *appliedChecksums;
@property (nonatomic, copy) NSString *failingScriptFragment;
@property (nonatomic, assign) BOOL migrationLockAvailable;
@property (nonatomic, assign) BOOL failMigrationLockAcquire;
@property (nonatomic, assign) BOOL failMigrationLockRelease;
@property (nonatomic, assign) NSUInteger acquireLockCount;
@property (nonatomic, assign) NSUInteger releaseLockCount;
@end

@implementation DBKFakeMigrationDatabase

+ (NSString *)migrationSetupSQL { return [PGKConnection migrationSetupSQL]; }
+ (NSString *)migrationReadSQL { return [PGKConnection migrationReadSQL]; }
+ (NSString *)migrationInsertSQL { return [PGKConnection migrationInsertSQL]; }

- (instancetype)init {
    self = [super init];
    if (self) {
        _commands = [NSMutableArray array];
        _scripts = [NSMutableArray array];
        _events = [NSMutableArray array];
        _appliedChecksums = [NSMutableDictionary dictionary];
        _migrationLockAvailable = YES;
    }
    return self;
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    [self.commands addObject:sql];
    [self.events addObject:[@"execute:" stringByAppendingString:sql]];
    if ([sql hasPrefix:@"SELECT version, checksum"]) {
        NSMutableArray<DBKRow *> *rows = [NSMutableArray array];
        NSArray<NSString *> *versions = [[self.appliedChecksums allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *version in versions) {
            [rows addObject:[[DBKRow alloc] initWithValues:@{
                @"version": version,
                @"checksum": self.appliedChecksums[version]
            }]];
        }
        return [[DBKResult alloc] initWithRows:rows rowsAffected:rows.count];
    }

    if ([sql hasPrefix:@"INSERT INTO serverkit.serverkit_schema_migrations"]) {
        self.appliedChecksums[parameters[0]] = parameters[2];
    }
    return [[DBKResult alloc] initWithRows:@[] rowsAffected:-1];
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    [self.scripts addObject:sql];
    [self.events addObject:[@"script:" stringByAppendingString:sql]];
    if (self.failingScriptFragment.length > 0 &&
        [sql rangeOfString:self.failingScriptFragment].location != NSNotFound) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"DBKFakeMigrationDatabase"
                                         code:1
                                     userInfo:@{ NSLocalizedDescriptionKey: @"script failed" }];
        }
        return nil;
    }
    return [[DBKResult alloc] initWithRows:@[] rowsAffected:-1];
}

- (BOOL)tryAcquireMigrationLockWithIdentifier:(long long)identifier
                                        error:(NSError **)error {
    self.acquireLockCount += 1;
    [self.events addObject:@"acquire-lock"];
    if (self.failMigrationLockAcquire) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"DBKFakeMigrationDatabase"
                                         code:2
                                     userInfo:@{ NSLocalizedDescriptionKey: @"lock query failed" }];
        }
        return NO;
    }
    return self.migrationLockAvailable;
}

- (BOOL)releaseMigrationLockWithIdentifier:(long long)identifier
                                     error:(NSError **)error {
    self.releaseLockCount += 1;
    [self.events addObject:@"release-lock"];
    if (self.failMigrationLockRelease) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:@"DBKFakeMigrationDatabase"
                                         code:3
                                     userInfo:@{ NSLocalizedDescriptionKey: @"unlock query failed" }];
        }
        return NO;
    }
    return YES;
}

@end

@interface DBKSQLMigratorTests : XCTestCase
@end

@implementation DBKSQLMigratorTests

- (void)testLoadMigrationsSortsSQLFilesAndComputesChecksums {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040002_create_comments.sql": @"CREATE TABLE comments (id BIGINT PRIMARY KEY);",
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);",
        @".ignored.sql": @"SELECT 1;",
        @"README.md": @"ignored"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    NSArray<DBKSQLMigration *> *migrations = [migrator loadMigrationsWithError:&error];

    XCTAssertNil(error);
    XCTAssertEqual(migrations.count, (NSUInteger)2);
    XCTAssertEqualObjects(migrations[0].version, @"202609040001");
    XCTAssertEqualObjects(migrations[1].version, @"202609040002");
    XCTAssertEqual(migrations[0].checksum.length, (NSUInteger)64);
}

- (void)testMigrateAppliesPendingMigrationsInsideTransactionsAndRecordsChecksums {
    NSString *firstSQL = @"CREATE TABLE articles (id BIGINT PRIMARY KEY);";
    NSString *secondSQL = @"CREATE TABLE comments (id BIGINT PRIMARY KEY);";
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": firstSQL,
        @"202609040002_create_comments.sql": secondSQL
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    NSUInteger appliedCount = 0;
    XCTAssertTrue([migrator migrateWithAppliedCount:&appliedCount error:&error]);

    XCTAssertNil(error);
    XCTAssertEqual(appliedCount, (NSUInteger)2);
    XCTAssertEqual(database.scripts.count, (NSUInteger)3);
    XCTAssertTrue([database.scripts.firstObject hasPrefix:@"CREATE SCHEMA IF NOT EXISTS serverkit;"]);
    XCTAssertEqualObjects([database.scripts subarrayWithRange:NSMakeRange(1, 2)], (@[ firstSQL, secondSQL ]));
    XCTAssertEqual(database.appliedChecksums.count, (NSUInteger)2);
    NSArray<NSString *> *beginCommands =
        [database.commands filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF == %@", @"BEGIN"]];
    NSArray<NSString *> *commitCommands =
        [database.commands filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF == %@", @"COMMIT"]];
    XCTAssertEqual(beginCommands.count, (NSUInteger)2);
    XCTAssertEqual(commitCommands.count, (NSUInteger)2);
    XCTAssertEqual(database.acquireLockCount, (NSUInteger)1);
    XCTAssertEqual(database.releaseLockCount, (NSUInteger)1);
    XCTAssertEqualObjects(database.events.firstObject, @"acquire-lock");
    XCTAssertEqualObjects(database.events.lastObject, @"release-lock");
}

- (void)testPendingMigrationsSkipAppliedVersionsWithMatchingChecksums {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);",
        @"202609040002_create_comments.sql": @"CREATE TABLE comments (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];
    NSArray<DBKSQLMigration *> *all = [migrator loadMigrationsWithError:NULL];
    database.appliedChecksums[all.firstObject.version] = all.firstObject.checksum;

    NSError *error = nil;
    NSArray<DBKSQLMigration *> *pending = [migrator pendingMigrationsWithError:&error];

    XCTAssertNil(error);
    XCTAssertEqual(pending.count, (NSUInteger)1);
    XCTAssertEqualObjects(pending.firstObject.version, @"202609040002");
}

- (void)testRejectsChangedAppliedMigration {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    database.appliedChecksums[@"202609040001"] = @"different";
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertNil([migrator pendingMigrationsWithError:&error]);
    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorChangedAppliedMigration);
}

- (void)testRollsBackFailedMigrationScript {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    database.failingScriptFragment = @"CREATE TABLE articles";
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertFalse([migrator migrateWithError:&error]);

    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorMigrationFailed);
    XCTAssertTrue([database.commands containsObject:@"ROLLBACK"]);
    XCTAssertFalse([database.commands containsObject:@"COMMIT"]);
    XCTAssertEqual(database.releaseLockCount, (NSUInteger)1);
}

- (void)testFailsCleanlyWhenMigrationLockIsUnavailable {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    database.migrationLockAvailable = NO;
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertFalse([migrator migrateWithError:&error]);

    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorMigrationLockUnavailable);
    XCTAssertEqualObjects(error.localizedDescription, @"Another ServerKit migration is already running.");
    XCTAssertEqual(database.acquireLockCount, (NSUInteger)1);
    XCTAssertEqual(database.releaseLockCount, (NSUInteger)0);
    XCTAssertEqual(database.commands.count, (NSUInteger)0);
    XCTAssertEqual(database.scripts.count, (NSUInteger)0);
}

- (void)testReportsMigrationLockQueryFailure {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    database.failMigrationLockAcquire = YES;
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertFalse([migrator migrateWithError:&error]);

    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorMigrationLockFailed);
    XCTAssertEqual(database.acquireLockCount, (NSUInteger)1);
    XCTAssertEqual(database.releaseLockCount, (NSUInteger)0);
}

- (void)testReportsMigrationLockReleaseFailureAfterSuccessfulMigration {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    database.failMigrationLockRelease = YES;
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertFalse([migrator migrateWithError:&error]);

    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorMigrationLockFailed);
    XCTAssertEqual(database.acquireLockCount, (NSUInteger)1);
    XCTAssertEqual(database.releaseLockCount, (NSUInteger)1);
}

- (void)testRejectsDuplicateMigrationVersions {
    NSString *path = [self makeMigrationsDirectory:@{
        @"202609040001_create_articles.sql": @"CREATE TABLE articles (id BIGINT PRIMARY KEY);",
        @"202609040001_create_comments.sql": @"CREATE TABLE comments (id BIGINT PRIMARY KEY);"
    }];
    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertNil([migrator loadMigrationsWithError:&error]);
    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorDuplicateMigrationVersion);
}

- (void)testRejectsMigrationSymlinkEscapingDirectory {
    NSString *path = [self makeMigrationsDirectory:@{}];
    NSString *outsidePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"serverkit-outside-migration-%@.sql",
                              [[NSUUID UUID] UUIDString]]];
    XCTAssertTrue([@"CREATE TABLE unsafe (id BIGINT PRIMARY KEY);"
                   writeToFile:outsidePath
                   atomically:YES
                   encoding:NSUTF8StringEncoding
                   error:NULL]);

    NSString *linkPath = [path stringByAppendingPathComponent:@"202609040001_unsafe.sql"];
    XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:linkPath
                                                        withDestinationPath:outsidePath
                                                                     error:NULL]);

    DBKFakeMigrationDatabase *database = [[DBKFakeMigrationDatabase alloc] init];
    DBKSQLMigrator *migrator = [[DBKSQLMigrator alloc] initWithDatabase:database migrationsPath:path];

    NSError *error = nil;
    XCTAssertNil([migrator loadMigrationsWithError:&error]);
    XCTAssertEqualObjects(error.domain, DBKSQLMigratorErrorDomain);
    XCTAssertEqual(error.code, DBKSQLMigratorErrorInvalidMigrationFile);
}

- (NSString *)makeMigrationsDirectory:(NSDictionary<NSString *, NSString *> *)files {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"serverkit-migrations-%@",
                       [[NSUUID UUID] UUIDString]]];
    XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:path
                                            withIntermediateDirectories:YES
                                                             attributes:nil
                                                                  error:NULL]);
    for (NSString *filename in files) {
        NSString *filePath = [path stringByAppendingPathComponent:filename];
        XCTAssertTrue([files[filename] writeToFile:filePath
                                        atomically:YES
                                          encoding:NSUTF8StringEncoding
                                             error:NULL]);
    }
    return path;
}

@end
