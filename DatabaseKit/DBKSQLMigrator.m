#import "DBKSQLMigrator.h"

#ifdef __APPLE__
#import <CommonCrypto/CommonDigest.h>
#else
#include <openssl/sha.h>
#endif

#import "DBKResult.h"
#import "DBKRow.h"

NSString * const DBKSQLMigratorErrorDomain = @"DatabaseKit.SQLMigrator";
const long long DBKSQLMigratorDefaultLockIdentifier = 0x534B4D4947524154LL;

static NSError *DBKSQLMigratorError(DBKSQLMigratorErrorCode code, NSString *message) {
    return [NSError errorWithDomain:DBKSQLMigratorErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Migration error." }];
}

static NSError *DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorCode code,
                                              NSString *message,
                                              NSError *underlyingError) {
    NSMutableDictionary *userInfo = [@{ NSLocalizedDescriptionKey: message ?: @"Migration error." } mutableCopy];
    if (underlyingError != nil) {
        userInfo[NSUnderlyingErrorKey] = underlyingError;
    }
    return [NSError errorWithDomain:DBKSQLMigratorErrorDomain code:code userInfo:userInfo];
}

static NSString *DBKTrim(NSString *string) {
    return [string stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *DBKResolvedPath(NSString *path) {
    return [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
}

static NSString *DBKSHA256Hex(NSString *string) {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    unsigned char digest[32];
#ifdef __APPLE__
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
#else
    if (!SHA256(data.bytes, data.length, digest)) {
        [NSException raise:NSInternalInconsistencyException format:@"Cannot compute migration checksum."];
    }
#endif

    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (NSUInteger index = 0; index < sizeof(digest); index += 1) {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

static NSString *DBKMigrationVersionFromFilename(NSString *filename, NSError **error) {
    NSString *base = [filename stringByDeletingPathExtension];
    NSRange separator = [base rangeOfString:@"_"];
    NSString *version = separator.location == NSNotFound ? base : [base substringToIndex:separator.location];
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    if (version.length == 0 || [version rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
        if (error != NULL) {
            *error = DBKSQLMigratorError(DBKSQLMigratorErrorInvalidMigrationFilename,
                                         [NSString stringWithFormat:@"Migration filename '%@' must start with a numeric version.",
                                          filename]);
        }
        return nil;
    }
    return version;
}

@implementation DBKSQLMigration

- (instancetype)initWithVersion:(NSString *)version
                       filename:(NSString *)filename
                           path:(NSString *)path
                       checksum:(NSString *)checksum
                            sql:(NSString *)sql {
    if (version.length == 0 || filename.length == 0 || path.length == 0 ||
        checksum.length == 0 || sql.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"SQL migrations require version, filename, path, checksum, and SQL."];
    }

    self = [super init];
    if (self) {
        _version = [version copy];
        _filename = [filename copy];
        _path = [path copy];
        _checksum = [checksum copy];
        _sql = [sql copy];
    }
    return self;
}

@end

@implementation DBKSQLMigrator {
    Class<DBKMigrationStorage> _storage;
    BOOL _insideBatch;
}

- (instancetype)initWithDatabase:(id<DBKDatabase>)database
                  migrationsPath:(NSString *)migrationsPath {
    if (database == nil || migrationsPath.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"SQL migrator requires a database and migrations path."];
    }

    self = [super init];
    if (self) {
        _database = database;
        if ([database conformsToProtocol:@protocol(DBKMigrationStorage)]) {
            _storage = (Class<DBKMigrationStorage>)[database class];
        }
        _migrationsPath = [migrationsPath copy];
    }
    return self;
}

- (NSArray<DBKSQLMigration *> *)loadMigrationsWithError:(NSError **)error {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if (![fileManager fileExistsAtPath:self.migrationsPath isDirectory:&isDirectory] || !isDirectory) {
        if (error != NULL) {
            *error = DBKSQLMigratorError(DBKSQLMigratorErrorInvalidMigrationsPath,
                                         [NSString stringWithFormat:@"Migrations path does not exist or is not a directory: %@",
                                          self.migrationsPath]);
        }
        return nil;
    }

    NSError *listError = nil;
    NSArray<NSString *> *filenames = [fileManager contentsOfDirectoryAtPath:self.migrationsPath
                                                                      error:&listError];
    if (filenames == nil) {
        if (error != NULL) {
            *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorInvalidMigrationsPath,
                                                  @"Could not read migrations directory.",
                                                  listError);
        }
        return nil;
    }

    NSMutableArray<DBKSQLMigration *> *migrations = [NSMutableArray array];
    NSMutableSet<NSString *> *seenVersions = [NSMutableSet set];
    NSArray<NSString *> *sortedFilenames = [filenames sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *filename in sortedFilenames) {
        if ([filename hasPrefix:@"."] || ![[filename pathExtension] isEqualToString:@"sql"]) {
            continue;
        }

        NSError *versionError = nil;
        NSString *version = DBKMigrationVersionFromFilename(filename, &versionError);
        if (version == nil) {
            if (error != NULL) {
                *error = versionError;
            }
            return nil;
        }
        if ([seenVersions containsObject:version]) {
            if (error != NULL) {
                *error = DBKSQLMigratorError(DBKSQLMigratorErrorDuplicateMigrationVersion,
                                             [NSString stringWithFormat:@"More than one migration uses version %@.",
                                              version]);
            }
            return nil;
        }
        [seenVersions addObject:version];

        NSString *path = [self.migrationsPath stringByAppendingPathComponent:filename];
        NSString *resolvedRoot = DBKResolvedPath(self.migrationsPath);
        NSString *resolvedPath = DBKResolvedPath(path);
        if (![resolvedPath hasPrefix:[resolvedRoot stringByAppendingString:@"/"]]) {
            if (error != NULL) {
                *error = DBKSQLMigratorError(DBKSQLMigratorErrorInvalidMigrationFile,
                                             [NSString stringWithFormat:@"Migration path escapes migrations directory: %@",
                                              filename]);
            }
            return nil;
        }

        NSError *attributesError = nil;
        NSDictionary<NSFileAttributeKey, id> *attributes =
            [fileManager attributesOfItemAtPath:path error:&attributesError];
        if (attributes == nil || ![attributes[NSFileType] isEqualToString:NSFileTypeRegular]) {
            if (error != NULL) {
                *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorInvalidMigrationFile,
                                                      [NSString stringWithFormat:@"Migration file is not a regular file: %@",
                                                       filename],
                                                      attributesError);
            }
            return nil;
        }

        NSError *readError = nil;
        NSString *sql = [NSString stringWithContentsOfFile:path
                                                  encoding:NSUTF8StringEncoding
                                                     error:&readError];
        if (sql == nil || DBKTrim(sql).length == 0) {
            if (error != NULL) {
                *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorInvalidMigrationFile,
                                                      [NSString stringWithFormat:@"Could not read migration file or file is empty: %@",
                                                       filename],
                                                      readError);
            }
            return nil;
        }

        DBKSQLMigration *migration =
            [[DBKSQLMigration alloc] initWithVersion:version
                                           filename:filename
                                               path:path
                                           checksum:DBKSHA256Hex(sql)
                                                sql:sql];
        [migrations addObject:migration];
    }
    return migrations;
}

- (NSArray<DBKSQLMigration *> *)pendingMigrationsWithError:(NSError **)error {
    NSArray<DBKSQLMigration *> *migrations = [self loadMigrationsWithError:error];
    if (migrations == nil) {
        return nil;
    }
    if (![self ensureSchemaMigrationsTableWithError:error]) {
        return nil;
    }

    NSDictionary<NSString *, NSString *> *applied = [self appliedMigrationChecksumsWithError:error];
    if (applied == nil) {
        return nil;
    }

    NSMutableArray<DBKSQLMigration *> *pending = [NSMutableArray array];
    for (DBKSQLMigration *migration in migrations) {
        NSString *appliedChecksum = applied[migration.version];
        if (appliedChecksum == nil) {
            [pending addObject:migration];
            continue;
        }
        if (![appliedChecksum isEqualToString:migration.checksum]) {
            if (error != NULL) {
                *error = DBKSQLMigratorError(DBKSQLMigratorErrorChangedAppliedMigration,
                                             [NSString stringWithFormat:@"Applied migration %@ has changed since it was run.",
                                              migration.version]);
            }
            return nil;
        }
    }
    return pending;
}

- (BOOL)migrateWithError:(NSError **)error {
    return [self migrateWithAppliedCount:NULL error:error];
}

- (BOOL)migrateWithAppliedCount:(NSUInteger *)appliedCount
                          error:(NSError **)error {
    if ([self.database respondsToSelector:@selector(performMigrationBatch:error:)]) {
        id<DBKMigrationStorage> driver = (id<DBKMigrationStorage>)self.database;
        __block NSUInteger count = 0;
        BOOL ok = [driver performMigrationBatch:^BOOL(id<DBKDatabase> handle, NSError **failure) {
            DBKSQLMigrator *batch = [[DBKSQLMigrator alloc] initWithDatabase:handle migrationsPath:self.migrationsPath];
            batch->_storage = self->_storage;
            batch->_insideBatch = YES;
            return [batch migrateWithoutLockWithAppliedCount:&count error:failure];
        } error:error];
        if (ok && appliedCount) *appliedCount = count;
        return ok;
    }

    BOOL lockAcquired = NO;
    if (![self tryAcquireMigrationLock:&lockAcquired error:error]) {
        return NO;
    }

    NSError *migrationError = nil;
    BOOL succeeded = NO;
    NSUInteger count = 0;
    @try {
        succeeded = [self migrateWithoutLockWithAppliedCount:&count error:&migrationError];
    } @finally {
        if (lockAcquired) {
            NSError *releaseError = nil;
            if (![self releaseMigrationLockWithError:&releaseError] && succeeded) {
                migrationError = releaseError;
                succeeded = NO;
            }
        }
    }

    if (!succeeded) {
        if (error != NULL) {
            *error = migrationError;
        }
        return NO;
    }

    if (appliedCount != NULL) {
        *appliedCount = count;
    }
    return YES;
}

- (BOOL)migrateWithoutLockWithAppliedCount:(NSUInteger *)appliedCount
                                     error:(NSError **)error {
    NSArray<DBKSQLMigration *> *pending = [self pendingMigrationsWithError:error];
    if (pending == nil) {
        return NO;
    }

    NSUInteger count = 0;
    for (DBKSQLMigration *migration in pending) {
        if (![self applyMigration:migration error:error]) {
            return NO;
        }
        count += 1;
    }

    if (appliedCount != NULL) {
        *appliedCount = count;
    }
    return YES;
}

- (BOOL)tryAcquireMigrationLock:(BOOL *)lockAcquired error:(NSError **)error {
    if (lockAcquired != NULL) {
        *lockAcquired = NO;
    }
    if (![self.database conformsToProtocol:@protocol(DBKMigrationLocking)]) {
        return YES;
    }

    NSError *lockError = nil;
    id<DBKMigrationLocking> lockingDatabase = (id<DBKMigrationLocking>)self.database;
    BOOL acquired = [lockingDatabase tryAcquireMigrationLockWithIdentifier:DBKSQLMigratorDefaultLockIdentifier
                                                                     error:&lockError];
    if (!acquired) {
        if (error != NULL) {
            if (lockError != nil) {
                *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorMigrationLockFailed,
                                                      @"Could not acquire ServerKit migration lock.",
                                                      lockError);
            } else {
                *error = DBKSQLMigratorError(DBKSQLMigratorErrorMigrationLockUnavailable,
                                             @"Another ServerKit migration is already running.");
            }
        }
        return NO;
    }

    if (lockAcquired != NULL) {
        *lockAcquired = YES;
    }
    return YES;
}

- (BOOL)releaseMigrationLockWithError:(NSError **)error {
    if (![self.database conformsToProtocol:@protocol(DBKMigrationLocking)]) {
        return YES;
    }

    NSError *releaseError = nil;
    id<DBKMigrationLocking> lockingDatabase = (id<DBKMigrationLocking>)self.database;
    if (![lockingDatabase releaseMigrationLockWithIdentifier:DBKSQLMigratorDefaultLockIdentifier
                                                       error:&releaseError]) {
        if (error != NULL) {
            *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorMigrationLockFailed,
                                                  @"Could not release ServerKit migration lock.",
                                                  releaseError);
        }
        return NO;
    }
    return YES;
}

- (BOOL)ensureSchemaMigrationsTableWithError:(NSError **)error {
    if (!_storage) {
        if (error) *error = DBKSQLMigratorError(DBKSQLMigratorErrorMigrationFailed,
                                                @"This database does not provide migration storage.");
        return NO;
    }
    NSString *sql = [_storage migrationSetupSQL];
    if ([self.database conformsToProtocol:@protocol(DBKScriptExecuting)]) {
        id<DBKScriptExecuting> scriptDatabase = (id<DBKScriptExecuting>)self.database;
        return [scriptDatabase executeScript:sql error:error] != nil;
    }
    return [self.database execute:sql parameters:@[] error:error] != nil;
}

- (NSDictionary<NSString *, NSString *> *)appliedMigrationChecksumsWithError:(NSError **)error {
    DBKResult *result = [self.database execute:[_storage migrationReadSQL]
                                    parameters:@[]
                                         error:error];
    if (result == nil) {
        return nil;
    }

    NSMutableDictionary<NSString *, NSString *> *checksums = [NSMutableDictionary dictionary];
    for (DBKRow *row in result.rows) {
        NSString *version = [row stringForColumn:@"version"];
        NSString *checksum = [row stringForColumn:@"checksum"];
        if (version.length > 0 && checksum.length > 0) {
            checksums[version] = checksum;
        }
    }
    return checksums;
}

- (BOOL)applyMigration:(DBKSQLMigration *)migration error:(NSError **)error {
    NSError *transactionError = nil;
    if (!_insideBatch && [self.database execute:@"BEGIN" parameters:@[] error:&transactionError] == nil) {
        if (error != NULL) {
            *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorMigrationFailed,
                                                  [NSString stringWithFormat:@"Could not start transaction for migration %@.",
                                                   migration.version],
                                                  transactionError);
        }
        return NO;
    }

    NSError *scriptError = nil;
    BOOL scriptSucceeded = NO;
    if ([self.database conformsToProtocol:@protocol(DBKScriptExecuting)]) {
        id<DBKScriptExecuting> scriptDatabase = (id<DBKScriptExecuting>)self.database;
        scriptSucceeded = [scriptDatabase executeScript:migration.sql error:&scriptError] != nil;
    } else {
        scriptSucceeded = [self.database execute:migration.sql parameters:@[] error:&scriptError] != nil;
    }

    if (!scriptSucceeded) {
        if (!_insideBatch) [self.database execute:@"ROLLBACK" parameters:@[] error:NULL];
        if (error != NULL) {
            *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorMigrationFailed,
                                                  [NSString stringWithFormat:@"Migration %@ failed.",
                                                   migration.version],
                                                  scriptError);
        }
        return NO;
    }

    NSError *insertError = nil;
    DBKResult *insertResult =
        [self.database execute:[_storage migrationInsertSQL]
                    parameters:@[ migration.version, migration.filename, migration.checksum ]
                         error:&insertError];
    if (insertResult == nil) {
        if (!_insideBatch) [self.database execute:@"ROLLBACK" parameters:@[] error:NULL];
        if (error != NULL) {
            *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorMigrationFailed,
                                                  [NSString stringWithFormat:@"Could not record migration %@.",
                                                   migration.version],
                                                  insertError);
        }
        return NO;
    }

    NSError *commitError = nil;
    if (!_insideBatch && [self.database execute:@"COMMIT" parameters:@[] error:&commitError] == nil) {
        [self.database execute:@"ROLLBACK" parameters:@[] error:NULL];
        if (error != NULL) {
            *error = DBKSQLMigratorUnderlyingError(DBKSQLMigratorErrorMigrationFailed,
                                                  [NSString stringWithFormat:@"Could not commit migration %@.",
                                                   migration.version],
                                                  commitError);
        }
        return NO;
    }
    return YES;
}

@end
