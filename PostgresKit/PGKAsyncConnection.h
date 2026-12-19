#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^PGKAsyncQueryCompletion)(DBKResult * _Nullable result,
                                         NSError * _Nullable error);

/// A thread-safe handle for cancelling queued or active work. Cancellation is
/// best effort at PostgreSQL, but completion is always delivered exactly once.
@interface PGKAsyncQuery : NSObject
@property (atomic, assign, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

/// Event-driven libpq connection. Socket readiness is observed with dispatch
/// sources, so a query waiting on PostgreSQL does not occupy a worker thread.
@interface PGKAsyncConnection : NSObject

@property (nonatomic, copy, readonly) NSString *connectionString;
@property (nonatomic, copy, readonly) NSString *applicationSchema;
@property (atomic, assign, readonly, getter=isHealthy) BOOL healthy;
@property (atomic, assign, readonly) NSUInteger pendingQueryCount;
@property (nonatomic, assign) NSUInteger maximumPendingQueries;
@property (nonatomic, assign) NSTimeInterval connectTimeout;
@property (nonatomic, assign) NSTimeInterval statementTimeout;
@property (nonatomic, assign) NSTimeInterval lockTimeout;
@property (nonatomic, assign) NSTimeInterval idleInTransactionSessionTimeout;
@property (nonatomic, assign) NSUInteger maximumResultRows;
@property (nonatomic, assign) NSUInteger maximumResultBytes;
#ifdef __APPLE__
@property (nonatomic, strong) dispatch_queue_t callbackQueue;
#else
// The setter retains the native dispatch handle.
@property (nonatomic, assign) dispatch_queue_t callbackQueue;
#endif

- (instancetype)initWithConnectionString:(NSString *)connectionString;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                        applicationSchema:(NSString *)applicationSchema NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (PGKAsyncQuery *)execute:(NSString *)sql
      parameters:(nullable NSArray *)parameters
      completion:(PGKAsyncQueryCompletion)completion;
- (PGKAsyncQuery *)execute:(NSString *)sql
      parameters:(nullable NSArray *)parameters
        deadline:(NSDate *)deadline
      completion:(PGKAsyncQueryCompletion)completion;
- (void)disconnect;

@end

/// Nonblocking pool. Checkout never waits on a condition variable: work is
/// assigned to the least-loaded connection or rejected at the configured bound.
@interface PGKAsyncConnectionPool : NSObject

@property (nonatomic, copy, readonly) NSString *connectionString;
@property (nonatomic, assign, readonly) NSUInteger maximumConnections;
@property (nonatomic, assign) NSUInteger maximumPendingQueriesPerConnection;

- (instancetype)initWithConnectionString:(NSString *)connectionString
                       maximumConnections:(NSUInteger)maximumConnections;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                       maximumConnections:(NSUInteger)maximumConnections
                         applicationSchema:(NSString *)applicationSchema NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (PGKAsyncQuery *)execute:(NSString *)sql
      parameters:(nullable NSArray *)parameters
        deadline:(NSDate *)deadline
      completion:(PGKAsyncQueryCompletion)completion;
- (void)disconnectAll;

@end

NS_ASSUME_NONNULL_END
