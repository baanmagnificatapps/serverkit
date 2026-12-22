#import <XCTest/XCTest.h>
#import <SQLiteKit/SQLiteKit.h>
#import <dispatch/dispatch.h>
#import <sqlite3.h>

@interface SQLiteConnectionTests : XCTestCase
@end

static NSDate *Deadline(void) { return [NSDate dateWithTimeIntervalSinceNow:5]; }

static SQLiteConnection *TestDB(void) {
    SQLiteConnection *db = [[SQLiteConnection alloc] initWithPath:@":memory:"];
    [db execute:@"CREATE TABLE items(id INTEGER PRIMARY KEY, value TEXT NOT NULL UNIQUE)" parameters:@[] error:NULL];
    return db;
}

static NSInteger CountItems(id<DBKDatabase> db) {
    DBKResult *result = [db execute:@"SELECT count(*) AS n FROM items" parameters:@[] error:NULL];
    return result ? [[result.rows.firstObject valueForColumn:@"n"] integerValue] : -1;
}

@implementation SQLiteConnectionTests

- (void)testBindingAndResults {
    SQLiteConnection *db = TestDB();
    NSString *text = @"‘hello’ 🧪'); DROP TABLE items; --";
    DBKResult *insert = [db execute:@"INSERT INTO items(value) VALUES (?) RETURNING id" parameters:@[text] error:NULL];
    XCTAssertEqual(insert.rowsAffected, 1);
    XCTAssertEqualObjects([insert.rows.firstObject valueForColumn:@"id"], @1);
    DBKResult *query = [db execute:@"SELECT * FROM items WHERE value=$2 AND id=$1 AND value=$2"
                        parameters:@[@1, text] error:NULL];
    XCTAssertEqualObjects([query.rows.firstObject stringForColumn:@"value"], text);
    XCTAssertEqual(query.rowsAffected, 0);
    NSString *embedded = [NSString stringWithFormat:@"a%cb", 0];
    NSArray *params = @[@(LLONG_MIN), @3.5, [NSNull null], [NSData data], [NSData dataWithBytes:"a\0b" length:3], embedded];
    DBKRow *row = [db execute:@"SELECT ? AS i, ? AS f, ? AS n, ? AS empty, ? AS b, ? AS t"
                   parameters:params error:NULL].rows.firstObject;
    XCTAssertEqualObjects(row.values, (@{@"i":params[0], @"f":params[1], @"n":params[2],
                                         @"empty":params[3], @"b":params[4], @"t":params[5]}));
    XCTAssertNil([row valueForColumn:@"n"]);
    XCTAssertEqual([db execute:@"DELETE FROM items WHERE id=5" parameters:@[] error:NULL].rowsAffected, 0);
    XCTAssertEqual([db execute:@"UPDATE items SET value='updated'" parameters:@[] error:NULL].rowsAffected, 1);
    XCTAssertEqual([db execute:@"DELETE FROM items" parameters:@[] error:NULL].rowsAffected, 1);
}

- (void)testInvalidInputAndConnectionState {
    SQLiteConnection *db = TestDB();
    for (NSString *sql in @[@"/* hi */ BEGIN", @"SAVEPOINT new", @"PRAGMA foreign_keys=OFF",
                            @"ATTACH ':memory:' AS other", @"INSERT INTO items VALUES(1,'x'); DELETE FROM items",
                            @"CREATE TEMP TABLE leaked(v)", @"SELECT ?", @"", @"-- only a comment",
                            [NSString stringWithFormat:@"SELECT 1%cignored", 0]]) {
        NSError *error = nil;
        XCTAssertNil([db execute:sql parameters:@[] error:&error]);
        XCTAssertEqualObjects(error.domain, SQLiteConnectionErrorDomain);
    }
    XCTAssertNil([db execute:@"SELECT ?" parameters:@[[NSDate date]] error:NULL]);
    XCTAssertNil([db execute:@"SELECT $2" parameters:@[@1] error:NULL]);
    XCTAssertNil([db execute:@"SELECT 1" parameters:@[@1] error:NULL]);
    XCTAssertEqual(CountItems(db), 0);
    XCTAssertNotNil([db execute:@"CREATE TABLE linked(ref REFERENCES items(id))" parameters:@[] error:NULL]);
    XCTAssertNil([db execute:@"INSERT INTO linked VALUES (12)" parameters:@[] error:NULL]);
}

- (void)testTransactionIsolationAndSavepoints {
    SQLiteConnection *db = TestDB();
    __block id<DBKTransaction> escaped;
    BOOL ok = [db performTransactionWithOptions:nil deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
        escaped = tx;
        XCTAssertNil([db execute:@"SELECT 1" parameters:@[] error:NULL]);
        XCTAssertNotNil([tx execute:@"INSERT INTO items(value) VALUES('one')" parameters:@[] error:error]);
        BOOL nested = [tx performSavepoint:^BOOL(id<DBKTransaction> inner, NSError **failure) {
            XCTAssertEqual(CountItems(tx), -1);
            XCTAssertNotNil([inner execute:@"INSERT INTO items(value) VALUES('two')" parameters:@[] error:NULL]);
            XCTAssertNil([inner execute:@"INSERT INTO items(value) VALUES('one')" parameters:@[] error:NULL]);
            return YES;
        } error:NULL];
        XCTAssertFalse(nested);
        XCTAssertEqual(CountItems(tx), 1);
        return [tx performSavepoint:^BOOL(id<DBKTransaction> inner, NSError **failure) {
            return [inner execute:@"INSERT INTO items(value) VALUES('three')" parameters:@[] error:failure] != nil;
        } error:error];
    } error:NULL];
    XCTAssertTrue(ok);
    XCTAssertEqual(CountItems(db), 2);
    XCTAssertEqual(CountItems(escaped), -1);
}

- (void)testAutomaticRollbackCannotEscapeASavepoint {
    SQLiteConnection *db = TestDB();
    BOOL ok = [db performTransactionWithOptions:nil deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
        [tx execute:@"INSERT INTO items VALUES(1,'one')" parameters:@[] error:NULL];
        [tx performSavepoint:^BOOL(id<DBKTransaction> inner, NSError **failure) {
            return [inner execute:@"INSERT OR ROLLBACK INTO items VALUES(1,'one')" parameters:@[] error:failure] != nil;
        } error:NULL];
        XCTAssertNil([tx execute:@"INSERT INTO items VALUES(2,'two')" parameters:@[] error:NULL]);
        return YES;
    } error:NULL];
    XCTAssertFalse(ok);
    XCTAssertEqual(CountItems(db), 0);
}

- (void)testRollbackAndExceptions {
    SQLiteConnection *db = TestDB();
    for (int mode = 0; mode < 3; ++mode) {
        @try {
            BOOL ok = [db performTransactionWithOptions:nil deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
                [tx execute:@"INSERT INTO items VALUES(1,'one')" parameters:@[] error:NULL];
                if (mode == 0) return NO;
                if (mode == 1) [NSException raise:@"test" format:@"rollback"];
                [tx executeScript:@"COMMIT; DELETE FROM items" error:NULL];
                return YES;
            } error:NULL];
            XCTAssertFalse(ok);
            XCTAssertNotEqual(mode, 1);
        } @catch (NSException *exception) {
            XCTAssertEqualObjects(exception.name, @"test");
        }
        XCTAssertEqual(CountItems(db), 0);
    }
}

- (void)testDeadlinesDoNotAffectNextQuery {
    SQLiteConnection *db = TestDB();
    NSError *error = nil;
    XCTAssertNil([db execute:@"SELECT 1" parameters:@[] deadline:NSDate.distantPast error:&error]);
    XCTAssertEqual(error.code, SQLITE_INTERRUPT);
    NSString *slow = @"WITH RECURSIVE t(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM t WHERE x<1000000000) SELECT sum(x) FROM t";
    XCTAssertNil([db execute:slow parameters:@[] deadline:[NSDate dateWithTimeIntervalSinceNow:0.02] error:&error]);
    XCTAssertEqual(error.code, SQLITE_INTERRUPT);
    XCTAssertEqual(CountItems(db), 0);
}

- (void)testSessionAndLockTimeout {
    SQLiteConnection *db = TestDB();
    __block id<DBKSession> escaped;
    BOOL ok = [db performWithSessionDeadline:Deadline() block:^BOOL(id<DBKSession> session, NSError **failure) {
        escaped = session;
        XCTAssertNotNil([session execute:@"INSERT INTO items VALUES(42,'abc'); -- comment" parameters:@[] error:failure]);
        DBKResult *r = [session execute:@"SELECT last_insert_rowid() AS id" parameters:@[] error:failure];
        XCTAssertEqualObjects([r.rows.firstObject valueForColumn:@"id"], @42);
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            @autoreleasepool {
                NSError *timeout = nil;
                XCTAssertEqual(CountItems(session), -1);
                XCTAssertNil([db execute:@"SELECT 1" parameters:@[] deadline:[NSDate dateWithTimeIntervalSinceNow:0.05]
                                   error:&timeout]);
                XCTAssertEqual(timeout.code, SQLITE_INTERRUPT);
                dispatch_semaphore_signal(done);
            }
        });
        XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0);
        return [session performTransactionWithOptions:nil deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
            XCTAssertEqual(CountItems(session), -1);
            return CountItems(tx) == 1;
        } error:failure];
    } error:NULL];
    XCTAssertTrue(ok);
    XCTAssertEqual(CountItems(escaped), -1);
    DBKResult *r = [db execute:@"SELECT last_insert_rowid() AS id" parameters:@[] error:NULL];
    XCTAssertEqualObjects([r.rows.firstObject valueForColumn:@"id"], @0);
}

- (void)testUnsupportedOptionsAndExpiredTransaction {
    SQLiteConnection *db = TestDB();
    DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
    options.localSettings = @{@"app.tenant": @"123"};
    BOOL ok = [db performTransactionWithOptions:options deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
        XCTFail(@"Unsupported options should fail before starting");
        return YES;
    } error:NULL];
    XCTAssertFalse(ok);
    NSError *failure = nil;
    ok = [db performTransactionWithOptions:nil deadline:[NSDate dateWithTimeIntervalSinceNow:0.05]
                                    block:^BOOL(id<DBKTransaction> tx, NSError **error) {
        [tx execute:@"INSERT INTO items VALUES(1,'test')" parameters:@[] error:error];
        [NSThread sleepForTimeInterval:0.07];
        return YES;
    } error:&failure];
    XCTAssertFalse(ok);
    XCTAssertEqual(failure.code, SQLITE_INTERRUPT);
    XCTAssertEqual(CountItems(db), 0);
}

- (void)testConcurrentUsers {
    SQLiteConnection *db = TestDB();
    NSMutableArray *failures = [NSMutableArray array];
    dispatch_apply(400, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(size_t i) {
        @autoreleasepool {
            NSString *value = [NSString stringWithFormat:@"user-%zu", i];
            BOOL ok = [db performTransactionWithOptions:nil deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
                if (![tx execute:@"INSERT INTO items(value) VALUES(?)" parameters:@[value] error:error]) return NO;
                DBKResult *r = [tx execute:@"SELECT value FROM items WHERE id=last_insert_rowid()" parameters:@[] error:error];
                return [[r.rows.firstObject valueForColumn:@"value"] isEqual:value];
            } error:NULL];
            if (!ok) @synchronized (failures) { [failures addObject:value]; }
        }
    });
    XCTAssertEqual(failures.count, 0u);
    XCTAssertEqual(CountItems(db), 400);
}

- (void)testDiskLockDeadlineAndReaders {
    NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    SQLiteConnection *a = [[SQLiteConnection alloc] initWithPath:file];
    SQLiteConnection *b = [[SQLiteConnection alloc] initWithPath:file];
    @try {
        XCTAssertNotNil([a execute:@"CREATE TABLE items (id INTEGER)" parameters:@[] error:NULL]);
        XCTAssertEqualObjects([[b execute:@"PRAGMA journal_mode" parameters:@[] error:NULL].rows.firstObject
                               stringForColumn:@"journal_mode"], @"wal");
        BOOL ok = [a performTransactionWithOptions:nil deadline:Deadline() block:^BOOL(id<DBKTransaction> tx, NSError **error) {
            [tx execute:@"INSERT INTO items VALUES(1)" parameters:@[] error:error];
            XCTAssertEqual(CountItems(b), 0);
            NSError *busy = nil;
            XCTAssertNil([b execute:@"INSERT INTO items VALUES(2)" parameters:@[]
                            deadline:[NSDate dateWithTimeIntervalSinceNow:0.05] error:&busy]);
            XCTAssertEqual(busy.code, SQLITE_INTERRUPT);
            return YES;
        } error:NULL];
        XCTAssertTrue(ok);
        XCTAssertEqual(CountItems(b), 1);
        XCTAssertNotNil([b execute:@"INSERT INTO items VALUES(2)" parameters:@[] error:NULL]);
        [a disconnect];
        XCTAssertEqual(CountItems(a), 2);
        SQLiteConnection *reader = [[SQLiteConnection alloc] initReadOnlyWithPath:file];
        XCTAssertEqual(CountItems(reader), 2);
        XCTAssertNil([reader execute:@"DELETE FROM items" parameters:@[] error:NULL]);
        [reader disconnect];
    } @finally {
        [a disconnect]; [b disconnect];
        [NSFileManager.defaultManager removeItemAtPath:file error:NULL];
    }
}

- (void)testMigrationBatchRollbackAndDrift {
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSFileManager *files = NSFileManager.defaultManager;
    [files createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    @try {
        SQLiteConnection *db = [[SQLiteConnection alloc] initWithPath:@":memory:"];
        DBKSQLMigrator *m = [[DBKSQLMigrator alloc] initWithDatabase:db migrationsPath:dir];
        NSString *first = [dir stringByAppendingPathComponent:@"001_create.sql"];
        NSString *second = [dir stringByAppendingPathComponent:@"002_add.sql"];
        [@"CREATE TABLE items(id); INSERT INTO items VALUES(1);" writeToFile:first atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [@"INSERT INTO missing VALUES(1)" writeToFile:second atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        XCTAssertFalse([m migrateWithError:NULL]);
        XCTAssertEqual(CountItems(db), -1);
        [@"INSERT INTO items VALUES(2)" writeToFile:second atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        XCTAssertEqual([m pendingMigrationsWithError:NULL].count, 2u);
        NSUInteger applied = 0;
        XCTAssertTrue([m migrateWithAppliedCount:&applied error:NULL]);
        XCTAssertEqual(applied, 2u);
        XCTAssertTrue([m migrateWithAppliedCount:&applied error:NULL]);
        XCTAssertEqual(applied, 0u);
        XCTAssertEqual(CountItems(db), 2);
        [@"SELECT 1" writeToFile:first atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSError *error = nil;
        XCTAssertFalse([m migrateWithError:&error]);
        XCTAssertEqual(error.code, DBKSQLMigratorErrorChangedAppliedMigration);
    } @finally {
        [files removeItemAtPath:dir error:NULL];
    }
}
@end
