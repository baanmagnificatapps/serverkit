#import "SQLiteConnection.h"
#include <sqlite3.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

NSString *const SQLiteConnectionErrorDomain = @"SQLiteKit.Connection";

static BOOL Fail(NSError **error, int code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:SQLiteConnectionErrorDomain code:code
                                         userInfo:@{NSLocalizedDescriptionKey: message}];
    return NO;
}

static BOOL Invalid(NSError **error, NSString *message) {
    return Fail(error, SQLITE_MISUSE, message);
}

static BOOL Timeout(NSError **error) {
    return Fail(error, SQLITE_INTERRUPT, @"SQLite deadline expired.");
}

static BOOL DatabaseError(sqlite3 *db, NSError **error) {
    int code = sqlite3_extended_errcode(db);
    return Fail(error, code, [NSString stringWithUTF8String:sqlite3_errmsg(db)] ?: @"SQLite error.");
}

static BOOL ValidString(NSString *value) {
    const char *bytes = value.UTF8String;
    return bytes && *bytes && strlen(bytes) == [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}

static int Expired(void *context) {
    return [NSDate timeIntervalSinceReferenceDate] >= *(NSTimeInterval *)context;
}

static int WaitForLock(void *context, int attempts) {
    if (Expired(context)) return 0;
    sqlite3_sleep(attempts < 10 ? attempts + 1 : 10);
    return !Expired(context);
}

// Let SQLite parse the statement. Keep transaction boundaries and connection
// settings under the driver's control, even for multi-statement migrations.
static int Authorize(void *context, int action, const char *name, const char *value,
                     const char *schema, const char *source) {
    switch (action) {
        case SQLITE_CREATE_TEMP_INDEX: case SQLITE_CREATE_TEMP_TABLE:
        case SQLITE_CREATE_TEMP_TRIGGER: case SQLITE_CREATE_TEMP_VIEW:
        case SQLITE_TRANSACTION: case SQLITE_SAVEPOINT:
        case SQLITE_ATTACH: case SQLITE_DETACH:
            return SQLITE_DENY;
        case SQLITE_PRAGMA:
            if (!sqlite3_stricmp(name, "table_info") || !sqlite3_stricmp(name, "table_xinfo") ||
                !sqlite3_stricmp(name, "foreign_key_list") || !sqlite3_stricmp(name, "index_list") ||
                !sqlite3_stricmp(name, "index_info")) return SQLITE_OK;
            if (!value && (!sqlite3_stricmp(name, "foreign_keys") || !sqlite3_stricmp(name, "journal_mode") ||
                           !sqlite3_stricmp(name, "user_version") || !sqlite3_stricmp(name, "integrity_check")))
                return SQLITE_OK;
            return SQLITE_DENY;
        default:
            return SQLITE_OK;
    }
}

static BOOL Bind(sqlite3_stmt *stmt, NSArray *parameters, NSError **error) {
    int count = sqlite3_bind_parameter_count(stmt);
    if (parameters.count != (NSUInteger)count) return Invalid(error, @"SQLite parameter count mismatch.");
    // SQLite numbers $name slots by first occurrence. Resolve $2, $1 by
    // number for DatabaseKit callers, including repeated placeholders.
    BOOL numbered = count && sqlite3_bind_parameter_name(stmt, 1) &&
                    sqlite3_bind_parameter_name(stmt, 1)[0] == '$';
    for (int i = 1; i <= count; i++) {
        const char *name = sqlite3_bind_parameter_name(stmt, i);
        int slot = i;
        if (numbered) {
            char key[32];
            snprintf(key, sizeof key, "$%d", i);
            slot = sqlite3_bind_parameter_index(stmt, key);
            if (!slot) return Invalid(error, @"Use consecutive $1, $2, ... parameters.");
        } else if (name && name[0] != '?') {
            return Invalid(error, @"Use ? or numbered $1 parameters, without mixing styles.");
        }
        id value = parameters[i - 1];
        int status;
        if (value == NSNull.null) {
            status = sqlite3_bind_null(stmt, slot);
        } else if ([value isKindOfClass:NSString.class]) {
            const char *text = [value UTF8String];
            if (!text) return Invalid(error, @"Invalid UTF-8 parameter.");
            status = sqlite3_bind_text64(stmt, slot, text, [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding],
                                         SQLITE_TRANSIENT, SQLITE_UTF8);
        } else if ([value isKindOfClass:NSData.class]) {
            NSData *data = value;
            status = sqlite3_bind_blob64(stmt, slot, data.bytes ?: "", data.length, SQLITE_TRANSIENT);
        } else if ([value isKindOfClass:NSNumber.class]) {
            char type = [value objCType][0];
            if (strchr("fd", type)) status = sqlite3_bind_double(stmt, slot, [value doubleValue]);
            else {
                if (strchr("QIL", type) && [value unsignedLongLongValue] > LLONG_MAX)
                    return Invalid(error, @"Integer outside SQLite's signed 64-bit range.");
                status = sqlite3_bind_int64(stmt, slot, [value longLongValue]);
            }
        } else return Invalid(error, @"Unsupported SQLite parameter type.");
        if (status != SQLITE_OK) return DatabaseError(sqlite3_db_handle(stmt), error);
    }
    return YES;
}

static id Column(sqlite3_stmt *stmt, int i) {
    switch (sqlite3_column_type(stmt, i)) {
        case SQLITE_INTEGER: return @(sqlite3_column_int64(stmt, i));
        case SQLITE_FLOAT: return @(sqlite3_column_double(stmt, i));
        case SQLITE_BLOB: {
            const void *bytes = sqlite3_column_blob(stmt, i);
            return [NSData dataWithBytes:bytes length:sqlite3_column_bytes(stmt, i)];
        }
        case SQLITE_TEXT: {
            const unsigned char *bytes = sqlite3_column_text(stmt, i);
            if (!bytes) return nil;
            return [[NSString alloc] initWithBytes:bytes length:sqlite3_column_bytes(stmt, i)
                                          encoding:NSUTF8StringEncoding];
        }
        default: return NSNull.null;
    }
}

// Preparing a tail of comments or whitespace produces no statement.
static BOOL OnlyCommentsRemain(sqlite3 *db, const char *tail) {
    if (!*tail) return YES;
    sqlite3_stmt *extra = NULL;
    int rc = sqlite3_prepare_v2(db, tail, -1, &extra, NULL);
    BOOL empty = rc == SQLITE_OK && !extra;
    sqlite3_finalize(extra);
    return empty;
}

static DBKResult *RunStatement(sqlite3_stmt *stmt, NSArray *parameters, NSError **error) {
    if (!Bind(stmt, parameters, error)) return nil;
    sqlite3 *db = sqlite3_db_handle(stmt);
    sqlite3_int64 before = sqlite3_total_changes64(db);
    NSMutableArray *rows = [NSMutableArray array];
    int rc;
    while ((rc = sqlite3_step(stmt)) == SQLITE_ROW) {
        NSMutableDictionary *values = [NSMutableDictionary dictionary];
        for (int i = 0; i < sqlite3_column_count(stmt); i++) {
            id value = Column(stmt, i);
            const char *key = sqlite3_column_name(stmt, i);
            if (!value || !key) {
                Fail(error, SQLITE_MISMATCH, @"Could not decode SQLite column.");
                return nil;
            }
            values[@(key)] = value;
        }
        [rows addObject:[[DBKRow alloc] initWithValues:values]];
    }
    if (rc != SQLITE_DONE) {
        DatabaseError(db, error);
        return nil;
    }
    NSInteger changed = sqlite3_total_changes64(db) == before ? 0 : sqlite3_changes64(db);
    return [[DBKResult alloc] initWithRows:rows rowsAffected:changed];
}

@interface SQLiteScope : NSObject <DBKSession, DBKTransaction>
@property (nonatomic, strong) SQLiteConnection *connection;
@property (nonatomic, strong) NSThread *thread;
@property (nonatomic, strong) NSDate *deadline;
@property (nonatomic) BOOL transaction;
@property (nonatomic) BOOL paused;
@property (nonatomic) BOOL failed;
@end

typedef BOOL (^ScopeBlock)(SQLiteScope *, NSError **);
typedef BOOL (^TransactionBlock)(id<DBKTransaction>, NSError **);

@interface SQLiteConnection ()
- (BOOL)inTransaction;
- (DBKResult *)query:(NSString *)sql parameters:(NSArray *)parameters script:(BOOL)script
            deadline:(NSDate *)deadline error:(NSError **)error;
- (BOOL)transaction:(DBKTransactionOptions *)options deadline:(NSDate *)deadline
          savepoint:(BOOL)savepoint block:(TransactionBlock)block error:(NSError **)error;
@end

@implementation SQLiteConnection {
    sqlite3 *_db;
    NSRecursiveLock *_lock;
    BOOL _active;
    BOOL _readOnly;
    NSTimeInterval _until;
}

+ (instancetype)connectionFromEnvironment {
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *path = [env[@"SERVERKIT_ENV"] isEqual:@"test"] ? @":memory:" : env[@"SERVERKIT_SQLITE_PATH"];
    return [[self alloc] initWithPath:path ?: @"Database/app.sqlite3"];
}

- (instancetype)init {
    return [self initWithPath:@":memory:"];
}

- (instancetype)initWithPath:(NSString *)path {
    if (!ValidString(path) || [path hasPrefix:@"file:"]) {
        [NSException raise:NSInvalidArgumentException format:@"Expected a SQLite file path or :memory:."];
    }
    if ((self = [super init])) {
        _path = [path copy];
        _lock = [NSRecursiveLock new];
    }
    return self;
}

- (instancetype)initReadOnlyWithPath:(NSString *)path {
    if ((self = [self initWithPath:path])) _readOnly = YES;
    return self;
}

- (void)dealloc {
    if (_db) sqlite3_close_v2(_db);
}

- (BOOL)inTransaction {
    return _db && !sqlite3_get_autocommit(_db);
}

- (void)disconnect {
    [_lock lock];
    if (!_active && _db) {
        sqlite3_close_v2(_db);
        _db = NULL;
    }
    [_lock unlock];
}

- (BOOL)control:(const char *)sql error:(NSError **)error {
    if (sqlite3_exec(_db, sql, NULL, NULL, NULL) == SQLITE_OK) return YES;
    return Expired(&_until) ? Timeout(error) : DatabaseError(_db, error);
}

- (BOOL)enableWAL:(NSError **)error {
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, "PRAGMA journal_mode=WAL", -1, &stmt, NULL) != SQLITE_OK)
        return DatabaseError(_db, error);
    @try {
        if (sqlite3_step(stmt) != SQLITE_ROW)
            return Expired(&_until) ? Timeout(error) : DatabaseError(_db, error);
        const unsigned char *mode = sqlite3_column_text(stmt, 0);
        if (!mode || sqlite3_stricmp((const char *)mode, "wal"))
            return Fail(error, SQLITE_ERROR, @"SQLite could not enable WAL for this database.");
        return YES;
    } @finally {
        sqlite3_finalize(stmt);
    }
}

- (BOOL)open:(NSError **)error {
    if (_db) return YES;
    int flags = _readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE;
    // macOS aliases /tmp and /var. Resolve parent directories but never
    // follow a symlink at the database file itself.
    NSString *parent = _path.stringByDeletingLastPathComponent;
    NSString *file = _path;
    if (parent.length) {
        char directory[PATH_MAX];
        if (!realpath(parent.fileSystemRepresentation, directory))
            return Fail(error, SQLITE_CANTOPEN, @"Cannot resolve SQLite database directory.");
        file = [@(directory) stringByAppendingPathComponent:_path.lastPathComponent];
    }
    int rc = sqlite3_open_v2(file.UTF8String, &_db, flags | SQLITE_OPEN_NOFOLLOW, NULL);
    if (rc != SQLITE_OK) {
        if (_db) DatabaseError(_db, error);
        else Fail(error, rc, @"Could not open SQLite database.");
    } else {
        sqlite3_busy_handler(_db, WaitForLock, &_until);
        sqlite3_progress_handler(_db, 1000, Expired, &_until);
        sqlite3_db_config(_db, SQLITE_DBCONFIG_DEFENSIVE, 1, NULL);
        sqlite3_db_config(_db, SQLITE_DBCONFIG_TRUSTED_SCHEMA, 0, NULL);
        if ([self control:"PRAGMA foreign_keys=ON" error:error] &&
            (_readOnly || [_path isEqual:@":memory:"] || [self enableWAL:error])) return YES;
    }
    sqlite3_close_v2(_db);
    _db = NULL;
    return NO;
}

- (BOOL)withConnection:(NSDate *)deadline block:(BOOL (^)(NSError **))block error:(NSError **)error {
    if (!deadline || deadline.timeIntervalSinceNow <= 0 || ![_lock lockBeforeDate:deadline]) return Timeout(error);
    if (_active) {
        [_lock unlock];
        return Invalid(error, @"Use the session or transaction handle inside its block.");
    }
    _active = YES;
    @try {
        _until = deadline.timeIntervalSinceReferenceDate;
        if (Expired(&_until)) return Timeout(error);
        if (![self open:error]) return NO;
        sqlite3_set_last_insert_rowid(_db, 0);
        return block(error);
    } @finally {
        if ([self inTransaction]) {
            // If even the rollback failed, discard the handle before reuse.
            sqlite3_close_v2(_db);
            _db = NULL;
        }
        _active = NO;
        [_lock unlock];
    }
}

- (BOOL)connectWithError:(NSError **)error {
    return [self withConnection:[NSDate dateWithTimeIntervalSinceNow:5] block:^BOOL(NSError **unused) {
        return YES;
    } error:error];
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:[NSDate dateWithTimeIntervalSinceNow:5] error:error];
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters deadline:(NSDate *)deadline error:(NSError **)error {
    __block DBKResult *result = nil;
    [self withConnection:deadline block:^BOOL(NSError **failure) {
        result = [self query:sql parameters:parameters script:NO deadline:deadline error:failure];
        return result != nil;
    } error:error];
    return result;
}

- (DBKResult *)query:(NSString *)sql parameters:(NSArray *)parameters script:(BOOL)script
            deadline:(NSDate *)deadline error:(NSError **)error {
    if (!ValidString(sql)) {
        Invalid(error, @"Expected nonempty SQL without NUL bytes.");
        return nil;
    }
    NSTimeInterval saved = _until;
    _until = MIN(saved, deadline.timeIntervalSinceReferenceDate);
    sqlite3_set_authorizer(_db, Authorize, NULL);
    @try {
        DBKResult *result = nil;
        const char *cursor = sql.UTF8String;
        while (*cursor) {
            if (Expired(&_until)) {
                Timeout(error);
                return nil;
            }
            sqlite3_stmt *stmt = NULL;
            if (sqlite3_prepare_v2(_db, cursor, -1, &stmt, &cursor) != SQLITE_OK) {
                DatabaseError(_db, error);
                return nil;
            }
            if (!stmt) continue;
            @try {
                // Reject extra commands before the first statement has any effect.
                if (!script && !OnlyCommentsRemain(_db, cursor)) {
                    Invalid(error, @"Expected a single SQLite statement.");
                    return nil;
                }
                result = RunStatement(stmt, parameters, error);
                if (!result) {
                    if (Expired(&_until)) Timeout(error);
                    return nil;
                }
            } @finally {
                sqlite3_finalize(stmt);
            }
        }
        if (!result) Invalid(error, @"Expected a SQLite statement.");
        return result;
    } @finally {
        sqlite3_set_authorizer(_db, NULL, NULL);
        _until = saved;
    }
}

- (BOOL)invoke:(ScopeBlock)block transaction:(BOOL)transaction deadline:(NSDate *)deadline error:(NSError **)error {
    SQLiteScope *handle = [SQLiteScope new];
    handle.connection = self;
    handle.thread = NSThread.currentThread;
    handle.deadline = deadline;
    handle.transaction = transaction;
    @try {
        BOOL ok = block(handle, error);
        if (!ok) return NO;
        if (handle.failed) return Fail(error, SQLITE_ABORT, @"A statement in the transaction failed.");
        if (!deadline || deadline.timeIntervalSinceNow <= 0) return Timeout(error);
        return YES;
    } @finally {
        handle.connection = nil;
    }
}

- (BOOL)performWithSessionDeadline:(NSDate *)deadline block:(BOOL (^)(id<DBKSession>, NSError **))block
                            error:(NSError **)error {
    return [self withConnection:deadline block:^BOOL(NSError **failure) {
        return [self invoke:^BOOL(SQLiteScope *handle, NSError **inner) {
            return block(handle, inner);
        } transaction:NO deadline:deadline error:failure];
    } error:error];
}

- (BOOL)performTransactionWithOptions:(DBKTransactionOptions *)options deadline:(NSDate *)deadline
                                block:(TransactionBlock)block error:(NSError **)error {
    return [self withConnection:deadline block:^BOOL(NSError **failure) {
        return [self transaction:options deadline:deadline savepoint:NO block:block error:failure];
    } error:error];
}

- (BOOL)transaction:(DBKTransactionOptions *)options deadline:(NSDate *)deadline
          savepoint:(BOOL)savepoint block:(TransactionBlock)block error:(NSError **)error {
    if (options.localSettings.count || options.maximumAttempts > 1 || options.isReadOnly ||
        (options && options.isolationLevel != DBKIsolationLevelReadCommitted &&
         options.isolationLevel != DBKIsolationLevelSerializable)) {
        return Invalid(error, @"SQLite supports default or serializable transactions without local settings or retries.");
    }
    if (!deadline || deadline.timeIntervalSinceNow <= 0) return Timeout(error);
    NSTimeInterval saved = _until;
    _until = MIN(saved, deadline.timeIntervalSinceReferenceDate);
    BOOL started = NO, committed = NO;
    @try {
        started = [self control:savepoint ? "SAVEPOINT sk_nested" : "BEGIN IMMEDIATE" error:error];
        if (!started) return NO;
        if (![self invoke:^BOOL(SQLiteScope *handle, NSError **inner) {
            return block(handle, inner);
        } transaction:YES deadline:deadline error:error]) return NO;
        committed = [self control:savepoint ? "RELEASE sk_nested" : "COMMIT" error:error];
        return committed;
    } @finally {
        if (started && !committed && !sqlite3_get_autocommit(_db)) {
            // Cleanup must still run when the original deadline has expired.
            _until = [NSDate timeIntervalSinceReferenceDate] + 1;
            if (!savepoint || ![self control:"ROLLBACK TO sk_nested; RELEASE sk_nested" error:NULL]) {
                [self control:"ROLLBACK" error:NULL];
            }
        }
        _until = saved;
    }
}

+ (NSString *)migrationSetupSQL {
    return @"CREATE TABLE IF NOT EXISTS main.serverkit_schema_migrations ("
            "version TEXT NOT NULL PRIMARY KEY, filename TEXT NOT NULL, checksum TEXT NOT NULL,"
            "applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP)";
}
+ (NSString *)migrationReadSQL {
    return @"SELECT version, checksum FROM main.serverkit_schema_migrations";
}
+ (NSString *)migrationInsertSQL {
    return @"INSERT INTO main.serverkit_schema_migrations (version, filename, checksum) VALUES (?, ?, ?)";
}

- (BOOL)performMigrationBatch:(BOOL (^)(id<DBKDatabase>, NSError **))block error:(NSError **)error {
    return [self performTransactionWithOptions:nil deadline:[NSDate dateWithTimeIntervalSinceNow:60]
        block:^BOOL(id<DBKTransaction> tx, NSError **inner) {
            return block(tx, inner);
        } error:error];
}
@end

@implementation SQLiteScope

- (NSUInteger)attempt { return 1; }

- (BOOL)usable:(NSError **)error {
    if (_thread != NSThread.currentThread || !_connection || _paused || _failed ||
        _transaction != [_connection inTransaction])
        return Invalid(error, @"SQLite handle is inactive or belongs to another thread.");
    return YES;
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:_deadline error:error];
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters deadline:(NSDate *)deadline error:(NSError **)error {
    if (![self usable:error]) return nil;
    DBKResult *result = [_connection query:sql parameters:parameters script:NO deadline:deadline error:error];
    if (!result && _transaction) _failed = YES;
    return result;
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    if (![self usable:error]) return nil;
    DBKResult *result = [_connection query:sql parameters:@[] script:YES deadline:_deadline error:error];
    if (!result && _transaction) _failed = YES;
    return result;
}

- (BOOL)performSavepoint:(TransactionBlock)block error:(NSError **)error {
    if (![self usable:error]) return NO;
    if (!_transaction) return Invalid(error, @"A savepoint requires a transaction.");
    _paused = YES;
    @try {
        return [_connection transaction:nil deadline:_deadline savepoint:YES block:block error:error];
    } @finally {
        _paused = NO;
    }
}

- (BOOL)performTransactionWithOptions:(DBKTransactionOptions *)options deadline:(NSDate *)deadline
                                block:(TransactionBlock)block error:(NSError **)error {
    if (![self usable:error]) return NO;
    if (_transaction) return Invalid(error, @"Use a savepoint within a transaction.");
    _paused = YES;
    @try {
        return [_connection transaction:options deadline:[_deadline earlierDate:deadline]
                               savepoint:NO block:block error:error];
    } @finally {
        _paused = NO;
    }
}
@end
