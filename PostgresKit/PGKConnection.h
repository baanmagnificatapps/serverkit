#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const PGKConnectionErrorDomain;

typedef NS_ENUM(NSInteger, PGKConnectionErrorCode) {
    PGKConnectionErrorLibPQUnavailable = 1,
    PGKConnectionErrorMissingLibPQSymbol = 2,
    PGKConnectionErrorConnectionFailed = 3,
    PGKConnectionErrorQueryFailed = 4,
    PGKConnectionErrorPoolExhausted = 5,
    PGKConnectionErrorPoolStateInvalid = 6,
    PGKConnectionErrorInvalidInput = 7,
    PGKConnectionErrorInsecureConfiguration = 8,
    PGKConnectionErrorQueryCancelled = 9,
    /// A statement failed or the block returned NO; the transaction was rolled back.
    PGKConnectionErrorTransactionAborted = 10,
    /// The connection failed while COMMIT was in flight, so the transaction may or
    /// may not have committed. Never retried automatically.
    PGKConnectionErrorCommitOutcomeUnknown = 11,
    /// Transaction-control SQL inside a transaction block, a handle used after its
    /// block returned, or a nested call that would need a second connection.
    PGKConnectionErrorTransactionMisuse = 12
};

/// PostgreSQL error fields, present on errors reported by the server.
FOUNDATION_EXPORT NSErrorUserInfoKey const PGKSQLStateErrorKey;
FOUNDATION_EXPORT NSErrorUserInfoKey const PGKConstraintNameErrorKey;
FOUNDATION_EXPORT NSErrorUserInfoKey const PGKSchemaNameErrorKey;
FOUNDATION_EXPORT NSErrorUserInfoKey const PGKTableNameErrorKey;
FOUNDATION_EXPORT NSErrorUserInfoKey const PGKColumnNameErrorKey;

/// The SQLSTATE of the error or the first underlying error that has one.
FOUNDATION_EXPORT NSString * _Nullable PGKErrorSQLState(NSError * _Nullable error);
/// YES for serialization failures (40001) and deadlocks (40P01).
FOUNDATION_EXPORT BOOL PGKErrorIsSerializationFailure(NSError * _Nullable error);
/// YES for unique violations (23505). When `constraintName` is non-nil, the
/// violated constraint must also match.
FOUNDATION_EXPORT BOOL PGKErrorIsUniqueViolation(NSError * _Nullable error,
                                                 NSString * _Nullable constraintName);
/// PostgreSQL's DETAIL text. It can contain row values, so it is kept out of the
/// error's description and should not be logged in production.
FOUNDATION_EXPORT NSString * _Nullable PGKErrorDiagnosticDetail(NSError * _Nullable error);

/// PostgreSQL database connection backed by runtime-loaded libpq.
///
/// This first version is a single serialized connection. It is safe to share
/// across request threads, but concurrent queries wait on an internal lock.
/// A transaction or session holds that lock until its block returns.
@interface PGKConnection : NSObject <DBKDatabase, DBKDeadlineDatabase, DBKScriptExecuting, DBKMigrationLocking, DBKMigrationStorage, DBKTransactionalDatabase>

@property (nonatomic, copy, readonly) NSString *connectionString;
/// Schema used for unqualified application objects. Defaults to `public`.
/// PostgreSQL implicitly searches `pg_catalog` before this schema.
@property (nonatomic, copy, readonly) NSString *applicationSchema;
@property (nonatomic, assign, readonly, getter=isHealthy) BOOL healthy;

/// Remote TCP connections require `sslmode=verify-full` by default. Unix-socket
/// and loopback connections are permitted for local development/test.
@property (nonatomic, assign) BOOL allowsInsecureRemoteConnections;

/// Applied when the connection string has no `connect_timeout`. Defaults to 5 seconds.
@property (nonatomic, assign) NSTimeInterval connectTimeout;

/// Per-session PostgreSQL timeouts, in seconds.
@property (nonatomic, assign) NSTimeInterval statementTimeout;
@property (nonatomic, assign) NSTimeInterval lockTimeout;
@property (nonatomic, assign) NSTimeInterval idleInTransactionSessionTimeout;

- (instancetype)initWithConnectionString:(NSString *)connectionString;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                        applicationSchema:(NSString *)applicationSchema;

- (BOOL)connectWithError:(NSError **)error;
- (nullable DBKResult *)execute:(NSString *)sql
                     parameters:(NSArray *)parameters
                       deadline:(NSDate *)deadline
                          error:(NSError **)error;
- (BOOL)resetSessionWithError:(NSError **)error;
- (void)disconnect;

/// Time kept free for COMMIT at the end of a transaction's deadline. Statements
/// inside the transaction must finish before `deadline - commitReserve`.
/// Defaults to 0.25 seconds.
@property (nonatomic, assign) NSTimeInterval commitReserve;

- (BOOL)performTransactionWithOptions:(nullable DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction> transaction, NSError **error))block
                                error:(NSError **)error;
- (BOOL)performWithSessionDeadline:(NSDate *)deadline
                             block:(BOOL (^)(id<DBKSession> session, NSError **error))block
                             error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
