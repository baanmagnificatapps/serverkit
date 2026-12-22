#import <Foundation/Foundation.h>

#import <DatabaseKit/DBKDatabase.h>

@class DBKResult;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const DBKSQLMigratorErrorDomain;
FOUNDATION_EXPORT const long long DBKSQLMigratorDefaultLockIdentifier;

typedef NS_ENUM(NSInteger, DBKSQLMigratorErrorCode) {
    DBKSQLMigratorErrorInvalidMigrationsPath = 1,
    DBKSQLMigratorErrorInvalidMigrationFilename = 2,
    DBKSQLMigratorErrorDuplicateMigrationVersion = 3,
    DBKSQLMigratorErrorInvalidMigrationFile = 4,
    DBKSQLMigratorErrorChangedAppliedMigration = 5,
    DBKSQLMigratorErrorMigrationFailed = 6,
    DBKSQLMigratorErrorMigrationLockUnavailable = 7,
    DBKSQLMigratorErrorMigrationLockFailed = 8
};

/// Optional database capability for trusted SQL migration files.
///
/// Parameterized execution remains the right API for application queries that
/// include user input. Migration files are developer-authored SQL scripts, so a
/// database can expose this narrower API to run multi-statement files.
@protocol DBKScriptExecuting <NSObject>

- (nullable DBKResult *)executeScript:(NSString *)sql error:(NSError **)error;

@end

/// Optional database capability for serializing migration runs.
///
/// Drivers should return NO without setting error when the lock is held by
/// another connection. Query/connection failures should return NO and set error.
@protocol DBKMigrationLocking <NSObject>

- (BOOL)tryAcquireMigrationLockWithIdentifier:(long long)identifier
                                        error:(NSError **)error;
- (BOOL)releaseMigrationLockWithIdentifier:(long long)identifier
                                     error:(NSError **)error;

@end

/// The driver owns the migration ledger dialect. The read query returns
/// version and checksum. The insert binds version, filename and checksum.
@protocol DBKMigrationStorage <NSObject>
+ (NSString *)migrationSetupSQL;
+ (NSString *)migrationReadSQL;
+ (NSString *)migrationInsertSQL;

@optional
/// For drivers whose write transaction also serializes migration runs.
/// Begin before inspecting the ledger and commit only if the block succeeds.
- (BOOL)performMigrationBatch:(BOOL (^)(id<DBKDatabase> database, NSError **error))block
                         error:(NSError **)error;
@end

@interface DBKSQLMigration : NSObject

@property (nonatomic, copy, readonly) NSString *version;
@property (nonatomic, copy, readonly) NSString *filename;
@property (nonatomic, copy, readonly) NSString *path;
@property (nonatomic, copy, readonly) NSString *checksum;
@property (nonatomic, copy, readonly) NSString *sql;

- (instancetype)initWithVersion:(NSString *)version
                       filename:(NSString *)filename
                           path:(NSString *)path
                       checksum:(NSString *)checksum
                            sql:(NSString *)sql;

@end

/// Applies raw `.sql` migration files and tracks completed versions.
@interface DBKSQLMigrator : NSObject

@property (nonatomic, strong, readonly) id<DBKDatabase> database;
@property (nonatomic, copy, readonly) NSString *migrationsPath;

- (instancetype)initWithDatabase:(id<DBKDatabase>)database
                  migrationsPath:(NSString *)migrationsPath;

- (nullable NSArray<DBKSQLMigration *> *)loadMigrationsWithError:(NSError **)error;
- (nullable NSArray<DBKSQLMigration *> *)pendingMigrationsWithError:(NSError **)error;
- (BOOL)migrateWithError:(NSError **)error;
- (BOOL)migrateWithAppliedCount:(nullable NSUInteger *)appliedCount
                          error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
