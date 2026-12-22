#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Bounded PostgreSQL connection pool.
///
/// The pool conforms to the same SQL protocols as `PGKConnection`, so it can be
/// passed anywhere a `DBKDatabase` is expected. Each query checks out one
/// physical connection and returns it when the query completes.
///
/// `performTransactionWithOptions:deadline:block:error:` and
/// `performWithSessionDeadline:block:error:` keep one connection for the whole
/// block. Inside such a block, use the handle the block receives; calling this
/// pool again from the same thread fails with
/// `PGKConnectionErrorTransactionMisuse`, because the statement would run outside
/// the transaction and could wait forever for a second connection.
@interface PGKConnectionPool : NSObject <DBKDatabase, DBKDeadlineDatabase, DBKScriptExecuting, DBKMigrationLocking, DBKMigrationStorage, DBKTransactionalDatabase>

@property (nonatomic, copy, readonly) NSString *connectionString;
/// Schema used for unqualified application objects on every pooled connection.
/// Defaults to `public`.
@property (nonatomic, copy, readonly) NSString *applicationSchema;
@property (nonatomic, assign, readonly) NSUInteger maximumConnections;

/// Maximum time to wait for an available connection. Defaults to 5 seconds.
@property (nonatomic, assign) NSTimeInterval checkoutTimeout;

/// Time kept free for COMMIT at the end of a transaction's deadline. Defaults to
/// 0.25 seconds.
@property (nonatomic, assign) NSTimeInterval commitReserve;

/// Creates a lazy pool using SERVERKIT_DATABASE_URL, or nil if unset.
+ (nullable instancetype)poolFromEnvironment;

- (instancetype)initWithConnectionString:(NSString *)connectionString;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                        applicationSchema:(NSString *)applicationSchema;
- (instancetype)init NS_UNAVAILABLE;

- (nullable DBKResult *)execute:(NSString *)sql
                     parameters:(NSArray *)parameters
                       deadline:(NSDate *)deadline
                          error:(NSError **)error;
- (BOOL)performTransactionWithOptions:(nullable DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction> transaction, NSError **error))block
                                error:(NSError **)error;
- (BOOL)performWithSessionDeadline:(NSDate *)deadline
                             block:(BOOL (^)(id<DBKSession> session, NSError **error))block
                             error:(NSError **)error;
- (void)disconnectAll;
- (void)shutdownWithTimeout:(NSTimeInterval)timeout;
- (void)shutdown;

@end

NS_ASSUME_NONNULL_END
