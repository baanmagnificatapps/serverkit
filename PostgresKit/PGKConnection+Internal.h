#import <Foundation/Foundation.h>

#import "PGKConnection.h"
#import "PGKConnectionPool.h"

NS_ASSUME_NONNULL_BEGIN

#define PGK_INTERNAL extern __attribute__((visibility("hidden")))

/// Mirrors libpq's PGTransactionStatusType.
typedef NS_ENUM(NSInteger, PGKTransactionStatus) {
    PGKTransactionStatusIdle = 0,
    PGKTransactionStatusActive = 1,
    PGKTransactionStatusInTransaction = 2,
    PGKTransactionStatusInError = 3,
    PGKTransactionStatusUnknown = 4
};

@interface PGKConnection ()
- (void)lockForExclusiveUse;
- (void)unlockForExclusiveUse;
/// The caller must hold the connection lock.
- (nullable DBKResult *)executeLocked:(NSString *)sql
                           parameters:(nullable NSArray *)parameters
                             deadline:(NSDate *)deadline
                                error:(NSError **)error;
/// The caller must hold the connection lock.
- (nullable DBKResult *)executeScriptLocked:(NSString *)sql
                                   deadline:(NSDate *)deadline
                                      error:(NSError **)error;
/// The caller must hold the connection lock. Unknown when not connected.
- (PGKTransactionStatus)transactionStatusLocked;
/// The caller must hold the connection lock.
- (void)markUnhealthyLocked;
/// The caller must hold the connection lock. Closing the socket makes the server
/// roll back any open transaction.
- (void)disconnectLocked;
/// The caller must hold the connection lock.
- (BOOL)resetSessionLockedWithError:(NSError **)error;
@end

@interface PGKConnectionPool ()
- (nullable PGKConnection *)checkoutConnectionWithDeadline:(NSDate *)requestDeadline
                                                      error:(NSError **)error;
- (void)checkinConnectionIfNeeded:(PGKConnection *)connection;
@end

/// YES while the current thread is inside a transaction or session block that
/// `owner` (a connection or pool) started.
PGK_INTERNAL BOOL PGKOwnerIsInExclusiveBlock(id owner);
PGK_INTERNAL NSError *PGKTransactionMisuseError(NSString *message);

PGK_INTERNAL BOOL PGKConnectionPerformTransaction(PGKConnection *connection,
                                                  DBKTransactionOptions * _Nullable options,
                                                  NSDate *deadline,
                                                  BOOL (^block)(id<DBKTransaction> transaction, NSError **error),
                                                  NSError **error);
PGK_INTERNAL BOOL PGKConnectionPerformWithSession(PGKConnection *connection,
                                                  NSDate *deadline,
                                                  BOOL (^block)(id<DBKSession> session, NSError **error),
                                                  NSError **error);
PGK_INTERNAL BOOL PGKPoolPerformTransaction(PGKConnectionPool *pool,
                                            DBKTransactionOptions * _Nullable options,
                                            NSDate *deadline,
                                            BOOL (^block)(id<DBKTransaction> transaction, NSError **error),
                                            NSError **error);
PGK_INTERNAL BOOL PGKPoolPerformWithSession(PGKConnectionPool *pool,
                                            NSDate *deadline,
                                            BOOL (^block)(id<DBKSession> session, NSError **error),
                                            NSError **error);

NS_ASSUME_NONNULL_END
