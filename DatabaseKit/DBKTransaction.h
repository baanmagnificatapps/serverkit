#import <Foundation/Foundation.h>

#import <DatabaseKit/DBKDatabase.h>
#import <DatabaseKit/DBKSQLMigrator.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, DBKIsolationLevel) {
    DBKIsolationLevelReadCommitted = 0,
    DBKIsolationLevelRepeatableRead = 1,
    DBKIsolationLevelSerializable = 2
};

/// Options for one transaction. Copied when the transaction starts.
@interface DBKTransactionOptions : NSObject <NSCopying>

/// Defaults to `DBKIsolationLevelReadCommitted`.
@property (nonatomic, assign) DBKIsolationLevel isolationLevel;
/// Defaults to NO.
@property (nonatomic, assign, getter=isReadOnly) BOOL readOnly;
/// Whole attempts, including the first. A failed attempt is retried only for
/// serialization failures and deadlocks, and only while the deadline allows.
/// The block is run again from the start, so it must have no effects outside
/// the database. Defaults to 1 (no retry). Values are clamped to 1...10.
@property (nonatomic, assign) NSUInteger maximumAttempts;
/// Transaction-local settings applied right after the transaction begins, for
/// example `@{ @"app.organization_id": organizationID }`. Names must be custom
/// settings of the form `namespace.name` using letters, digits, and
/// underscores. Values are bound as parameters and end with the transaction.
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *localSettings;

+ (instancetype)defaultOptions;

@end

/// A database handle that is valid only inside the block that received it.
///
/// Statements run inside the transaction. Do not keep the handle after the
/// block returns, and do not use it from another thread. Transaction-control
/// statements such as `BEGIN`, `COMMIT`, `ROLLBACK`, and `SAVEPOINT` are
/// rejected; use `performSavepoint:error:` for nested work.
@protocol DBKTransaction <DBKDeadlineDatabase, DBKScriptExecuting>

/// The transaction's overall deadline.
@property (nonatomic, strong, readonly) NSDate *deadline;
/// Attempt number, starting at 1.
@property (nonatomic, assign, readonly) NSUInteger attempt;

/// Runs the block inside a savepoint. When the block returns NO, raises, or a
/// statement inside it fails, the work since the savepoint is rolled back and
/// the outer transaction remains usable.
- (BOOL)performSavepoint:(BOOL (^)(id<DBKTransaction> transaction, NSError **error))block
                   error:(NSError **)error;

@end

/// One checked-out connection, valid only inside the block that received it.
///
/// Use a session for work that must share one connection across statements or
/// transactions, such as session-level advisory locks.
@protocol DBKSession <DBKDeadlineDatabase, DBKScriptExecuting>

- (BOOL)performTransactionWithOptions:(nullable DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction> transaction, NSError **error))block
                                error:(NSError **)error;

@end

/// A database that can run multi-statement transactions on one connection.
@protocol DBKTransactionalDatabase <DBKDeadlineDatabase>

/// Begins a transaction, runs the block, and commits when the block returns
/// YES. Rolls back when the block returns NO, raises, or any statement fails.
/// The connection is always released before this method returns.
///
/// Returns NO with an error when the transaction did not commit. A commit whose
/// outcome cannot be known is reported with a driver-specific error and is
/// never retried automatically.
- (BOOL)performTransactionWithOptions:(nullable DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction> transaction, NSError **error))block
                                error:(NSError **)error;

/// Runs the block with one connection reserved for it. The session state is
/// reset when the block returns.
- (BOOL)performWithSessionDeadline:(NSDate *)deadline
                             block:(BOOL (^)(id<DBKSession> session, NSError **error))block
                             error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
