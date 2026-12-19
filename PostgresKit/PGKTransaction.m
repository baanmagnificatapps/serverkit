#import <Foundation/Foundation.h>
#import <stdlib.h>

#import "PGKConnection+Internal.h"

static const NSTimeInterval PGKRollbackTimeout = 2.0;
static const NSTimeInterval PGKRetryBaseDelay = 0.01;
static const NSTimeInterval PGKRetryMaximumDelay = 0.2;

static NSError *PGKTransactionError(PGKConnectionErrorCode code,
                                    NSString *message,
                                    NSError *underlying) {
    NSMutableDictionary<NSErrorUserInfoKey, id> *userInfo = [NSMutableDictionary dictionary];
    userInfo[NSLocalizedDescriptionKey] = message;
    if (underlying != nil) {
        userInfo[NSUnderlyingErrorKey] = underlying;
    }
    return [NSError errorWithDomain:PGKConnectionErrorDomain code:code userInfo:userInfo];
}

NSError *PGKTransactionMisuseError(NSString *message) {
    return PGKTransactionError(PGKConnectionErrorTransactionMisuse, message, nil);
}

static NSError *PGKConnectionLostError(NSString *message) {
    return PGKTransactionError(PGKConnectionErrorConnectionFailed, message, nil);
}

static NSDate *PGKEarlierDate(NSDate *first, NSDate *second) {
    return [first compare:second] == NSOrderedDescending ? second : first;
}

#pragma mark - Exclusive block marker

static NSString *PGKExclusiveBlockKey(id owner) {
    return [NSString stringWithFormat:@"PostgresKit.exclusiveBlock.%p", owner];
}

BOOL PGKOwnerIsInExclusiveBlock(id owner) {
    return [[NSThread currentThread].threadDictionary objectForKey:PGKExclusiveBlockKey(owner)] != nil;
}

static void PGKSetOwnerInExclusiveBlock(id owner, BOOL inside) {
    NSMutableDictionary *threadDictionary = [NSThread currentThread].threadDictionary;
    if (inside) {
        threadDictionary[PGKExclusiveBlockKey(owner)] = @YES;
    } else {
        [threadDictionary removeObjectForKey:PGKExclusiveBlockKey(owner)];
    }
}

#pragma mark - SQL guards

static NSString *PGKLeadingWord(NSString *sql, NSUInteger *location) {
    NSCharacterSet *letters = [NSCharacterSet letterCharacterSet];
    NSUInteger index = *location;
    NSUInteger length = sql.length;
    while (index < length && ![letters characterIsMember:[sql characterAtIndex:index]]) {
        unichar character = [sql characterAtIndex:index];
        if ([[NSCharacterSet whitespaceAndNewlineCharacterSet] characterIsMember:character]) {
            index += 1;
        } else if (character == '-' && index + 1 < length && [sql characterAtIndex:index + 1] == '-') {
            NSRange newline = [sql rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]
                                                   options:0
                                                     range:NSMakeRange(index, length - index)];
            index = newline.location == NSNotFound ? length : NSMaxRange(newline);
        } else if (character == '/' && index + 1 < length && [sql characterAtIndex:index + 1] == '*') {
            NSRange end = [sql rangeOfString:@"*/" options:0 range:NSMakeRange(index + 2, length - index - 2)];
            index = end.location == NSNotFound ? length : NSMaxRange(end);
        } else {
            *location = index;
            return @"";
        }
    }
    NSUInteger start = index;
    while (index < length && [letters characterIsMember:[sql characterAtIndex:index]]) {
        index += 1;
    }
    *location = index;
    return [[sql substringWithRange:NSMakeRange(start, index - start)] uppercaseString];
}

/// Leading-keyword check. `PQtransactionStatus` after each statement is the backstop
/// for transaction control hidden later in a script.
static BOOL PGKSQLIsTransactionControl(NSString *sql) {
    NSUInteger location = 0;
    NSString *first = PGKLeadingWord(sql, &location);
    static NSSet<NSString *> *keywords;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = [NSSet setWithArray:@[ @"BEGIN", @"START", @"COMMIT", @"END", @"ROLLBACK",
                                          @"ABORT", @"SAVEPOINT", @"RELEASE" ]];
    });
    if ([keywords containsObject:first]) {
        return YES;
    }
    if ([first isEqualToString:@"PREPARE"] || [first isEqualToString:@"SET"]) {
        return [PGKLeadingWord(sql, &location) isEqualToString:@"TRANSACTION"];
    }
    return NO;
}

static BOOL PGKSettingNameIsValid(NSString *name) {
    static NSRegularExpression *pattern;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pattern = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z_][A-Za-z0-9_]*\\.[A-Za-z_][A-Za-z0-9_]*$"
                                                            options:0
                                                              error:NULL];
    });
    return [name isKindOfClass:[NSString class]] &&
           name.length <= 127 &&
           [pattern numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] == 1;
}

static BOOL PGKValidateTransactionOptions(DBKTransactionOptions *options, NSError **error) {
    for (NSString *name in options.localSettings) {
        id value = options.localSettings[name];
        if (!PGKSettingNameIsValid(name) || ![value isKindOfClass:[NSString class]]) {
            if (error != NULL) {
                *error = PGKTransactionError(PGKConnectionErrorInvalidInput,
                                             @"Transaction local settings need names of the form namespace.name and string values.",
                                             nil);
            }
            return NO;
        }
    }
    return YES;
}

static NSString *PGKBeginStatement(DBKTransactionOptions *options) {
    NSString *isolation = @"READ COMMITTED";
    switch (options.isolationLevel) {
        case DBKIsolationLevelRepeatableRead:
            isolation = @"REPEATABLE READ";
            break;
        case DBKIsolationLevelSerializable:
            isolation = @"SERIALIZABLE";
            break;
        case DBKIsolationLevelReadCommitted:
        default:
            isolation = @"READ COMMITTED";
            break;
    }
    return [NSString stringWithFormat:@"BEGIN ISOLATION LEVEL %@ %@",
            isolation, options.isReadOnly ? @"READ ONLY" : @"READ WRITE"];
}

#pragma mark - Transaction handle

@interface PGKTransactionHandle : NSObject <DBKTransaction>
@property (nonatomic, strong, readonly) PGKConnection *connection;
@property (nonatomic, strong, readonly) NSDate *deadline;
@property (nonatomic, strong, readonly) NSDate *statementDeadline;
@property (nonatomic, assign, readonly) NSUInteger attempt;
@property (nonatomic, assign) BOOL valid;
/// First failure since the transaction or innermost savepoint began. Its presence
/// means the work cannot commit.
@property (nonatomic, strong) NSError *statementFailure;
@property (nonatomic, assign) NSUInteger savepointCounter;
@end

@implementation PGKTransactionHandle

- (instancetype)initWithConnection:(PGKConnection *)connection
                          deadline:(NSDate *)deadline
                 statementDeadline:(NSDate *)statementDeadline
                           attempt:(NSUInteger)attempt {
    self = [super init];
    if (self) {
        _connection = connection;
        _deadline = deadline;
        _statementDeadline = statementDeadline;
        _attempt = attempt;
        _valid = YES;
    }
    return self;
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:self.deadline error:error];
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline
                 error:(NSError **)error {
    if (sql.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"SQL cannot be empty."];
    }
    return [self runStatement:sql script:NO parameters:parameters deadline:deadline error:error];
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    if (sql.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"SQL script cannot be empty."];
    }
    return [self runStatement:sql script:YES parameters:nil deadline:self.deadline error:error];
}

- (DBKResult *)runStatement:(NSString *)sql
                     script:(BOOL)script
                 parameters:(NSArray *)parameters
                   deadline:(NSDate *)deadline
                      error:(NSError **)error {
    NSError *failure = nil;
    DBKResult *result = nil;
    if (!self.valid) {
        failure = PGKTransactionMisuseError(@"This transaction handle was used after its block returned.");
        if (error != NULL) {
            *error = failure;
        }
        return nil;
    }
    if (PGKSQLIsTransactionControl(sql)) {
        failure = PGKTransactionMisuseError(@"Transaction-control SQL is not allowed inside a transaction block; use performSavepoint:error: for nested work.");
    } else if (!self.connection.isHealthy) {
        // Running the statement would reconnect and execute it outside the transaction.
        failure = PGKConnectionLostError(@"The connection was lost during the transaction.");
    } else {
        NSDate *effectiveDeadline = PGKEarlierDate(deadline ?: self.deadline, self.statementDeadline);
        result = script
                   ? [self.connection executeScriptLocked:sql deadline:effectiveDeadline error:&failure]
                   : [self.connection executeLocked:sql parameters:parameters ?: @[] deadline:effectiveDeadline error:&failure];
        if (result != nil &&
            [self.connection transactionStatusLocked] != PGKTransactionStatusInTransaction) {
            result = nil;
            failure = PGKTransactionMisuseError(@"A statement ended the transaction; transaction control is managed by the transaction block.");
        }
    }

    if (result == nil) {
        if (self.statementFailure == nil) {
            self.statementFailure = failure;
        }
        if (error != NULL) {
            *error = failure;
        }
    }
    return result;
}

- (BOOL)runInternalCommand:(NSString *)sql error:(NSError **)error {
    NSError *failure = nil;
    if (!self.connection.isHealthy) {
        if (error != NULL) {
            *error = PGKConnectionLostError(@"The connection was lost during the transaction.");
        }
        return NO;
    }
    DBKResult *result = [self.connection executeScriptLocked:sql
                                                    deadline:self.statementDeadline
                                                       error:&failure];
    if (result == nil && error != NULL) {
        *error = failure;
    }
    return result != nil;
}

- (BOOL)performSavepoint:(BOOL (^)(id<DBKTransaction>, NSError **))block
                   error:(NSError **)error {
    if (!self.valid) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"This transaction handle was used after its block returned.");
        }
        return NO;
    }
    if (self.statementFailure != nil) {
        if (error != NULL) {
            *error = PGKTransactionError(PGKConnectionErrorTransactionAborted,
                                         @"The transaction already failed, so a savepoint cannot start.",
                                         self.statementFailure);
        }
        return NO;
    }

    self.savepointCounter += 1;
    NSString *name = [NSString stringWithFormat:@"pgk_sp_%lu", (unsigned long)self.savepointCounter];
    NSError *commandError = nil;
    if (![self runInternalCommand:[@"SAVEPOINT " stringByAppendingString:name] error:&commandError]) {
        self.statementFailure = commandError;
        if (error != NULL) {
            *error = commandError;
        }
        return NO;
    }

    NSError *blockError = nil;
    BOOL succeeded = NO;
    @try {
        succeeded = block(self, &blockError);
    } @catch (NSException *exception) {
        [self rollBackToSavepoint:name];
        @throw;
    }

    NSError *innerFailure = self.statementFailure;
    if (succeeded && innerFailure == nil) {
        if ([self runInternalCommand:[@"RELEASE SAVEPOINT " stringByAppendingString:name] error:&commandError]) {
            return YES;
        }
        self.statementFailure = commandError;
        if (error != NULL) {
            *error = commandError;
        }
        return NO;
    }

    if (![self rollBackToSavepoint:name]) {
        if (error != NULL) {
            *error = self.statementFailure;
        }
        return NO;
    }
    if (error != NULL) {
        *error = blockError ?: (innerFailure != nil
            ? PGKTransactionError(PGKConnectionErrorTransactionAborted,
                                  @"A statement failed, so the savepoint was rolled back.",
                                  innerFailure)
            : PGKTransactionError(PGKConnectionErrorTransactionAborted,
                                  @"The savepoint block returned NO, so it was rolled back.",
                                  nil));
    }
    return NO;
}

- (BOOL)rollBackToSavepoint:(NSString *)name {
    NSError *rollbackError = nil;
    NSString *sql = [NSString stringWithFormat:@"ROLLBACK TO SAVEPOINT %@; RELEASE SAVEPOINT %@", name, name];
    if ([self runInternalCommand:sql error:&rollbackError]) {
        self.statementFailure = nil;
        return YES;
    }
    self.statementFailure = rollbackError;
    return NO;
}

@end

#pragma mark - One attempt

static void PGKRollBackLocked(PGKConnection *connection) {
    if (!connection.isHealthy) {
        // Never reconnect to roll back; closing the socket ends the transaction.
        [connection disconnectLocked];
        return;
    }
    if ([connection transactionStatusLocked] == PGKTransactionStatusIdle) {
        return;
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:PGKRollbackTimeout];
    if ([connection executeScriptLocked:@"ROLLBACK" deadline:deadline error:NULL] == nil ||
        [connection transactionStatusLocked] != PGKTransactionStatusIdle) {
        [connection disconnectLocked];
    }
}

/// Runs one attempt on a connection whose lock the caller holds.
static BOOL PGKRunTransactionAttempt(PGKConnection *connection,
                                     DBKTransactionOptions *options,
                                     NSDate *deadline,
                                     NSTimeInterval commitReserve,
                                     NSUInteger attempt,
                                     BOOL (^block)(id<DBKTransaction>, NSError **),
                                     NSError **error) {
    NSTimeInterval remaining = deadline.timeIntervalSinceNow;
    if (remaining <= 0.0) {
        if (error != NULL) {
            *error = PGKTransactionError(PGKConnectionErrorQueryCancelled,
                                         @"Postgres transaction deadline expired before it started.",
                                         nil);
        }
        return NO;
    }

    PGKTransactionStatus initialStatus = [connection transactionStatusLocked];
    if (initialStatus != PGKTransactionStatusIdle && initialStatus != PGKTransactionStatusUnknown) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"The connection already has an open transaction.");
        }
        return NO;
    }

    NSTimeInterval reserve = MIN(MAX(commitReserve, 0.0), remaining / 2.0);
    NSDate *statementDeadline = [deadline dateByAddingTimeInterval:-reserve];

    NSError *beginError = nil;
    if ([connection executeScriptLocked:PGKBeginStatement(options)
                               deadline:statementDeadline
                                  error:&beginError] == nil) {
        PGKRollBackLocked(connection);
        if (error != NULL) {
            *error = beginError;
        }
        return NO;
    }

    NSArray<NSString *> *settingNames =
        [options.localSettings.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *name in settingNames) {
        NSError *settingError = nil;
        if ([connection executeLocked:@"SELECT set_config($1, $2, true)"
                           parameters:@[ name, options.localSettings[name] ]
                             deadline:statementDeadline
                                error:&settingError] == nil) {
            PGKRollBackLocked(connection);
            if (error != NULL) {
                *error = settingError;
            }
            return NO;
        }
    }

    PGKTransactionHandle *transaction =
        [[PGKTransactionHandle alloc] initWithConnection:connection
                                                deadline:deadline
                                       statementDeadline:statementDeadline
                                                 attempt:attempt];
    NSError *blockError = nil;
    BOOL succeeded = NO;
    @try {
        succeeded = block(transaction, &blockError);
    } @catch (NSException *exception) {
        transaction.valid = NO;
        PGKRollBackLocked(connection);
        @throw;
    }
    transaction.valid = NO;

    NSError *statementFailure = transaction.statementFailure;
    if (succeeded && statementFailure == nil && !connection.isHealthy) {
        statementFailure = PGKConnectionLostError(@"The connection was lost before COMMIT; the transaction did not commit.");
    }
    if (succeeded && statementFailure == nil &&
        [connection transactionStatusLocked] == PGKTransactionStatusInTransaction) {
        if (deadline.timeIntervalSinceNow <= 0.0) {
            PGKRollBackLocked(connection);
            if (error != NULL) {
                *error = PGKTransactionError(PGKConnectionErrorQueryCancelled,
                                             @"Postgres transaction deadline expired before COMMIT; it was rolled back.",
                                             nil);
            }
            return NO;
        }

        NSError *commitError = nil;
        DBKResult *committed = [connection executeScriptLocked:@"COMMIT" deadline:deadline error:&commitError];
        PGKTransactionStatus statusAfterCommit = [connection transactionStatusLocked];
        if (committed != nil && statusAfterCommit == PGKTransactionStatusIdle) {
            return YES;
        }
        if (committed == nil && PGKErrorSQLState(commitError) != nil && connection.isHealthy &&
            statusAfterCommit == PGKTransactionStatusIdle) {
            // The server answered and rejected the commit (for example a
            // serialization failure or a deferred constraint), so nothing committed.
            if (error != NULL) {
                *error = PGKTransactionError(PGKConnectionErrorTransactionAborted,
                                             @"Postgres rejected COMMIT; the transaction was rolled back.",
                                             commitError);
            }
            return NO;
        }
        [connection markUnhealthyLocked];
        if (error != NULL) {
            *error = PGKTransactionError(PGKConnectionErrorCommitOutcomeUnknown,
                                         @"The connection failed during COMMIT; the transaction may or may not have committed.",
                                         commitError);
        }
        return NO;
    }

    PGKRollBackLocked(connection);
    if (error != NULL) {
        if (!succeeded && blockError != nil) {
            *error = blockError;
        } else if (statementFailure != nil) {
            *error = PGKTransactionError(PGKConnectionErrorTransactionAborted,
                                         @"A statement failed, so the transaction was rolled back.",
                                         statementFailure);
        } else {
            *error = PGKTransactionError(PGKConnectionErrorTransactionAborted,
                                         @"The transaction block returned NO, so the transaction was rolled back.",
                                         nil);
        }
    }
    return NO;
}

#pragma mark - Retry loop

static BOOL PGKShouldRetry(NSError *error, NSUInteger attempt, NSUInteger maximumAttempts,
                           NSDate *deadline, NSTimeInterval *delay) {
    if (attempt >= maximumAttempts || error == nil ||
        ([error.domain isEqualToString:PGKConnectionErrorDomain] &&
         (error.code == PGKConnectionErrorCommitOutcomeUnknown ||
          error.code == PGKConnectionErrorTransactionMisuse)) ||
        !PGKErrorIsSerializationFailure(error)) {
        return NO;
    }
    NSTimeInterval base = MIN(PGKRetryMaximumDelay, PGKRetryBaseDelay * (double)(1u << MIN(attempt - 1, 10u)));
    NSTimeInterval jittered = base * (0.5 + (double)arc4random_uniform(1000) / 2000.0);
    if (deadline.timeIntervalSinceNow <= jittered) {
        return NO;
    }
    *delay = jittered;
    return YES;
}

static BOOL PGKPerformWithRetries(DBKTransactionOptions *options,
                                  NSDate *deadline,
                                  BOOL (^runAttempt)(NSUInteger attempt, NSError **error),
                                  NSError **error) {
    for (NSUInteger attempt = 1; ; attempt += 1) {
        NSError *attemptError = nil;
        if (runAttempt(attempt, &attemptError)) {
            return YES;
        }
        NSTimeInterval delay = 0.0;
        if (!PGKShouldRetry(attemptError, attempt, options.maximumAttempts, deadline, &delay)) {
            if (error != NULL) {
                *error = attemptError;
            }
            return NO;
        }
        [NSThread sleepForTimeInterval:delay];
    }
}

static DBKTransactionOptions *PGKPrepareOptions(DBKTransactionOptions *options,
                                                NSDate *deadline,
                                                id block,
                                                NSError **error) {
    if (deadline == nil || block == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"A Postgres transaction requires a deadline and a block."];
    }
    DBKTransactionOptions *prepared = [options copy] ?: [DBKTransactionOptions defaultOptions];
    return PGKValidateTransactionOptions(prepared, error) ? prepared : nil;
}

#pragma mark - Session handle

@interface PGKSessionHandle : NSObject <DBKSession>
@property (nonatomic, strong, readonly) PGKConnection *connection;
@property (nonatomic, strong, readonly) NSDate *deadline;
@property (nonatomic, assign, readonly) NSTimeInterval commitReserve;
@property (nonatomic, assign) BOOL valid;
@end

@implementation PGKSessionHandle

- (instancetype)initWithConnection:(PGKConnection *)connection
                          deadline:(NSDate *)deadline
                     commitReserve:(NSTimeInterval)commitReserve {
    self = [super init];
    if (self) {
        _connection = connection;
        _deadline = deadline;
        _commitReserve = commitReserve;
        _valid = YES;
    }
    return self;
}

- (BOOL)validateWithError:(NSError **)error {
    if (self.valid) {
        return YES;
    }
    if (error != NULL) {
        *error = PGKTransactionMisuseError(@"This session handle was used after its block returned.");
    }
    return NO;
}

- (BOOL)validateConnectionWithError:(NSError **)error {
    if (self.connection.isHealthy) {
        return YES;
    }
    // Reconnecting would silently drop session state such as advisory locks.
    if (error != NULL) {
        *error = PGKConnectionLostError(@"The connection was lost during this session.");
    }
    return NO;
}

- (DBKResult *)execute:(NSString *)sql parameters:(NSArray *)parameters error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:self.deadline error:error];
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline
                 error:(NSError **)error {
    if (sql.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"SQL cannot be empty."];
    }
    if (![self validateWithError:error] || ![self validateConnectionWithError:error]) {
        return nil;
    }
    return [self.connection executeLocked:sql
                               parameters:parameters ?: @[]
                                 deadline:PGKEarlierDate(deadline ?: self.deadline, self.deadline)
                                    error:error];
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    if (sql.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"SQL script cannot be empty."];
    }
    if (![self validateWithError:error] || ![self validateConnectionWithError:error]) {
        return nil;
    }
    return [self.connection executeScriptLocked:sql deadline:self.deadline error:error];
}

- (BOOL)performTransactionWithOptions:(DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction>, NSError **))block
                                error:(NSError **)error {
    DBKTransactionOptions *prepared = PGKPrepareOptions(options, deadline, block, error);
    if (prepared == nil || ![self validateWithError:error] || ![self validateConnectionWithError:error]) {
        return NO;
    }
    NSDate *effectiveDeadline = PGKEarlierDate(deadline, self.deadline);
    PGKConnection *connection = self.connection;
    NSTimeInterval commitReserve = self.commitReserve;
    return PGKPerformWithRetries(prepared, effectiveDeadline, ^BOOL(NSUInteger attempt, NSError **attemptError) {
        return PGKRunTransactionAttempt(connection, prepared, effectiveDeadline, commitReserve,
                                        attempt, block, attemptError);
    }, error);
}

@end

#pragma mark - Entry points

BOOL PGKConnectionPerformTransaction(PGKConnection *connection,
                                     DBKTransactionOptions *options,
                                     NSDate *deadline,
                                     BOOL (^block)(id<DBKTransaction>, NSError **),
                                     NSError **error) {
    DBKTransactionOptions *prepared = PGKPrepareOptions(options, deadline, block, error);
    if (prepared == nil) {
        return NO;
    }
    if (PGKOwnerIsInExclusiveBlock(connection)) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"A transaction cannot start inside another transaction or session block on the same connection; use performSavepoint:error:.");
        }
        return NO;
    }

    NSTimeInterval commitReserve = connection.commitReserve;
    return PGKPerformWithRetries(prepared, deadline, ^BOOL(NSUInteger attempt, NSError **attemptError) {
        [connection lockForExclusiveUse];
        PGKSetOwnerInExclusiveBlock(connection, YES);
        @try {
            return PGKRunTransactionAttempt(connection, prepared, deadline, commitReserve,
                                            attempt, block, attemptError);
        } @finally {
            PGKSetOwnerInExclusiveBlock(connection, NO);
            [connection unlockForExclusiveUse];
        }
    }, error);
}

BOOL PGKConnectionPerformWithSession(PGKConnection *connection,
                                     NSDate *deadline,
                                     BOOL (^block)(id<DBKSession>, NSError **),
                                     NSError **error) {
    if (deadline == nil || block == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"A Postgres session requires a deadline and a block."];
    }
    if (PGKOwnerIsInExclusiveBlock(connection)) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"A session cannot start inside another transaction or session block on the same connection.");
        }
        return NO;
    }

    [connection lockForExclusiveUse];
    PGKSetOwnerInExclusiveBlock(connection, YES);
    PGKSessionHandle *session = [[PGKSessionHandle alloc] initWithConnection:connection
                                                                    deadline:deadline
                                                               commitReserve:connection.commitReserve];
    @try {
        return block(session, error);
    } @finally {
        session.valid = NO;
        [connection resetSessionLockedWithError:NULL];
        PGKSetOwnerInExclusiveBlock(connection, NO);
        [connection unlockForExclusiveUse];
    }
}

BOOL PGKPoolPerformTransaction(PGKConnectionPool *pool,
                               DBKTransactionOptions *options,
                               NSDate *deadline,
                               BOOL (^block)(id<DBKTransaction>, NSError **),
                               NSError **error) {
    DBKTransactionOptions *prepared = PGKPrepareOptions(options, deadline, block, error);
    if (prepared == nil) {
        return NO;
    }
    if (PGKOwnerIsInExclusiveBlock(pool)) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"A pool transaction cannot start inside another transaction or session block from the same pool; use performSavepoint:error:.");
        }
        return NO;
    }

    NSTimeInterval commitReserve = pool.commitReserve;
    return PGKPerformWithRetries(prepared, deadline, ^BOOL(NSUInteger attempt, NSError **attemptError) {
        PGKConnection *connection = [pool checkoutConnectionWithDeadline:deadline error:attemptError];
        if (connection == nil) {
            return NO;
        }
        [connection lockForExclusiveUse];
        PGKSetOwnerInExclusiveBlock(pool, YES);
        @try {
            return PGKRunTransactionAttempt(connection, prepared, deadline, commitReserve,
                                            attempt, block, attemptError);
        } @finally {
            PGKSetOwnerInExclusiveBlock(pool, NO);
            [connection unlockForExclusiveUse];
            [pool checkinConnectionIfNeeded:connection];
        }
    }, error);
}

BOOL PGKPoolPerformWithSession(PGKConnectionPool *pool,
                               NSDate *deadline,
                               BOOL (^block)(id<DBKSession>, NSError **),
                               NSError **error) {
    if (deadline == nil || block == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"A Postgres session requires a deadline and a block."];
    }
    if (PGKOwnerIsInExclusiveBlock(pool)) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"A pool session cannot start inside another transaction or session block from the same pool.");
        }
        return NO;
    }

    PGKConnection *connection = [pool checkoutConnectionWithDeadline:deadline error:error];
    if (connection == nil) {
        return NO;
    }
    [connection lockForExclusiveUse];
    PGKSetOwnerInExclusiveBlock(pool, YES);
    PGKSessionHandle *session = [[PGKSessionHandle alloc] initWithConnection:connection
                                                                    deadline:deadline
                                                               commitReserve:pool.commitReserve];
    @try {
        return block(session, error);
    } @finally {
        session.valid = NO;
        PGKSetOwnerInExclusiveBlock(pool, NO);
        [connection unlockForExclusiveUse];
        [pool checkinConnectionIfNeeded:connection];
    }
}
