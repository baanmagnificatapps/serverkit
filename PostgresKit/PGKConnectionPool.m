#include "ServerKitCore/pool.h"
#include "ServerKitCore/transport.h"
#import "PGKConnectionPool.h"

#import "PGKConnection.h"
#import "PGKConnection+Internal.h"

static const NSUInteger PGKDefaultMaximumConnections = 5;
enum { PGKMaximumConnectionsLimit = 1024 };

@interface PGKConnectionPool ()
@property (nonatomic, copy) PGKConnection *(^connectionFactory)(void);
@property (nonatomic, copy, readwrite) NSString *applicationSchema;

- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                        connectionFactory:(PGKConnection *(^)(void))connectionFactory;
- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                        applicationSchema:(NSString *)applicationSchema
                        connectionFactory:(PGKConnection *(^)(void))connectionFactory;
- (NSString *)pinnedMigrationConnectionKey;
@end

static void *PGKCreate(void *context) {
    PGKConnectionPool *pool = (__bridge PGKConnectionPool *)context;
    return (__bridge_retained void *)pool.connectionFactory();
}

static void PGKDispose(void *item) {
    PGKConnection *connection = (__bridge_transfer PGKConnection *)item;
    [connection disconnect];
}

@implementation PGKConnectionPool {
    sk_pool *_pool;
}

+ (NSString *)migrationSetupSQL { return [PGKConnection migrationSetupSQL]; }
+ (NSString *)migrationReadSQL { return [PGKConnection migrationReadSQL]; }
+ (NSString *)migrationInsertSQL { return [PGKConnection migrationInsertSQL]; }

+ (instancetype)poolFromEnvironment {
    NSString *url = NSProcessInfo.processInfo.environment[@"SERVERKIT_DATABASE_URL"];
    return url.length ? [[self alloc] initWithConnectionString:url] : nil;
}

- (instancetype)initWithConnectionString:(NSString *)connectionString {
    return [self initWithConnectionString:connectionString
                       maximumConnections:PGKDefaultMaximumConnections];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections {
    return [self initWithConnectionString:connectionString
                       maximumConnections:maximumConnections
                         applicationSchema:@"public"];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                        applicationSchema:(NSString *)applicationSchema {
    NSString *poolConnectionString = [connectionString copy];
    PGKConnection *validatedConnection =
        [[PGKConnection alloc] initWithConnectionString:poolConnectionString
                                      applicationSchema:applicationSchema];
    NSString *validatedSchema = validatedConnection.applicationSchema;
    return [self initWithConnectionString:poolConnectionString
                       maximumConnections:maximumConnections
                         applicationSchema:validatedSchema
                         connectionFactory:^PGKConnection *{
        return [[PGKConnection alloc] initWithConnectionString:poolConnectionString
                                             applicationSchema:validatedSchema];
    }];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                        connectionFactory:(PGKConnection *(^)(void))connectionFactory {
    return [self initWithConnectionString:connectionString
                       maximumConnections:maximumConnections
                         applicationSchema:@"public"
                         connectionFactory:connectionFactory];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString
                      maximumConnections:(NSUInteger)maximumConnections
                        applicationSchema:(NSString *)applicationSchema
                        connectionFactory:(PGKConnection *(^)(void))connectionFactory {
    if (connectionString.length == 0 || maximumConnections == 0 ||
        maximumConnections > PGKMaximumConnectionsLimit || connectionFactory == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Postgres connection pool requires a connection string and 1...1024 connections."];
    }

    self = [super init];
    if (self) {
        _connectionString = [connectionString copy];
        _applicationSchema = [applicationSchema copy];
        _maximumConnections = maximumConnections;
        _checkoutTimeout = 5.0;
        _commitReserve = 0.25;
        _pool = sk_pool_new(maximumConnections);
        if (!_pool) return nil;
        _connectionFactory = [connectionFactory copy];
    }
    return self;
}

- (void)dealloc { sk_pool_destroy(_pool, PGKDispose); }

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
                 error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:[NSDate distantFuture] error:error];
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline
                 error:(NSError **)error {
    if (![self validateNotInsideExclusiveBlockWithError:error]) {
        return nil;
    }
    PGKConnection *connection = [self checkoutConnectionWithDeadline:deadline error:error];
    if (connection == nil) {
        return nil;
    }

    @try {
        return [connection execute:sql parameters:parameters deadline:deadline error:error];
    } @finally {
        [self checkinConnectionIfNeeded:connection];
    }
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    if (![self validateNotInsideExclusiveBlockWithError:error]) {
        return nil;
    }
    PGKConnection *connection = [self checkoutConnectionWithError:error];
    if (connection == nil) {
        return nil;
    }

    @try {
        return [connection executeScript:sql error:error];
    } @finally {
        [self checkinConnectionIfNeeded:connection];
    }
}

- (BOOL)performTransactionWithOptions:(DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction>, NSError **))block
                                error:(NSError **)error {
    return PGKPoolPerformTransaction(self, options, deadline, block, error);
}

- (BOOL)performWithSessionDeadline:(NSDate *)deadline
                             block:(BOOL (^)(id<DBKSession>, NSError **))block
                             error:(NSError **)error {
    return PGKPoolPerformWithSession(self, deadline, block, error);
}

- (BOOL)validateNotInsideExclusiveBlockWithError:(NSError **)error {
    if (!PGKOwnerIsInExclusiveBlock(self)) {
        return YES;
    }
    if (error != NULL) {
        *error = PGKTransactionMisuseError(@"Use the transaction or session handle inside its block; calling the pool would run outside the transaction on a second connection.");
    }
    return NO;
}

- (BOOL)tryAcquireMigrationLockWithIdentifier:(long long)identifier
                                        error:(NSError **)error {
    PGKConnection *connection = [self checkoutConnectionWithError:error];
    if (connection == nil) {
        return NO;
    }

    BOOL acquired = NO;
    @try {
        acquired = [connection tryAcquireMigrationLockWithIdentifier:identifier error:error];
    } @finally {
        if (!acquired) {
            [self checkinConnection:connection];
        }
    }

    if (!acquired) {
        return NO;
    }
    [self setPinnedMigrationConnection:connection];
    return YES;
}

- (BOOL)releaseMigrationLockWithIdentifier:(long long)identifier
                                     error:(NSError **)error {
    PGKConnection *connection = [self pinnedMigrationConnection];
    if (connection == nil) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                         code:PGKConnectionErrorPoolStateInvalid
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"No Postgres migration lock is held by this thread."
            }];
        }
        return NO;
    }

    @try {
        return [connection releaseMigrationLockWithIdentifier:identifier error:error];
    } @finally {
        [self clearPinnedMigrationConnection];
        [self checkinConnection:connection];
    }
}

- (void)disconnectAll {
    [self shutdownWithTimeout:3600.0];
}

- (void)shutdownWithTimeout:(NSTimeInterval)timeout {
    NSTimeInterval boundedTimeout = MAX(0.0, MIN(timeout, 3600.0));
    double deadline = sk_now()+boundedTimeout;
    void *idle[PGKMaximumConnectionsLimit];
    size_t count = sk_pool_stop(_pool, idle);
    for (size_t i = 0; i < count; ++i) {
        void *item = idle[i];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            PGKDispose(item);
            sk_pool_disconnected(self->_pool);
        });
    }
    sk_pool_wait(_pool, deadline);
}

- (void)shutdown {
    [self disconnectAll];
}

- (PGKConnection *)checkoutConnectionWithError:(NSError **)error {
    return [self checkoutConnectionWithDeadline:[NSDate distantFuture] error:error];
}

- (PGKConnection *)checkoutConnectionWithDeadline:(NSDate *)requestDeadline
                                             error:(NSError **)error {
    if (requestDeadline.timeIntervalSinceNow <= 0.0) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                         code:PGKConnectionErrorQueryCancelled
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"Postgres query deadline expired while waiting for a pooled connection."
            }];
        }
        return nil;
    }
    if (self.checkoutTimeout < 0.001 || self.checkoutTimeout > 3600) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                         code:PGKConnectionErrorPoolStateInvalid
                                     userInfo:@{
                NSLocalizedDescriptionKey: @"Postgres connection pool checkout timeout must be between 0.001 and 3600 seconds."
            }];
        }
        return nil;
    }

    PGKConnection *pinned = [self pinnedMigrationConnection];
    if (pinned && !sk_pool_stopped(_pool)) return pinned;
    void *item = NULL;
    sk_checkout result = sk_pool_take(_pool, MIN(self.checkoutTimeout, requestDeadline.timeIntervalSinceNow),
                                      PGKCreate, (__bridge void *)self, &item);
    if (result == SK_LEASED) return (__bridge PGKConnection *)item;
    if (error) {
        PGKConnectionErrorCode code = PGKConnectionErrorPoolStateInvalid;
        NSString *message = result == SK_STOPPED ? @"Postgres connection pool is shut down."
            : @"Postgres connection pool could not create a connection.";
        if (result == SK_TIMEOUT) {
            BOOL expired = requestDeadline.timeIntervalSinceNow <= 0;
            code = expired ? PGKConnectionErrorQueryCancelled : PGKConnectionErrorPoolExhausted;
            message = expired ? @"Postgres query deadline expired while waiting for a pooled connection."
                              : @"Postgres connection pool is exhausted.";
        }
        *error = [NSError errorWithDomain:PGKConnectionErrorDomain code:code
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}

- (void)checkinConnectionIfNeeded:(PGKConnection *)connection {
    if (connection == [self pinnedMigrationConnection]) {
        return;
    }
    [self checkinConnection:connection];
}

- (void)checkinConnection:(PGKConnection *)connection {
    BOOL reusable = !sk_pool_stopped(_pool) && [connection isHealthy] &&
                    [connection resetSessionWithError:NULL] && [connection isHealthy];
    void *item = (__bridge void *)connection;
    if (sk_pool_return(_pool, item, reusable)) {
        PGKDispose(item);
        sk_pool_disconnected(_pool);
    }
}

- (PGKConnection *)pinnedMigrationConnection {
    return [[NSThread currentThread].threadDictionary objectForKey:[self pinnedMigrationConnectionKey]];
}

- (void)setPinnedMigrationConnection:(PGKConnection *)connection {
    [[NSThread currentThread].threadDictionary setObject:connection
                                                  forKey:[self pinnedMigrationConnectionKey]];
}

- (void)clearPinnedMigrationConnection {
    [[NSThread currentThread].threadDictionary removeObjectForKey:[self pinnedMigrationConnectionKey]];
}

- (NSString *)pinnedMigrationConnectionKey {
    return [NSString stringWithFormat:@"PostgresKit.PGKConnectionPool.%p.migrationConnection", self];
}

@end
