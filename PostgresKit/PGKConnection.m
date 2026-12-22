#import "../Platform/SKPlatform.h"
#import "../Platform/SKLibPQ.h"
#import "PGKConnection+Internal.h"

#import <errno.h>
#import <limits.h>
#import <math.h>
#import <poll.h>

typedef struct pg_cancel PGcancel;

static const int PGKConnectionOK = 0;
static const int PGKPGRES_COMMAND_OK = 1;
static const int PGKPGRES_TUPLES_OK = 2;
static const int PGKConnectionStatusOK = 0;

static const int PGKDiagSeverity = 'S';
static const int PGKDiagSQLState = 'C';
static const int PGKDiagMessagePrimary = 'M';
static const int PGKDiagMessageDetail = 'D';
static const int PGKDiagSchemaName = 's';
static const int PGKDiagTableName = 't';
static const int PGKDiagColumnName = 'c';
static const int PGKDiagConstraintName = 'n';

NSString * const PGKConnectionErrorDomain = @"PostgresKit.Connection";
NSErrorUserInfoKey const PGKSQLStateErrorKey = @"PGKSQLState";
NSErrorUserInfoKey const PGKConstraintNameErrorKey = @"PGKConstraintName";
NSErrorUserInfoKey const PGKSchemaNameErrorKey = @"PGKSchemaName";
NSErrorUserInfoKey const PGKTableNameErrorKey = @"PGKTableName";
NSErrorUserInfoKey const PGKColumnNameErrorKey = @"PGKColumnName";
static NSErrorUserInfoKey const PGKDiagnosticDetailErrorKey = @"PGKDiagnosticDetail";

/// Holds PostgreSQL DETAIL text without printing it when an error is logged.
@interface PGKRedactedDiagnostic : NSObject
@property (nonatomic, copy, readonly) NSString *value;
- (instancetype)initWithValue:(NSString *)value;
@end

@implementation PGKRedactedDiagnostic

- (instancetype)initWithValue:(NSString *)value {
    self = [super init];
    if (self) {
        _value = [value copy];
    }
    return self;
}

- (NSString *)description {
    return @"<redacted>";
}

- (NSString *)debugDescription {
    return @"<redacted>";
}

@end

static NSError *PGKConnectionError(PGKConnectionErrorCode code, NSString *message);
static NSString *PGKStringFromCString(const char *string) {
    if (string == NULL) {
        return @"";
    }
    return [NSString stringWithUTF8String:string] ?: @"";
}
static BOOL PGKStringContainsNUL(NSString *string);
static BOOL PGKValidateNoNUL(NSString *string, NSString *label, NSError **error);
static BOOL PGKApplicationSchemaIsValid(NSString *schema);
static BOOL PGKHostIsLocal(NSString *host);
static BOOL PGKConnectionStringUsesRemoteHost(NSString *connectionString);
static BOOL PGKConnectionStringRequiresVerifiedTLS(NSString *connectionString);
static BOOL PGKConnectionStringHasTrustRoot(NSString *connectionString);
static BOOL PGKConnectionStringHasConnectTimeout(NSString *connectionString);
static BOOL PGKConnectionStringUsesService(NSString *connectionString);
static BOOL PGKConnectionStringUsesMultipleHosts(NSString *connectionString);
static BOOL PGKValidateNoUnsafeLibPQEnvironment(NSError **error);
static BOOL PGKValidateConnectionStringOptions(NSString *connectionString,
                                               BOOL *remoteConnection,
                                               BOOL *hasConnectTimeout,
                                               NSError **error);
static BOOL PGKConnectionStringHasDuplicateOption(NSString *connectionString, NSString *name);
static NSUInteger PGKKeywordConnectionStringOptionCount(NSString *connectionString, NSString *name);
static BOOL PGKConnectionStringConnectTimeoutIsValid(NSString *connectionString);
static NSString *PGKConnectionStringByAddingConnectTimeout(NSString *connectionString, NSTimeInterval timeout);
static NSString *PGKConnectionOptionValue(NSString *connectionString, NSString *name);
static NSString *PGKKeywordConnectionStringOptionValue(NSString *connectionString, NSString *name);
static NSString *PGKURIQueryValue(NSURLComponents *components, NSString *name);
static NSTimeInterval PGKValidatedTimeout(NSTimeInterval value, NSTimeInterval fallback);
static NSString *PGKMillisecondsValue(NSTimeInterval seconds);
static NSDate *PGKEarlierDeadline(NSDate *first, NSDate *second);

@interface PGKConnection ()
@property (nonatomic, strong) SKLibPQ *libpq;
@property (nonatomic, assign) PGconn *connection;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, assign, readwrite, getter=isHealthy) BOOL healthy;
@property (nonatomic, assign) BOOL sessionInitialized;
@end

@implementation PGKConnection

+ (NSString *)migrationSetupSQL {
    return
        @"CREATE SCHEMA IF NOT EXISTS serverkit;"
         "REVOKE CREATE ON SCHEMA serverkit FROM PUBLIC;"
         "DO $serverkit$ BEGIN "
          "IF NOT EXISTS ("
           "SELECT 1 FROM pg_catalog.pg_namespace "
           "WHERE nspname = 'serverkit' "
           "AND pg_catalog.pg_get_userbyid(nspowner) = current_user"
          ") THEN "
           "RAISE EXCEPTION 'serverkit schema must be owned by the connected role';"
          "END IF;"
         "END $serverkit$;"
         "CREATE TABLE IF NOT EXISTS serverkit.serverkit_schema_migrations ("
         "version TEXT PRIMARY KEY,"
         "filename TEXT NOT NULL,"
         "checksum TEXT NOT NULL,"
         "applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP"
        ");"
         "DO $serverkit$ BEGIN "
          "IF NOT EXISTS ("
           "SELECT 1 FROM pg_catalog.pg_class AS c "
           "JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace "
           "WHERE n.nspname = 'serverkit' "
           "AND c.relname = 'serverkit_schema_migrations' "
           "AND c.relkind = 'r' "
           "AND pg_catalog.pg_get_userbyid(c.relowner) = current_user"
          ") THEN "
           "RAISE EXCEPTION 'serverkit migration table must be an ordinary table owned by the connected role';"
          "END IF;"
         "END $serverkit$;";
}
+ (NSString *)migrationReadSQL {
    return @"SELECT version, checksum FROM serverkit.serverkit_schema_migrations";
}
+ (NSString *)migrationInsertSQL {
    return @"INSERT INTO serverkit.serverkit_schema_migrations (version, filename, checksum) VALUES ($1, $2, $3)";
}

- (instancetype)initWithConnectionString:(NSString *)connectionString {
    return [self initWithConnectionString:connectionString applicationSchema:@"public"];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString
                        applicationSchema:(NSString *)applicationSchema {
    if (connectionString.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Postgres connection string cannot be empty."];
    }
    if (PGKStringContainsNUL(connectionString)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Postgres connection string cannot contain embedded NUL characters."];
    }
    if (!PGKApplicationSchemaIsValid(applicationSchema)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Postgres application schema must be a non-system identifier containing only letters, digits, and underscores, and cannot begin with a digit."];
    }

    self = [super init];
    if (self) {
        _connectionString = [connectionString copy];
        _applicationSchema = [applicationSchema copy];
        _lock = [[NSLock alloc] init];
        _healthy = YES;
        _connectTimeout = 5.0;
        _statementTimeout = 10.0;
        _lockTimeout = 5.0;
        _idleInTransactionSessionTimeout = 10.0;
        _commitReserve = 0.25;
    }
    return self;
}

- (void)dealloc {
    [self disconnect];
}

- (BOOL)connectWithError:(NSError **)error {
    [self.lock lock];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:
        PGKValidatedTimeout(self.connectTimeout, 5.0)];
    BOOL connected = [self connectLockedWithDeadline:deadline error:error] != NULL;
    [self.lock unlock];
    return connected;
}

- (void)disconnect {
    [self.lock lock];
    [self disconnectLocked];
    [self.lock unlock];
}

- (void)disconnectLocked {
    if (_connection != NULL) {
        _libpq->api.finish(_connection);
        _connection = NULL;
    }
    _healthy = YES;
    _sessionInitialized = NO;
}

- (BOOL)resetSessionWithError:(NSError **)error {
    [self.lock lock];
    BOOL ok = [self resetSessionLockedWithError:error];
    [self.lock unlock];
    return ok;
}

- (BOOL)resetSessionLockedWithError:(NSError **)error {
    if (self.connection == NULL) {
        return YES;
    }

    BOOL ok = [self executeCommandLocked:@"ROLLBACK" error:error] &&
              [self executeCommandLocked:@"DISCARD ALL" error:error];
    self.sessionInitialized = NO;
    if (ok) {
        ok = [self initializeSessionLockedWithDeadline:
            [NSDate dateWithTimeIntervalSinceNow:
                PGKValidatedTimeout(self.statementTimeout, 10.0)]
                                                   error:error];
    }
    if (!ok) {
        self.healthy = NO;
    }
    return ok;
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
                 error:(NSError **)error {
    return [self execute:sql parameters:parameters deadline:[NSDate distantFuture] error:error];
}

- (DBKResult *)execute:(NSString *)sql
            parameters:(NSArray *)parameters
              deadline:(NSDate *)deadline
                 error:(NSError **)error {
    if (sql.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"SQL cannot be empty."];
    }
    if (PGKOwnerIsInExclusiveBlock(self)) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"Use the transaction or session handle inside its block; this connection is reserved for it.");
        }
        return nil;
    }

    [self.lock lock];
    DBKResult *result = [self executeLocked:sql parameters:parameters deadline:deadline error:error];
    [self.lock unlock];
    return result;
}

- (DBKResult *)executeLocked:(NSString *)sql
                  parameters:(NSArray *)parameters
                    deadline:(NSDate *)deadline
                       error:(NSError **)error {
    if (!PGKValidateNoNUL(sql, @"SQL", error)) {
        return nil;
    }
    if (deadline.timeIntervalSinceNow <= 0.0) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorQueryCancelled,
                                        @"Postgres query deadline has already expired.");
        }
        self.healthy = NO;
        return nil;
    }

    NSUInteger parameterCount = parameters.count;
    if (parameterCount > INT_MAX) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorInvalidInput,
                                        @"Postgres parameter count exceeds supported range.");
        }
        return nil;
    }
    NSMutableArray<NSString *> *parameterStrings = [NSMutableArray arrayWithCapacity:parameterCount];
    NSMutableIndexSet *nullParameterIndexes = [NSMutableIndexSet indexSet];
    for (id parameter in parameters ?: @[]) {
        if (parameter == [NSNull null]) {
            [parameterStrings addObject:@""];
            [nullParameterIndexes addIndex:parameterStrings.count - 1];
        } else {
            NSString *value = [parameter description] ?: @"";
            if (!PGKValidateNoNUL(value, @"Postgres text parameter", error)) {
                return nil;
            }
            [parameterStrings addObject:value];
        }
    }

    const char **values = NULL;
    if (parameterCount > 0) {
        values = calloc(parameterCount, sizeof(char *));
        if (values == NULL) {
            if (error != NULL) {
                *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                             code:PGKConnectionErrorQueryFailed
                                         userInfo:@{
                    NSLocalizedDescriptionKey: @"Could not allocate Postgres parameter storage."
                }];
            }
            return nil;
        }
        for (NSUInteger index = 0; index < parameterCount; index += 1) {
            values[index] = [nullParameterIndexes containsIndex:index]
                                ? NULL
                                : parameterStrings[index].UTF8String;
        }
    }

    PGconn *connection = [self connectLockedWithDeadline:deadline error:error];
    if (connection == NULL) {
        free(values);
        return nil;
    }

    BOOL cancelled = NO;
    PGresult *result = [self executeParamsLockedOnConnection:connection
                                                         sql:sql
                                                      values:values
                                                       count:(int)parameterCount
                                                    deadline:deadline
                                                wasCancelled:&cancelled];
    free(values);

    DBKResult *databaseResult = cancelled
                                  ? [self cancelledResult:result error:error]
                                  : [self databaseResultFromPGResult:result error:error];
    if (result != NULL) {
        self.libpq->api.clear(result);
    }
    return databaseResult;
}

- (DBKResult *)executeScript:(NSString *)sql error:(NSError **)error {
    if (sql.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"SQL script cannot be empty."];
    }
    if (PGKOwnerIsInExclusiveBlock(self)) {
        if (error != NULL) {
            *error = PGKTransactionMisuseError(@"Use the transaction or session handle inside its block; this connection is reserved for it.");
        }
        return nil;
    }

    [self.lock lock];
    DBKResult *result = [self executeScriptLocked:sql deadline:[NSDate distantFuture] error:error];
    [self.lock unlock];
    return result;
}

- (DBKResult *)executeScriptLocked:(NSString *)sql
                          deadline:(NSDate *)deadline
                             error:(NSError **)error {
    if (!PGKValidateNoNUL(sql, @"SQL script", error)) {
        return nil;
    }

    PGconn *connection = [self connectLockedWithDeadline:deadline error:error];
    if (connection == NULL) {
        return nil;
    }

    BOOL cancelled = NO;
    PGresult *result = [self executeScriptLockedOnConnection:connection
                                                         sql:sql
                                                    deadline:deadline
                                                wasCancelled:&cancelled];
    DBKResult *databaseResult = cancelled
                                  ? [self cancelledResult:result error:error]
                                  : [self databaseResultFromPGResult:result error:error];
    if (result != NULL) {
        self.libpq->api.clear(result);
    }
    return databaseResult;
}

- (BOOL)tryAcquireMigrationLockWithIdentifier:(long long)identifier
                                        error:(NSError **)error {
    DBKResult *result = [self execute:@"SELECT pg_try_advisory_lock($1::bigint) AS acquired"
                           parameters:@[ @(identifier) ]
                                error:error];
    if (result == nil) {
        return NO;
    }

    NSString *value = [result.rows.firstObject stringForColumn:@"acquired"];
    return [value isEqualToString:@"t"] ||
           [value isEqualToString:@"true"] ||
           [value isEqualToString:@"1"];
}

- (BOOL)releaseMigrationLockWithIdentifier:(long long)identifier
                                     error:(NSError **)error {
    DBKResult *result = [self execute:@"SELECT pg_advisory_unlock($1::bigint) AS released"
                           parameters:@[ @(identifier) ]
                                error:error];
    if (result == nil) {
        return NO;
    }

    NSString *value = [result.rows.firstObject stringForColumn:@"released"];
    BOOL released = [value isEqualToString:@"t"] ||
                    [value isEqualToString:@"true"] ||
                    [value isEqualToString:@"1"];
    if (!released && error != NULL) {
        *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                     code:PGKConnectionErrorQueryFailed
                                 userInfo:@{
            NSLocalizedDescriptionKey: @"Postgres migration lock was not held by this connection."
        }];
    }
    return released;
}

- (PGconn *)connectLockedWithDeadline:(NSDate *)deadline error:(NSError **)error {
    if (!PGKValidateNoNUL(self.connectionString, @"Postgres connection string", error)) {
        return NULL;
    }
    BOOL remoteConnection = NO;
    BOOL hasConnectTimeout = NO;
    if (!PGKValidateConnectionStringOptions(self.connectionString, &remoteConnection, &hasConnectTimeout, error)) {
        return NULL;
    }
    if (!self.allowsInsecureRemoteConnections &&
        !PGKValidateNoUnsafeLibPQEnvironment(error)) {
        return NULL;
    }
    if (!self.allowsInsecureRemoteConnections &&
        remoteConnection &&
        (!PGKConnectionStringRequiresVerifiedTLS(self.connectionString) ||
         !PGKConnectionStringHasTrustRoot(self.connectionString))) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorInsecureConfiguration,
                                        @"Remote Postgres connections require sslmode=verify-full and sslrootcert.");
        }
        return NULL;
    }

    if (self.libpq == nil) {
        self.libpq = [SKLibPQ loadMode:SK_PG_SYNC domain:PGKConnectionErrorDomain
                               unavailable:PGKConnectionErrorLibPQUnavailable
                                   missing:PGKConnectionErrorMissingLibPQSymbol error:error];
        if (self.libpq == nil) {
            return NULL;
        }
    }

    if (self.connection != NULL && !self.isHealthy) {
        self.libpq->api.finish(self.connection);
        self.connection = NULL;
        self.sessionInitialized = NO;
    }

    if (self.connection == NULL) {
        NSDate *connectDeadline =
            PGKEarlierDeadline(deadline,
                               [NSDate dateWithTimeIntervalSinceNow:
                                   PGKValidatedTimeout(self.connectTimeout, 5.0)]);
        if (connectDeadline.timeIntervalSinceNow <= 0.0) {
            if (error != NULL) {
                *error = PGKConnectionError(PGKConnectionErrorQueryCancelled,
                                            @"Postgres connection deadline has already expired.");
            }
            self.healthy = NO;
            return NULL;
        }
        NSString *effectiveConnectionString =
            hasConnectTimeout
              ? self.connectionString
              : PGKConnectionStringByAddingConnectTimeout(self.connectionString, self.connectTimeout);
        bool timedOut;
        self.connection = sk_pq_connect(&self.libpq->api, effectiveConnectionString.UTF8String,
                                        connectDeadline.timeIntervalSinceNow, &timedOut);
        if (timedOut) {
            if (error != NULL) {
                *error = PGKConnectionError(PGKConnectionErrorQueryCancelled,
                                            @"Postgres connection exceeded its deadline.");
            }
            self.libpq->api.finish(self.connection);
            self.connection = NULL;
            self.healthy = NO;
            self.sessionInitialized = NO;
            return NULL;
        }
    }
    if (self.connection && self.libpq->api.setNonblocking(self.connection, 1) != 0) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorConnectionFailed,
                                        @"Could not enable nonblocking PostgreSQL I/O.");
        }
        self.libpq->api.finish(self.connection);
        self.connection = NULL;
        self.healthy = NO;
        self.sessionInitialized = NO;
        return NULL;
    }

    if (self.connection == NULL || self.libpq->api.status(self.connection) != PGKConnectionOK) {
        NSString *message = self.connection == NULL
                              ? @"Could not create Postgres connection."
                              : PGKStringFromCString(self.libpq->api.errorMessage(self.connection));
        if (error != NULL) {
            *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                         code:PGKConnectionErrorConnectionFailed
                                     userInfo:@{NSLocalizedDescriptionKey: message}];
        }
        if (self.connection != NULL) {
            self.libpq->api.finish(self.connection);
            self.connection = NULL;
        }
        self.healthy = NO;
        self.sessionInitialized = NO;
        return NULL;
    }
    if (!self.allowsInsecureRemoteConnections &&
        remoteConnection &&
        self.libpq->api.sslInUse(self.connection) != 1) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorInsecureConfiguration,
                                        @"Remote Postgres connection did not negotiate TLS.");
        }
        self.libpq->api.finish(self.connection);
        self.connection = NULL;
        self.healthy = NO;
        self.sessionInitialized = NO;
        return NULL;
    }
    self.healthy = YES;
    if (![self initializeSessionLockedWithDeadline:deadline error:error]) {
        self.healthy = NO;
        return NULL;
    }
    return self.connection;
}

- (PGresult *)executeParamsLockedOnConnection:(PGconn *)connection
                                          sql:(NSString *)sql
                                       values:(const char *const *)values
                                        count:(int)count
                                     deadline:(NSDate *)deadline
                                 wasCancelled:(BOOL *)wasCancelled {
    if (deadline.timeIntervalSinceNow <= 0.0) {
        if (wasCancelled != NULL) {
            *wasCancelled = YES;
        }
        return NULL;
    }
    int sent = self.libpq->api.sendQueryParams(connection,
                                          sql.UTF8String,
                                          count,
                                          NULL,
                                          values,
                                          NULL,
                                          NULL,
                                          0);
    return [self finishNonblockingQueryOnConnection:connection
                                               sent:sent
                                           deadline:deadline
                                       wasCancelled:wasCancelled];
}

- (PGresult *)executeScriptLockedOnConnection:(PGconn *)connection
                                          sql:(NSString *)sql
                                     deadline:(NSDate *)deadline
                                 wasCancelled:(BOOL *)wasCancelled {
    if (deadline.timeIntervalSinceNow <= 0.0) {
        if (wasCancelled != NULL) {
            *wasCancelled = YES;
        }
        return NULL;
    }
    int sent = self.libpq->api.sendQuery(connection, sql.UTF8String);
    return [self finishNonblockingQueryOnConnection:connection
                                               sent:sent
                                           deadline:deadline
                                       wasCancelled:wasCancelled];
}

- (PGresult *)finishNonblockingQueryOnConnection:(PGconn *)connection
                                             sent:(int)sent
                                         deadline:(NSDate *)deadline
                                     wasCancelled:(BOOL *)wasCancelled {
    bool cancelled = false;
    PGresult *result = NULL;
    if (sent != 1 || !sk_pq_drain(&self.libpq->api, connection, deadline.timeIntervalSinceNow,
                                  &result, &cancelled)) {
        self.healthy = NO;
    }
    if (wasCancelled) *wasCancelled = cancelled;
    return result;
}

- (DBKResult *)cancelledResult:(PGresult *)result error:(NSError **)error {
    self.healthy = NO;
    if (error != NULL) {
        *error = PGKConnectionError(PGKConnectionErrorQueryCancelled,
                                    @"Postgres query exceeded its deadline and was cancelled.");
    }
    return nil;
}

- (BOOL)initializeSessionLockedWithDeadline:(NSDate *)deadline error:(NSError **)error {
    if (self.sessionInitialized) {
        return YES;
    }

    NSString *statementTimeout = PGKMillisecondsValue(PGKValidatedTimeout(self.statementTimeout, 10.0));
    NSString *lockTimeout = PGKMillisecondsValue(PGKValidatedTimeout(self.lockTimeout, 5.0));
    NSString *idleTimeout = PGKMillisecondsValue(PGKValidatedTimeout(self.idleInTransactionSessionTimeout, 10.0));
    NSArray<NSString *> *commands = @[
        [NSString stringWithFormat:@"SET search_path = \"%@\"", self.applicationSchema],
        [NSString stringWithFormat:@"SET statement_timeout = %@", statementTimeout],
        [NSString stringWithFormat:@"SET lock_timeout = %@", lockTimeout],
        [NSString stringWithFormat:@"SET idle_in_transaction_session_timeout = %@", idleTimeout]
    ];
    for (NSString *command in commands) {
        NSDate *commandDeadline =
            PGKEarlierDeadline(deadline,
                               [NSDate dateWithTimeIntervalSinceNow:
                                   PGKValidatedTimeout(self.statementTimeout, 10.0)]);
        if (![self executeCommandLocked:command deadline:commandDeadline error:error]) {
            return NO;
        }
    }
    self.sessionInitialized = YES;
    return YES;
}

- (BOOL)executeCommandLocked:(NSString *)sql error:(NSError **)error {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:
        PGKValidatedTimeout(self.statementTimeout, 10.0)];
    return [self executeCommandLocked:sql deadline:deadline error:error];
}

- (BOOL)executeCommandLocked:(NSString *)sql
                    deadline:(NSDate *)deadline
                       error:(NSError **)error {
    BOOL cancelled = NO;
    PGresult *result = [self executeScriptLockedOnConnection:self.connection
                                                         sql:sql
                                                    deadline:deadline
                                                wasCancelled:&cancelled];
    int status = result == NULL ? 0 : self.libpq->api.resultStatus(result);
    if (result != NULL) {
        self.libpq->api.clear(result);
    }
    if (cancelled) {
        self.healthy = NO;
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorQueryCancelled,
                                        @"Postgres command exceeded its deadline and was cancelled.");
        }
        return NO;
    }
    if (status == PGKPGRES_COMMAND_OK) {
        return YES;
    }
    self.healthy = NO;
    if (error != NULL) {
        NSString *message = self.connection == NULL
                              ? @"Postgres command failed."
                              : PGKStringFromCString(self.libpq->api.errorMessage(self.connection));
        *error = PGKConnectionError(PGKConnectionErrorQueryFailed, message);
    }
    return NO;
}

- (DBKResult *)databaseResultFromPGResult:(PGresult *)result
                                    error:(NSError **)error {
    int status = result == NULL ? 0 : self.libpq->api.resultStatus(result);
    if (status != PGKPGRES_TUPLES_OK && status != PGKPGRES_COMMAND_OK) {
        NSError *serverError = result == NULL ? nil : [self serverErrorFromPGResult:result];
        if (error != NULL) {
            if (serverError != nil) {
                *error = serverError;
            } else {
                NSString *message = self.connection == NULL
                                      ? @"Postgres query failed."
                                      : PGKStringFromCString(self.libpq->api.errorMessage(self.connection));
                *error = [NSError errorWithDomain:PGKConnectionErrorDomain
                                             code:PGKConnectionErrorQueryFailed
                                         userInfo:@{NSLocalizedDescriptionKey: message}];
            }
        }
        // A server-reported SQL error leaves the session usable. Only discard the
        // connection when the error came from the transport or left it unusable.
        if (serverError == nil || ![self connectionUsableAfterServerErrorLocked]) {
            self.healthy = NO;
        }
        return nil;
    }

    if (status == PGKPGRES_COMMAND_OK) {
        NSString *rowsAffected = PGKStringFromCString(self.libpq->api.cmdTuples(result));
        return [[DBKResult alloc] initWithRows:@[]
                                  rowsAffected:rowsAffected.length > 0 ? rowsAffected.integerValue : -1];
    }

    int rowCount = self.libpq->api.ntuples(result);
    int fieldCount = self.libpq->api.nfields(result);
    NSMutableArray<DBKRow *> *rows = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(rowCount, 0)];
    for (int rowIndex = 0; rowIndex < rowCount; rowIndex += 1) {
        NSMutableDictionary<NSString *, id> *values =
            [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)MAX(fieldCount, 0)];
        for (int fieldIndex = 0; fieldIndex < fieldCount; fieldIndex += 1) {
            NSString *name = PGKStringFromCString(self.libpq->api.fname(result, fieldIndex));
            if (name.length == 0) {
                continue;
            }
            id value = self.libpq->api.getisnull(result, rowIndex, fieldIndex)
                         ? [NSNull null]
                         : PGKStringFromCString(self.libpq->api.getvalue(result, rowIndex, fieldIndex));
            values[name] = value;
        }
        [rows addObject:[[DBKRow alloc] initWithValues:values]];
    }
    return [[DBKResult alloc] initWithRows:rows rowsAffected:rowCount];
}

- (NSError *)serverErrorFromPGResult:(PGresult *)result {
    NSString *sqlState = [self errorField:PGKDiagSQLState ofResult:result];
    if (sqlState.length == 0) {
        return nil;
    }

    NSString *severity = [self errorField:PGKDiagSeverity ofResult:result];
    NSString *primary = [self errorField:PGKDiagMessagePrimary ofResult:result];
    NSString *message = primary.length == 0
                          ? @"Postgres query failed."
                          : (severity.length > 0
                               ? [NSString stringWithFormat:@"%@: %@", severity, primary]
                               : primary);
    NSMutableDictionary<NSErrorUserInfoKey, id> *userInfo = [NSMutableDictionary dictionary];
    userInfo[NSLocalizedDescriptionKey] = message;
    userInfo[PGKSQLStateErrorKey] = sqlState;
    NSDictionary<NSErrorUserInfoKey, NSNumber *> *fields = @{
        PGKConstraintNameErrorKey: @(PGKDiagConstraintName),
        PGKSchemaNameErrorKey: @(PGKDiagSchemaName),
        PGKTableNameErrorKey: @(PGKDiagTableName),
        PGKColumnNameErrorKey: @(PGKDiagColumnName)
    };
    for (NSErrorUserInfoKey key in fields) {
        NSString *value = [self errorField:fields[key].intValue ofResult:result];
        if (value.length > 0) {
            userInfo[key] = value;
        }
    }
    NSString *detail = [self errorField:PGKDiagMessageDetail ofResult:result];
    if (detail.length > 0) {
        userInfo[PGKDiagnosticDetailErrorKey] = [[PGKRedactedDiagnostic alloc] initWithValue:detail];
    }
    return [NSError errorWithDomain:PGKConnectionErrorDomain
                               code:PGKConnectionErrorQueryFailed
                           userInfo:userInfo];
}

- (NSString *)errorField:(int)field ofResult:(PGresult *)result {
    const char *value = self.libpq->api.resultErrorField(result, field);
    return value == NULL ? nil : PGKStringFromCString(value);
}

- (BOOL)connectionUsableAfterServerErrorLocked {
    if (self.connection == NULL || self.libpq->api.status(self.connection) != PGKConnectionStatusOK) {
        return NO;
    }
    PGKTransactionStatus status = [self transactionStatusLocked];
    return status == PGKTransactionStatusIdle ||
           status == PGKTransactionStatusInTransaction ||
           status == PGKTransactionStatusInError;
}

- (void)lockForExclusiveUse {
    [self.lock lock];
}

- (void)unlockForExclusiveUse {
    [self.lock unlock];
}

- (PGKTransactionStatus)transactionStatusLocked {
    if (self.connection == NULL || self.libpq == nil) {
        return PGKTransactionStatusUnknown;
    }
    return (PGKTransactionStatus)self.libpq->api.transactionStatus(self.connection);
}

- (void)markUnhealthyLocked {
    self.healthy = NO;
}

- (BOOL)performTransactionWithOptions:(DBKTransactionOptions *)options
                             deadline:(NSDate *)deadline
                                block:(BOOL (^)(id<DBKTransaction>, NSError **))block
                                error:(NSError **)error {
    return PGKConnectionPerformTransaction(self, options, deadline, block, error);
}

- (BOOL)performWithSessionDeadline:(NSDate *)deadline
                             block:(BOOL (^)(id<DBKSession>, NSError **))block
                             error:(NSError **)error {
    return PGKConnectionPerformWithSession(self, deadline, block, error);
}

@end

static NSError *PGKFirstErrorWithSQLState(NSError *error) {
    NSError *current = error;
    for (NSUInteger depth = 0; current != nil && depth < 8; depth += 1) {
        if ([current.userInfo[PGKSQLStateErrorKey] isKindOfClass:[NSString class]]) {
            return current;
        }
        id underlying = current.userInfo[NSUnderlyingErrorKey];
        current = [underlying isKindOfClass:[NSError class]] ? underlying : nil;
    }
    return nil;
}

NSString *PGKErrorSQLState(NSError *error) {
    return PGKFirstErrorWithSQLState(error).userInfo[PGKSQLStateErrorKey];
}

BOOL PGKErrorIsSerializationFailure(NSError *error) {
    NSString *sqlState = PGKErrorSQLState(error);
    return [sqlState isEqualToString:@"40001"] || [sqlState isEqualToString:@"40P01"];
}

BOOL PGKErrorIsUniqueViolation(NSError *error, NSString *constraintName) {
    NSError *serverError = PGKFirstErrorWithSQLState(error);
    if (![serverError.userInfo[PGKSQLStateErrorKey] isEqualToString:@"23505"]) {
        return NO;
    }
    return constraintName == nil ||
           [serverError.userInfo[PGKConstraintNameErrorKey] isEqualToString:constraintName];
}

NSString *PGKErrorDiagnosticDetail(NSError *error) {
    id detail = PGKFirstErrorWithSQLState(error).userInfo[PGKDiagnosticDetailErrorKey];
    return [detail isKindOfClass:[PGKRedactedDiagnostic class]]
             ? ((PGKRedactedDiagnostic *)detail).value
             : nil;
}

static NSError *PGKConnectionError(PGKConnectionErrorCode code, NSString *message) {
    return [NSError errorWithDomain:PGKConnectionErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Postgres error." }];
}

static BOOL PGKStringContainsNUL(NSString *string) {
    for (NSUInteger index = 0; index < string.length; index += 1) {
        if ([string characterAtIndex:index] == 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL PGKValidateNoNUL(NSString *string, NSString *label, NSError **error) {
    if (!PGKStringContainsNUL(string ?: @"")) {
        return YES;
    }
    if (error != NULL) {
        *error = PGKConnectionError(PGKConnectionErrorInvalidInput,
                                    [NSString stringWithFormat:@"%@ cannot contain embedded NUL characters.",
                                     label ?: @"Value"]);
    }
    return NO;
}

static BOOL PGKApplicationSchemaIsValid(NSString *schema) {
    if (schema.length == 0 || [schema lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 63) {
        return NO;
    }

    NSString *lowercase = schema.lowercaseString;
    if ([lowercase hasPrefix:@"pg_"] || [lowercase isEqualToString:@"information_schema"]) {
        return NO;
    }

    NSCharacterSet *letters = [NSCharacterSet letterCharacterSet];
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    unichar first = [schema characterAtIndex:0];
    if (first != '_' && ![letters characterIsMember:first]) {
        return NO;
    }
    for (NSUInteger index = 1; index < schema.length; index += 1) {
        unichar character = [schema characterAtIndex:index];
        if (character != '_' &&
            ![letters characterIsMember:character] &&
            ![digits characterIsMember:character]) {
            return NO;
        }
    }
    return YES;
}

static BOOL PGKHostIsLocal(NSString *host) {
    NSString *value = host.lowercaseString ?: @"";
    return value.length == 0 ||
           [value hasPrefix:@"/"] ||
           [value isEqualToString:@"localhost"] ||
           [value isEqualToString:@"127.0.0.1"] ||
           [value isEqualToString:@"::1"];
}

static BOOL PGKConnectionStringUsesRemoteHost(NSString *connectionString) {
    NSString *host = PGKConnectionOptionValue(connectionString, @"host");
    NSString *hostaddr = PGKConnectionOptionValue(connectionString, @"hostaddr");
    if (hostaddr.length > 0 && !PGKHostIsLocal(hostaddr)) {
        return YES;
    }
    return !PGKHostIsLocal(host);
}

static BOOL PGKConnectionStringRequiresVerifiedTLS(NSString *connectionString) {
    NSString *sslmode = PGKConnectionOptionValue(connectionString, @"sslmode").lowercaseString;
    return [sslmode isEqualToString:@"verify-full"];
}

static BOOL PGKConnectionStringHasTrustRoot(NSString *connectionString) {
    NSString *sslrootcert = PGKConnectionOptionValue(connectionString, @"sslrootcert");
    return sslrootcert.length > 0;
}

static BOOL PGKConnectionStringHasConnectTimeout(NSString *connectionString) {
    return PGKConnectionOptionValue(connectionString, @"connect_timeout").length > 0;
}

static BOOL PGKConnectionStringUsesService(NSString *connectionString) {
    return PGKConnectionOptionValue(connectionString, @"service").length > 0;
}

static BOOL PGKValidateNoUnsafeLibPQEnvironment(NSError **error) {
    NSArray<NSString *> *unsafeNames = @[
        @"PGHOST",
        @"PGHOSTADDR",
        @"PGSSLMODE",
        @"PGSERVICE",
        @"PGSERVICEFILE",
        @"PGSYSCONFDIR"
    ];
    NSDictionary<NSString *, NSString *> *environment = SKProcessEnvironment();
    for (NSString *name in unsafeNames) {
        if ([environment[name] length] > 0) {
            if (error != NULL) {
                *error = PGKConnectionError(PGKConnectionErrorInsecureConfiguration,
                                            [NSString stringWithFormat:@"Postgres connections cannot use implicit libpq environment option %@. Put endpoint and TLS settings in the connection string.",
                                             name]);
            }
            return NO;
        }
    }
    return YES;
}

static BOOL PGKValidateConnectionStringOptions(NSString *connectionString,
                                               BOOL *remoteConnection,
                                               BOOL *hasConnectTimeout,
                                               NSError **error) {
    NSArray<NSString *> *guardedOptions = @[ @"host", @"hostaddr", @"sslmode", @"sslrootcert", @"connect_timeout" ];
    for (NSString *option in guardedOptions) {
        if (PGKConnectionStringHasDuplicateOption(connectionString, option)) {
            if (error != NULL) {
                *error = PGKConnectionError(PGKConnectionErrorInvalidInput,
                                            [NSString stringWithFormat:@"Postgres connection string cannot repeat security-sensitive option '%@'.",
                                             option]);
            }
            return NO;
        }
    }
    if (PGKConnectionStringUsesService(connectionString)) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorInsecureConfiguration,
                                        @"Postgres connection strings cannot use service=. Put endpoint and TLS settings directly in the connection string.");
        }
        return NO;
    }
    if (PGKConnectionStringUsesMultipleHosts(connectionString)) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorInsecureConfiguration,
                                        @"Postgres multi-host connection strings are not supported. Configure one explicit endpoint.");
        }
        return NO;
    }

    BOOL timeoutPresent = PGKConnectionStringHasConnectTimeout(connectionString);
    if (timeoutPresent && !PGKConnectionStringConnectTimeoutIsValid(connectionString)) {
        if (error != NULL) {
            *error = PGKConnectionError(PGKConnectionErrorInvalidInput,
                                        @"Postgres connect_timeout must be between 1 and 3600 seconds.");
        }
        return NO;
    }

    if (remoteConnection != NULL) {
        *remoteConnection = PGKConnectionStringUsesRemoteHost(connectionString);
    }
    if (hasConnectTimeout != NULL) {
        *hasConnectTimeout = timeoutPresent;
    }
    return YES;
}

static BOOL PGKConnectionStringHasDuplicateOption(NSString *connectionString, NSString *name) {
    NSString *lowercase = connectionString.lowercaseString;
    if ([lowercase hasPrefix:@"postgres://"] || [lowercase hasPrefix:@"postgresql://"]) {
        NSURLComponents *components = [NSURLComponents componentsWithString:connectionString];
        NSUInteger count = 0;
        for (NSURLQueryItem *item in components.queryItems ?: @[]) {
            if ([item.name.lowercaseString isEqualToString:name]) {
                count += 1;
            }
        }
        if ([name isEqualToString:@"host"] && components.host.length > 0) {
            count += 1;
        }
        return count > 1;
    }
    return PGKKeywordConnectionStringOptionCount(connectionString, name) > 1;
}

static BOOL PGKConnectionStringUsesMultipleHosts(NSString *connectionString) {
    NSString *host = PGKConnectionOptionValue(connectionString, @"host");
    NSString *hostaddr = PGKConnectionOptionValue(connectionString, @"hostaddr");
    if ([host containsString:@","] || [hostaddr containsString:@","]) {
        return YES;
    }

    NSString *lowercase = connectionString.lowercaseString;
    if (![lowercase hasPrefix:@"postgres://"] && ![lowercase hasPrefix:@"postgresql://"]) {
        return NO;
    }
    NSRange scheme = [connectionString rangeOfString:@"://"];
    if (scheme.location == NSNotFound) {
        return NO;
    }
    NSUInteger authorityStart = NSMaxRange(scheme);
    NSRange authorityEnd = [connectionString rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/?"]
                                                      options:0
                                                        range:NSMakeRange(authorityStart,
                                                                          connectionString.length - authorityStart)];
    NSUInteger end = authorityEnd.location == NSNotFound ? connectionString.length : authorityEnd.location;
    NSString *authority = [connectionString substringWithRange:NSMakeRange(authorityStart,
                                                                            end - authorityStart)];
    NSRange userInfo = [authority rangeOfString:@"@" options:NSBackwardsSearch];
    if (userInfo.location != NSNotFound) {
        authority = [authority substringFromIndex:NSMaxRange(userInfo)];
    }
    return [authority containsString:@","];
}

static NSUInteger PGKKeywordConnectionStringOptionCount(NSString *connectionString, NSString *name) {
    NSUInteger count = 0;
    NSUInteger index = 0;
    NSUInteger length = connectionString.length;
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];

    while (index < length) {
        while (index < length &&
               [whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
            index += 1;
        }
        NSUInteger keyStart = index;
        while (index < length) {
            unichar character = [connectionString characterAtIndex:index];
            if (character == '=' ||
                [whitespace characterIsMember:character]) {
                break;
            }
            index += 1;
        }
        NSUInteger keyEnd = index;
        while (index < length &&
               [whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
            index += 1;
        }
        if (index >= length || [connectionString characterAtIndex:index] != '=') {
            break;
        }
        NSString *key = [[connectionString substringWithRange:NSMakeRange(keyStart, keyEnd - keyStart)] lowercaseString];
        if ([key isEqualToString:name]) {
            count += 1;
        }
        index += 1;
        while (index < length &&
               [whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
            index += 1;
        }
        if (index < length && [connectionString characterAtIndex:index] == '\'') {
            index += 1;
            while (index < length) {
                unichar character = [connectionString characterAtIndex:index];
                if (character == '\\' && index + 1 < length) {
                    index += 2;
                    continue;
                }
                index += 1;
                if (character == '\'') {
                    break;
                }
            }
        } else {
            while (index < length &&
                   ![whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
                index += 1;
            }
        }
    }

    return count;
}

static BOOL PGKConnectionStringConnectTimeoutIsValid(NSString *connectionString) {
    NSString *value = PGKConnectionOptionValue(connectionString, @"connect_timeout");
    if (value.length == 0) {
        return YES;
    }
    NSScanner *scanner = [NSScanner scannerWithString:value];
    double seconds = 0.0;
    return [scanner scanDouble:&seconds] &&
           scanner.isAtEnd &&
           seconds >= 1.0 &&
           seconds <= 3600.0 &&
           !isnan(seconds) &&
           !isinf(seconds);
}

static NSString *PGKConnectionStringByAddingConnectTimeout(NSString *connectionString, NSTimeInterval timeout) {
    if (PGKConnectionStringHasConnectTimeout(connectionString)) {
        return connectionString;
    }
    NSString *seconds = [NSString stringWithFormat:@"%.0f", ceil(PGKValidatedTimeout(timeout, 5.0))];
    NSString *lowercase = connectionString.lowercaseString;
    if ([lowercase hasPrefix:@"postgres://"] || [lowercase hasPrefix:@"postgresql://"]) {
        NSString *separator = [connectionString rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&";
        return [connectionString stringByAppendingFormat:@"%@connect_timeout=%@", separator, seconds];
    }
    return [connectionString stringByAppendingFormat:@" connect_timeout=%@", seconds];
}

static NSString *PGKConnectionOptionValue(NSString *connectionString, NSString *name) {
    NSString *lowercase = connectionString.lowercaseString;
    if ([lowercase hasPrefix:@"postgres://"] || [lowercase hasPrefix:@"postgresql://"]) {
        NSURLComponents *components = [NSURLComponents componentsWithString:connectionString];
        NSString *queryValue = PGKURIQueryValue(components, name);
        if (queryValue.length > 0) {
            return queryValue;
        }
        if ([name isEqualToString:@"host"]) {
            return components.host ?: @"";
        }
        return @"";
    }

    return PGKKeywordConnectionStringOptionValue(connectionString, name);
}

static NSString *PGKKeywordConnectionStringOptionValue(NSString *connectionString, NSString *name) {
    NSUInteger index = 0;
    NSUInteger length = connectionString.length;
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceAndNewlineCharacterSet];

    while (index < length) {
        while (index < length &&
               [whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
            index += 1;
        }
        NSUInteger keyStart = index;
        while (index < length) {
            unichar character = [connectionString characterAtIndex:index];
            if (character == '=' ||
                [whitespace characterIsMember:character]) {
                break;
            }
            index += 1;
        }
        NSUInteger keyEnd = index;
        while (index < length &&
               [whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
            index += 1;
        }
        if (index >= length || [connectionString characterAtIndex:index] != '=') {
            break;
        }
        NSString *key = [[connectionString substringWithRange:NSMakeRange(keyStart, keyEnd - keyStart)] lowercaseString];
        index += 1;
        while (index < length &&
               [whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
            index += 1;
        }

        NSString *value = @"";
        if (index < length && [connectionString characterAtIndex:index] == '\'') {
            index += 1;
            NSMutableString *unescaped = [NSMutableString string];
            while (index < length) {
                unichar character = [connectionString characterAtIndex:index];
                if (character == '\\' && index + 1 < length) {
                    index += 1;
                    character = [connectionString characterAtIndex:index];
                } else if (character == '\'') {
                    index += 1;
                    break;
                }
                [unescaped appendFormat:@"%C", character];
                index += 1;
            }
            value = unescaped;
        } else {
            NSUInteger valueStart = index;
            while (index < length &&
                   ![whitespace characterIsMember:[connectionString characterAtIndex:index]]) {
                index += 1;
            }
            value = [connectionString substringWithRange:NSMakeRange(valueStart, index - valueStart)];
        }

        if ([key isEqualToString:name]) {
            return value;
        }
    }

    return @"";
}

static NSString *PGKURIQueryValue(NSURLComponents *components, NSString *name) {
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        if ([item.name.lowercaseString isEqualToString:name]) {
            return item.value ?: @"";
        }
    }
    return @"";
}

static NSTimeInterval PGKValidatedTimeout(NSTimeInterval value, NSTimeInterval fallback) {
    if (value < 0.001 || value > 3600.0 || isnan(value) || isinf(value)) {
        return fallback;
    }
    return value;
}

static NSString *PGKMillisecondsValue(NSTimeInterval seconds) {
    long long milliseconds = (long long)ceil(seconds * 1000.0);
    milliseconds = MAX(1LL, MIN(milliseconds, 3600000LL));
    return [NSString stringWithFormat:@"%lld", milliseconds];
}

static NSDate *PGKEarlierDeadline(NSDate *first, NSDate *second) {
    return [first compare:second] == NSOrderedDescending ? second : first;
}
