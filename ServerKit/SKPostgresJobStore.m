#import "../Platform/SKPlatform.h"
#import "../Platform/SKLibPQ.h"
#import "../Platform/SKJSON.h"
#import "SKPostgresJobStore.h"

#import <errno.h>
#import <limits.h>
#import <math.h>
#import <poll.h>

static const int SKConnectionOK = 0;
static const int SKPGRES_COMMAND_OK = 1;
static const int SKPGRES_TUPLES_OK = 2;
static const NSTimeInterval SKPostgresJobStoreDefaultQueryTimeout = 10.0;

static NSString *const SKPostgresJobStoreErrorDomain = @"ServerKit.PostgresJobStore";

static NSString *SKStringFromCString(const char *string);
static NSString *SKStringFromPGValue(SKLibPQ *libpq, PGresult *result, int row, int column);
static NSString *SKPostgresTimestamp(NSDate *date);
static NSError *SKPostgresJobStoreError(NSInteger code, NSString *message);
static BOOL SKStringContainsNUL(NSString *string);
static BOOL SKValidateNoNUL(NSString *string, NSString *label, NSError **error);
static BOOL SKPostgresHostIsLocal(NSString *host);
static BOOL SKPostgresConnectionStringUsesRemoteHost(NSString *connectionString);
static BOOL SKPostgresConnectionStringRequiresVerifiedTLS(NSString *connectionString);
static BOOL SKPostgresConnectionStringHasTrustRoot(NSString *connectionString);
static BOOL SKPostgresConnectionStringHasConnectTimeout(NSString *connectionString);
static BOOL SKPostgresConnectionStringUsesService(NSString *connectionString);
static BOOL SKPostgresConnectionStringUsesMultipleHosts(NSString *connectionString);
static BOOL SKPostgresValidateNoUnsafeLibPQEnvironment(NSError **error);
static BOOL SKPostgresValidateConnectionStringOptions(NSString *connectionString,
                                                      BOOL *remoteConnection,
                                                      BOOL *hasConnectTimeout,
                                                      NSError **error);
static BOOL SKPostgresConnectionStringHasDuplicateOption(NSString *connectionString, NSString *name);
static NSUInteger SKPostgresKeywordConnectionStringOptionCount(NSString *connectionString, NSString *name);
static BOOL SKPostgresConnectionStringConnectTimeoutIsValid(NSString *connectionString);
static NSString *SKPostgresConnectionStringByAddingConnectTimeout(NSString *connectionString);
static NSString *SKPostgresConnectionOptionValue(NSString *connectionString, NSString *name);
static NSString *SKPostgresKeywordConnectionStringOptionValue(NSString *connectionString, NSString *name);
static NSString *SKPostgresURIQueryValue(NSURLComponents *components, NSString *name);

@interface SKPostgresJobStore ()
@property (nonatomic, strong) SKLibPQ *libpq;
@property (nonatomic, assign) PGconn *connection;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, assign) BOOL sessionInitialized;
@end

@implementation SKPostgresJobStore

- (instancetype)initWithConnectionString:(NSString *)connectionString {
    return [self initWithConnectionString:connectionString queueName:@"default"];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString
                               queueName:(NSString *)queueName {
    if (connectionString.length == 0 || queueName.length == 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Postgres job store requires a connection string and queue name."];
    }
    if (SKStringContainsNUL(connectionString) || SKStringContainsNUL(queueName)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Postgres job store connection string and queue name cannot contain embedded NUL characters."];
    }
    BOOL remoteConnection = NO;
    NSError *validationError = nil;
    if (!SKPostgresValidateConnectionStringOptions(connectionString, &remoteConnection, NULL, &validationError)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"%@", validationError.localizedDescription];
    }
    if (!SKPostgresValidateNoUnsafeLibPQEnvironment(&validationError)) {
        [NSException raise:NSInvalidArgumentException
                    format:@"%@", validationError.localizedDescription];
    }
    if (remoteConnection &&
        (!SKPostgresConnectionStringRequiresVerifiedTLS(connectionString) ||
         !SKPostgresConnectionStringHasTrustRoot(connectionString))) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Remote Postgres job stores require sslmode=verify-full and sslrootcert."];
    }

    self = [super init];
    if (self) {
        _connectionString = [connectionString copy];
        _queueName = [queueName copy];
        _lock = [[NSLock alloc] init];
        _leaseDuration = 60.0;
    }
    return self;
}

- (void)dealloc {
    if (_connection != NULL) {
        _libpq->api.finish(_connection);
    }
}

- (BOOL)ensureSchemaWithError:(NSError **)error {
    if (![self executeCommand:
        @"CREATE SCHEMA IF NOT EXISTS serverkit;"
         "REVOKE CREATE ON SCHEMA serverkit FROM PUBLIC;"
        error:error]) {
        return NO;
    }

    PGresult *ownerResult = [self executeParams:
        @"SELECT CASE WHEN pg_catalog.pg_get_userbyid(nspowner) = current_user "
         "THEN '1' ELSE '0' END "
         "FROM pg_catalog.pg_namespace WHERE nspname = 'serverkit'"
                                      parameters:@[]
                                  expectedStatus:SKPGRES_TUPLES_OK
                                           error:error];
    if (ownerResult == NULL) {
        return NO;
    }
    BOOL trustedOwner = self.libpq->api.ntuples(ownerResult) == 1 &&
                        [SKStringFromPGValue(self.libpq, ownerResult, 0, 0) isEqualToString:@"1"];
    self.libpq->api.clear(ownerResult);
    if (!trustedOwner) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(
                7,
                @"The serverkit schema must be owned by the connected PostgreSQL role.");
        }
        return NO;
    }

    NSString *sql =
        @"CREATE TABLE IF NOT EXISTS serverkit.serverkit_jobs ("
         "id BIGSERIAL PRIMARY KEY,"
         "scheduled_execution_id BIGINT,"
         "queue_name TEXT NOT NULL DEFAULT 'default',"
         "job_name TEXT NOT NULL,"
         "arguments_json JSONB NOT NULL DEFAULT '{}'::jsonb,"
         "status TEXT NOT NULL DEFAULT 'ready',"
         "priority INTEGER NOT NULL DEFAULT 0,"
         "attempts INTEGER NOT NULL DEFAULT 0,"
         "max_attempts INTEGER NOT NULL DEFAULT 1,"
         "run_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "locked_at TIMESTAMPTZ,"
         "locked_by TEXT,"
         "claim_token TEXT,"
         "lease_expires_at TIMESTAMPTZ,"
         "last_error TEXT,"
         "created_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "completed_at TIMESTAMPTZ,"
         "failed_at TIMESTAMPTZ"
        ");"
        "ALTER TABLE serverkit.serverkit_jobs "
        "ADD COLUMN IF NOT EXISTS scheduled_execution_id BIGINT;"
        "ALTER TABLE serverkit.serverkit_jobs "
        "ADD COLUMN IF NOT EXISTS claim_token TEXT;"
        "ALTER TABLE serverkit.serverkit_jobs "
        "ADD COLUMN IF NOT EXISTS lease_expires_at TIMESTAMPTZ;"
        "CREATE INDEX IF NOT EXISTS serverkit_jobs_ready_idx "
        "ON serverkit.serverkit_jobs (queue_name, status, run_at, priority DESC, id);"
        "CREATE INDEX IF NOT EXISTS serverkit_jobs_claim_idx "
        "ON serverkit.serverkit_jobs (id, status, claim_token) WHERE status = 'running';"
        "CREATE INDEX IF NOT EXISTS serverkit_jobs_expired_lease_idx "
        "ON serverkit.serverkit_jobs (queue_name, lease_expires_at) WHERE status = 'running';"
        "CREATE TABLE IF NOT EXISTS serverkit.serverkit_job_definitions ("
         "definition_key TEXT PRIMARY KEY,"
         "job_name TEXT NOT NULL,"
         "schedule TEXT NOT NULL,"
         "arguments_json JSONB NOT NULL DEFAULT '{}'::jsonb,"
         "queue_name TEXT NOT NULL DEFAULT 'default',"
         "priority INTEGER NOT NULL DEFAULT 0,"
         "max_attempts INTEGER NOT NULL DEFAULT 1,"
         "active BOOLEAN NOT NULL DEFAULT TRUE,"
         "source TEXT,"
         "created_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "updated_at TIMESTAMPTZ NOT NULL DEFAULT now()"
        ");"
        "CREATE TABLE IF NOT EXISTS serverkit.serverkit_scheduled_executions ("
         "id BIGSERIAL PRIMARY KEY,"
         "definition_key TEXT NOT NULL REFERENCES serverkit.serverkit_job_definitions(definition_key) ON DELETE CASCADE,"
         "queue_name TEXT NOT NULL DEFAULT 'default',"
         "job_name TEXT NOT NULL,"
         "arguments_json JSONB NOT NULL DEFAULT '{}'::jsonb,"
         "run_at TIMESTAMPTZ NOT NULL,"
         "priority INTEGER NOT NULL DEFAULT 0,"
         "status TEXT NOT NULL DEFAULT 'scheduled',"
         "job_id BIGINT,"
         "enqueued_at TIMESTAMPTZ,"
         "completed_at TIMESTAMPTZ,"
         "failed_at TIMESTAMPTZ,"
         "created_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "UNIQUE (definition_key, run_at)"
        ");"
        "CREATE INDEX IF NOT EXISTS serverkit_scheduled_executions_due_idx "
        "ON serverkit.serverkit_scheduled_executions (status, run_at, priority DESC, id);"
        "CREATE INDEX IF NOT EXISTS serverkit_scheduled_executions_job_idx "
        "ON serverkit.serverkit_scheduled_executions (job_id);"
        "CREATE TABLE IF NOT EXISTS serverkit.serverkit_successful_runs ("
         "id BIGSERIAL PRIMARY KEY,"
         "job_id BIGINT NOT NULL UNIQUE,"
         "scheduled_execution_id BIGINT,"
         "definition_key TEXT,"
         "queue_name TEXT NOT NULL,"
         "job_name TEXT NOT NULL,"
         "arguments_json JSONB NOT NULL DEFAULT '{}'::jsonb,"
         "attempts INTEGER NOT NULL DEFAULT 0,"
         "started_at TIMESTAMPTZ,"
         "completed_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "created_at TIMESTAMPTZ NOT NULL DEFAULT now()"
        ");"
        "CREATE INDEX IF NOT EXISTS serverkit_successful_runs_definition_idx "
        "ON serverkit.serverkit_successful_runs (definition_key, completed_at);"
        "CREATE TABLE IF NOT EXISTS serverkit.serverkit_failed_runs ("
         "id BIGSERIAL PRIMARY KEY,"
         "job_id BIGINT NOT NULL UNIQUE,"
         "scheduled_execution_id BIGINT,"
         "definition_key TEXT,"
         "queue_name TEXT NOT NULL,"
         "job_name TEXT NOT NULL,"
         "arguments_json JSONB NOT NULL DEFAULT '{}'::jsonb,"
         "attempts INTEGER NOT NULL DEFAULT 0,"
         "last_error TEXT,"
         "started_at TIMESTAMPTZ,"
         "failed_at TIMESTAMPTZ NOT NULL DEFAULT now(),"
         "created_at TIMESTAMPTZ NOT NULL DEFAULT now()"
        ");"
        "CREATE INDEX IF NOT EXISTS serverkit_failed_runs_definition_idx "
        "ON serverkit.serverkit_failed_runs (definition_key, failed_at);";
    if (![self executeCommand:sql error:error]) {
        return NO;
    }

    PGresult *tablesResult = [self executeParams:
        @"SELECT COUNT(*)::text "
         "FROM pg_catalog.pg_class AS c "
         "JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace "
         "WHERE n.nspname = 'serverkit' "
         "AND c.relname = ANY(ARRAY['serverkit_jobs', 'serverkit_job_definitions', "
                                   "'serverkit_scheduled_executions', 'serverkit_successful_runs', "
                                   "'serverkit_failed_runs']) "
         "AND c.relkind = 'r' "
         "AND pg_catalog.pg_get_userbyid(c.relowner) = current_user"
                                       parameters:@[]
                                   expectedStatus:SKPGRES_TUPLES_OK
                                            error:error];
    if (tablesResult == NULL) {
        return NO;
    }
    BOOL trustedTables = self.libpq->api.ntuples(tablesResult) == 1 &&
                         [SKStringFromPGValue(self.libpq, tablesResult, 0, 0) integerValue] == 5;
    self.libpq->api.clear(tablesResult);
    if (!trustedTables && error != NULL) {
        *error = SKPostgresJobStoreError(
            7,
            @"ServerKit job tables must be ordinary tables owned by the connected PostgreSQL role.");
    }
    return trustedTables;
}

- (BOOL)enqueueJobNamed:(NSString *)jobName
              arguments:(NSDictionary<NSString *, id> *)arguments
            maxAttempts:(NSUInteger)maxAttempts
                  runAt:(NSDate *)runAt
               priority:(NSInteger)priority
                  error:(NSError **)error {
    if (jobName.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"Durable job name cannot be empty."];
    }

    NSData *jsonData = SKJSONDataWithObject(arguments ?: @{}, 0, error);
    if (jsonData == nil) {
        return NO;
    }
    NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *attempts = [NSString stringWithFormat:@"%lu", (unsigned long)MAX((NSUInteger)1, maxAttempts)];
    NSString *priorityValue = [NSString stringWithFormat:@"%ld", (long)priority];
    NSString *runAtValue = SKPostgresTimestamp(runAt ?: [NSDate date]);

    NSString *sql =
        @"INSERT INTO serverkit.serverkit_jobs "
         "(queue_name, job_name, arguments_json, max_attempts, run_at, priority) "
         "VALUES ($1, $2, $3::jsonb, $4::integer, $5::timestamptz, $6::integer)";
    return [self executeParams:sql
                    parameters:@[ self.queueName, jobName, json, attempts, runAtValue, priorityValue ]
                expectedStatus:SKPGRES_COMMAND_OK
                         error:error] != nil;
}

- (SKDurableJob *)claimNextJobWithWorkerID:(NSString *)workerID error:(NSError **)error {
    NSString *worker = workerID.length > 0 ? workerID : @"serverkit-worker";
    NSString *claimToken = [[NSUUID UUID] UUIDString];
    NSString *leaseSeconds = [NSString stringWithFormat:@"%.3f", MAX(5.0, self.leaseDuration)];
    NSString *sql =
        @"WITH recovered AS ("
         "UPDATE serverkit.serverkit_jobs SET "
          "status = CASE WHEN attempts < max_attempts THEN 'ready' ELSE 'failed' END, "
          "run_at = CASE WHEN attempts < max_attempts THEN now() ELSE run_at END, "
          "failed_at = CASE WHEN attempts < max_attempts THEN NULL ELSE now() END, "
          "last_error = CASE WHEN attempts < max_attempts "
            "THEN 'Worker lease expired; job returned to the queue.' "
            "ELSE 'Worker lease expired after the final attempt.' END, "
          "locked_at = NULL, locked_by = NULL, claim_token = NULL, "
          "lease_expires_at = NULL, updated_at = now() "
         "WHERE queue_name = $1 AND status = 'running' AND lease_expires_at <= now() "
         "RETURNING id, scheduled_execution_id, queue_name, job_name, arguments_json, "
                   "attempts, locked_at, last_error, status"
        "), expired_failures AS ("
         "INSERT INTO serverkit.serverkit_failed_runs "
          "(job_id, scheduled_execution_id, definition_key, queue_name, job_name, "
           "arguments_json, attempts, last_error, started_at, failed_at) "
         "SELECT recovered.id, recovered.scheduled_execution_id, scheduled.definition_key, "
          "recovered.queue_name, recovered.job_name, recovered.arguments_json, "
          "recovered.attempts, recovered.last_error, recovered.locked_at, now() "
         "FROM recovered "
         "LEFT JOIN serverkit.serverkit_scheduled_executions AS scheduled "
          "ON scheduled.id = recovered.scheduled_execution_id "
         "WHERE recovered.status = 'failed' "
         "ON CONFLICT (job_id) DO NOTHING"
        "), recovered_schedules AS ("
         "UPDATE serverkit.serverkit_scheduled_executions AS scheduled SET "
          "status = CASE WHEN recovered.status = 'ready' THEN 'enqueued' ELSE 'failed' END, "
          "failed_at = CASE WHEN recovered.status = 'failed' THEN now() ELSE NULL END, "
          "updated_at = now() "
         "FROM recovered WHERE scheduled.id = recovered.scheduled_execution_id"
        "), candidate AS ("
         "SELECT id FROM serverkit.serverkit_jobs "
         "WHERE queue_name = $1 AND status = 'ready' AND run_at <= now() "
         "ORDER BY priority DESC, run_at ASC, id ASC "
         "FOR UPDATE SKIP LOCKED LIMIT 1"
        ") "
        ", claimed AS ("
        "UPDATE serverkit.serverkit_jobs SET "
         "status = 'running', attempts = attempts + 1, "
         "locked_at = now(), locked_by = $2, claim_token = $3, "
         "lease_expires_at = now() + ($4::double precision * interval '1 second'), "
         "updated_at = now() "
        "WHERE id = (SELECT id FROM candidate) "
        "RETURNING id, claim_token, job_name, arguments_json, attempts, max_attempts"
        "), schedule_update AS ("
        "UPDATE serverkit.serverkit_scheduled_executions SET status = 'running', updated_at = now() "
        "WHERE job_id = (SELECT id FROM claimed)"
        ") "
        "SELECT id::text, claim_token, job_name, arguments_json::text, attempts::text, max_attempts::text FROM claimed";
    PGresult *result = [self executeParams:sql
                                parameters:@[ self.queueName, worker, claimToken, leaseSeconds ]
                            expectedStatus:SKPGRES_TUPLES_OK
                                     error:error];
    if (result == NULL) {
        return nil;
    }

    if (self.libpq->api.ntuples(result) == 0) {
        self.libpq->api.clear(result);
        return nil;
    }

    NSString *jobID = SKStringFromPGValue(self.libpq, result, 0, 0);
    NSString *returnedClaimToken = SKStringFromPGValue(self.libpq, result, 0, 1);
    NSString *name = SKStringFromPGValue(self.libpq, result, 0, 2);
    NSString *json = SKStringFromPGValue(self.libpq, result, 0, 3);
    NSUInteger attempts = (NSUInteger)[SKStringFromPGValue(self.libpq, result, 0, 4) integerValue];
    NSUInteger maxAttempts = (NSUInteger)[SKStringFromPGValue(self.libpq, result, 0, 5) integerValue];
    self.libpq->api.clear(result);

    NSData *jsonData = [json dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    id decoded = SKJSONObjectWithData(jsonData, NULL);
    NSDictionary *arguments = [decoded isKindOfClass:[NSDictionary class]] ? decoded : @{};

    return [[SKDurableJob alloc] initWithJobID:jobID
                                   claimToken:returnedClaimToken
                                         name:name
                                    arguments:arguments
                                     attempts:attempts
                                  maxAttempts:maxAttempts];
}

- (BOOL)renewLeaseForJobID:(NSString *)jobID
                claimToken:(NSString *)claimToken
                     error:(NSError **)error {
    NSString *leaseSeconds = [NSString stringWithFormat:@"%.3f", MAX(5.0, self.leaseDuration)];
    NSString *sql =
        @"WITH renewed AS ("
         "UPDATE serverkit.serverkit_jobs SET "
          "lease_expires_at = now() + ($3::double precision * interval '1 second'), "
          "updated_at = now() "
         "WHERE id = $1::bigint AND status = 'running' AND claim_token = $2 "
          "AND lease_expires_at > now() "
         "RETURNING id"
        ") SELECT COUNT(*)::text FROM renewed";
    return [self executeOwnershipTransition:sql
                                 parameters:@[ jobID ?: @"", claimToken ?: @"", leaseSeconds ]
                                      action:@"renew"
                                       error:error];
}

- (BOOL)markJobCompletedWithID:(NSString *)jobID
                     claimToken:(NSString *)claimToken
                          error:(NSError **)error {
    NSString *sql =
        @"WITH updated AS ("
         "UPDATE serverkit.serverkit_jobs SET status = 'completed', updated_at = now(), "
          "completed_at = now(), locked_at = NULL, locked_by = NULL, claim_token = NULL, "
          "lease_expires_at = NULL "
         "WHERE id = $1::bigint AND status = 'running' AND claim_token = $2 "
         "RETURNING id, scheduled_execution_id, queue_name, job_name, arguments_json, attempts, locked_at"
        "), recorded AS ("
         "INSERT INTO serverkit.serverkit_successful_runs "
          "(job_id, scheduled_execution_id, definition_key, queue_name, job_name, arguments_json, attempts, started_at, completed_at) "
         "SELECT updated.id, updated.scheduled_execution_id, scheduled.definition_key, "
          "updated.queue_name, updated.job_name, updated.arguments_json, updated.attempts, updated.locked_at, now() "
         "FROM updated "
         "LEFT JOIN serverkit.serverkit_scheduled_executions scheduled ON scheduled.id = updated.scheduled_execution_id "
         "ON CONFLICT (job_id) DO NOTHING "
         "RETURNING 1"
        "), schedule_update AS ("
        "UPDATE serverkit.serverkit_scheduled_executions SET status = 'completed', completed_at = now(), updated_at = now() "
        "WHERE id = (SELECT scheduled_execution_id FROM updated) "
        "RETURNING 1"
        ") "
        "SELECT COUNT(*)::text FROM updated";
    return [self executeOwnershipTransition:sql
                                 parameters:@[ jobID ?: @"", claimToken ?: @"" ]
                                      action:@"complete"
                                       error:error];
}

- (BOOL)retryJobWithID:(NSString *)jobID
            claimToken:(NSString *)claimToken
                 runAt:(NSDate *)runAt
          errorMessage:(NSString *)errorMessage
                 error:(NSError **)error {
    NSString *runAtValue = SKPostgresTimestamp(runAt ?: [NSDate date]);
    NSString *message = errorMessage ?: @"";
    NSString *sql =
        @"WITH updated AS ("
         "UPDATE serverkit.serverkit_jobs SET status = 'ready', run_at = $2::timestamptz, "
          "last_error = $3, updated_at = now(), locked_at = NULL, locked_by = NULL, "
          "claim_token = NULL, lease_expires_at = NULL "
         "WHERE id = $1::bigint AND status = 'running' AND claim_token = $4 "
         "RETURNING id"
        ") "
        "SELECT COUNT(*)::text FROM updated";
    return [self executeOwnershipTransition:sql
                                 parameters:@[ jobID ?: @"", runAtValue, message, claimToken ?: @"" ]
                                      action:@"retry"
                                       error:error];
}

- (BOOL)markJobFailedWithID:(NSString *)jobID
                 claimToken:(NSString *)claimToken
               errorMessage:(NSString *)errorMessage
                      error:(NSError **)error {
    NSString *message = errorMessage ?: @"";
    NSString *sql =
        @"WITH updated AS ("
         "UPDATE serverkit.serverkit_jobs SET status = 'failed', last_error = $2, "
          "updated_at = now(), failed_at = now(), locked_at = NULL, locked_by = NULL, "
          "claim_token = NULL, lease_expires_at = NULL "
         "WHERE id = $1::bigint AND status = 'running' AND claim_token = $3 "
         "RETURNING id, scheduled_execution_id, queue_name, job_name, arguments_json, attempts, locked_at, last_error"
        "), recorded AS ("
         "INSERT INTO serverkit.serverkit_failed_runs "
          "(job_id, scheduled_execution_id, definition_key, queue_name, job_name, arguments_json, attempts, last_error, started_at, failed_at) "
         "SELECT updated.id, updated.scheduled_execution_id, scheduled.definition_key, "
          "updated.queue_name, updated.job_name, updated.arguments_json, updated.attempts, updated.last_error, updated.locked_at, now() "
         "FROM updated "
         "LEFT JOIN serverkit.serverkit_scheduled_executions scheduled ON scheduled.id = updated.scheduled_execution_id "
         "ON CONFLICT (job_id) DO NOTHING "
         "RETURNING 1"
        "), schedule_update AS ("
        "UPDATE serverkit.serverkit_scheduled_executions SET status = 'failed', failed_at = now(), updated_at = now() "
        "WHERE id = (SELECT scheduled_execution_id FROM updated) "
        "RETURNING 1"
        ") "
        "SELECT COUNT(*)::text FROM updated";
    return [self executeOwnershipTransition:sql
                                 parameters:@[ jobID ?: @"", message, claimToken ?: @"" ]
                                      action:@"fail"
                                       error:error];
}

- (BOOL)ensureRecurringSchemaWithError:(NSError **)error {
    return [self ensureSchemaWithError:error];
}

- (BOOL)upsertRecurringJobDefinition:(SKRecurringJobDefinition *)definition error:(NSError **)error {
    NSData *jsonData = SKJSONDataWithObject(definition.arguments ?: @{}, 0, error);
    if (jsonData == nil) {
        return NO;
    }
    NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *priority = [NSString stringWithFormat:@"%ld", (long)definition.priority];
    NSString *maxAttempts = [NSString stringWithFormat:@"%lu", (unsigned long)definition.maxAttempts];
    NSString *active = definition.isActive ? @"true" : @"false";
    NSString *sql =
        @"INSERT INTO serverkit.serverkit_job_definitions "
         "(definition_key, job_name, schedule, arguments_json, queue_name, priority, max_attempts, active, source) "
        "VALUES ($1, $2, $3, $4::jsonb, $5, $6::integer, $7::integer, $8::boolean, 'json') "
        "ON CONFLICT (definition_key) DO UPDATE SET "
         "job_name = EXCLUDED.job_name, schedule = EXCLUDED.schedule, "
         "arguments_json = EXCLUDED.arguments_json, queue_name = EXCLUDED.queue_name, "
         "priority = EXCLUDED.priority, max_attempts = EXCLUDED.max_attempts, "
         "active = EXCLUDED.active, source = EXCLUDED.source, updated_at = now()";
    return [self executeParams:sql
                    parameters:@[
        definition.key,
        definition.jobName,
        definition.schedule,
        json,
        definition.queueName,
        priority,
        maxAttempts,
        active
    ]
                expectedStatus:SKPGRES_COMMAND_OK
                         error:error] != nil;
}

- (BOOL)scheduleRecurringJobExecutionForDefinition:(SKRecurringJobDefinition *)definition
                                             runAt:(NSDate *)runAt
                                             error:(NSError **)error {
    NSData *jsonData = SKJSONDataWithObject(definition.arguments ?: @{}, 0, error);
    if (jsonData == nil) {
        return NO;
    }
    NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *runAtValue = SKPostgresTimestamp(runAt ?: [NSDate date]);
    NSString *priority = [NSString stringWithFormat:@"%ld", (long)definition.priority];
    NSString *maxAttempts = [NSString stringWithFormat:@"%lu", (unsigned long)definition.maxAttempts];
    NSString *sql =
        @"WITH execution AS ("
         "INSERT INTO serverkit.serverkit_scheduled_executions "
          "(definition_key, queue_name, job_name, arguments_json, run_at, priority, status) "
         "VALUES ($1, $2, $3, $4::jsonb, $5::timestamptz, $6::integer, 'scheduled') "
         "ON CONFLICT (definition_key, run_at) DO NOTHING "
         "RETURNING id, queue_name, job_name, arguments_json, run_at, priority"
        "), job AS ("
         "INSERT INTO serverkit.serverkit_jobs "
          "(scheduled_execution_id, queue_name, job_name, arguments_json, max_attempts, run_at, priority) "
         "SELECT id, queue_name, job_name, arguments_json, $7::integer, run_at, priority FROM execution "
         "RETURNING id, scheduled_execution_id"
        ") "
        "UPDATE serverkit.serverkit_scheduled_executions "
        "SET status = 'enqueued', job_id = (SELECT id FROM job), enqueued_at = now(), updated_at = now() "
        "WHERE id = (SELECT scheduled_execution_id FROM job)";
    return [self executeParams:sql
                    parameters:@[
        definition.key,
        definition.queueName,
        definition.jobName,
        json,
        runAtValue,
        priority,
        maxAttempts
    ]
                expectedStatus:SKPGRES_COMMAND_OK
                         error:error] != nil;
}

- (BOOL)executeOwnershipTransition:(NSString *)sql
                         parameters:(NSArray<NSString *> *)parameters
                              action:(NSString *)action
                               error:(NSError **)error {
    PGresult *result = [self executeParams:sql
                                parameters:parameters
                            expectedStatus:SKPGRES_TUPLES_OK
                                     error:error];
    if (result == NULL) {
        return NO;
    }

    BOOL changed = self.libpq->api.ntuples(result) > 0 &&
                   [SKStringFromPGValue(self.libpq, result, 0, 0) integerValue] > 0;
    self.libpq->api.clear(result);
    if (!changed && error != NULL) {
        *error = SKPostgresJobStoreError(6,
                                         [NSString stringWithFormat:@"Could not %@ durable job because the claim is stale or missing.",
                                          action ?: @"update"]);
    }
    return changed;
}

- (BOOL)executeCommand:(NSString *)sql error:(NSError **)error {
    if (!SKValidateNoNUL(sql, @"SQL", error)) {
        return NO;
    }
    [self.lock lock];
    PGconn *connection = [self connectedWithError:error];
    if (connection == NULL) {
        [self.lock unlock];
        return NO;
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:SKPostgresJobStoreDefaultQueryTimeout];
    BOOL cancelled = NO;
    PGresult *result = [self executeCommandLockedOnConnection:connection
                                                          sql:sql
                                                     deadline:deadline
                                                 wasCancelled:&cancelled];
    if (cancelled) {
        [self discardConnectionLocked];
        if (error != NULL) {
            *error = SKPostgresJobStoreError(4, @"Postgres job store command exceeded its deadline and was cancelled.");
        }
        if (result != NULL) {
            self.libpq->api.clear(result);
        }
        [self.lock unlock];
        return NO;
    }
    BOOL ok = [self result:result hasStatus:SKPGRES_COMMAND_OK error:error];
    if (result != NULL) {
        self.libpq->api.clear(result);
    }
    [self.lock unlock];
    return ok;
}

- (PGresult *)executeParams:(NSString *)sql
                 parameters:(NSArray<NSString *> *)parameters
             expectedStatus:(int)expectedStatus
                      error:(NSError **)error {
    if (!SKValidateNoNUL(sql, @"SQL", error)) {
        return NULL;
    }
    if (parameters.count > INT_MAX) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(4, @"Postgres parameter count exceeds supported range.");
        }
        return NULL;
    }
    for (NSString *parameter in parameters ?: @[]) {
        if (!SKValidateNoNUL(parameter, @"Postgres text parameter", error)) {
            return NULL;
        }
    }

    [self.lock lock];
    PGconn *connection = [self connectedWithError:error];
    if (connection == NULL) {
        [self.lock unlock];
        return NULL;
    }
    NSUInteger parameterCount = parameters.count;
    const char **values = NULL;
    if (parameterCount > 0) {
        values = calloc(parameterCount, sizeof(char *));
        if (values == NULL) {
            [self.lock unlock];
            if (error != NULL) {
                *error = SKPostgresJobStoreError(4, @"Could not allocate Postgres parameter storage.");
            }
            return NULL;
        }
        for (NSUInteger index = 0; index < parameterCount; index += 1) {
            values[index] = parameters[index].UTF8String;
        }
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:SKPostgresJobStoreDefaultQueryTimeout];
    BOOL cancelled = NO;
    PGresult *result = [self executeParamsLockedOnConnection:connection
                                                         sql:sql
                                                      values:values
                                                       count:(int)parameterCount
                                                    deadline:deadline
                                                wasCancelled:&cancelled];
    free(values);
    if (cancelled) {
        [self discardConnectionLocked];
        if (error != NULL) {
            *error = SKPostgresJobStoreError(4, @"Postgres job store query exceeded its deadline and was cancelled.");
        }
        if (result != NULL) {
            self.libpq->api.clear(result);
        }
        [self.lock unlock];
        return NULL;
    }
    BOOL ok = [self result:result hasStatus:expectedStatus error:error];
    [self.lock unlock];
    if (!ok) {
        if (result != NULL) {
            self.libpq->api.clear(result);
        }
        return NULL;
    }
    return result;
}

- (PGconn *)connectedWithError:(NSError **)error {
    if (!SKValidateNoNUL(self.connectionString, @"Postgres connection string", error)) {
        return NULL;
    }
    BOOL remoteConnection = NO;
    BOOL hasConnectTimeout = NO;
    if (!SKPostgresValidateConnectionStringOptions(self.connectionString, &remoteConnection, &hasConnectTimeout, error)) {
        return NULL;
    }
    if (!SKPostgresValidateNoUnsafeLibPQEnvironment(error)) {
        return NULL;
    }
    if (remoteConnection &&
        (!SKPostgresConnectionStringRequiresVerifiedTLS(self.connectionString) ||
         !SKPostgresConnectionStringHasTrustRoot(self.connectionString))) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(5, @"Remote Postgres job stores require sslmode=verify-full and sslrootcert.");
        }
        return NULL;
    }
    if (self.libpq == nil) {
        self.libpq = [SKLibPQ loadMode:SK_PG_JOB domain:SKPostgresJobStoreErrorDomain
                               unavailable:1 missing:2 error:error];
        if (self.libpq == nil) {
            return NULL;
        }
    }
    if (self.connection == NULL) {
        NSString *effectiveConnectionString = hasConnectTimeout
                                                ? self.connectionString
                                                : SKPostgresConnectionStringByAddingConnectTimeout(self.connectionString);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:SKPostgresJobStoreDefaultQueryTimeout];
        bool timedOut;
        self.connection = sk_pq_connect(&self.libpq->api, effectiveConnectionString.UTF8String,
                                        deadline.timeIntervalSinceNow, &timedOut);
        if (timedOut) {
            if (error != NULL) {
                *error = SKPostgresJobStoreError(
                    3,
                    @"Postgres job store connection exceeded its deadline.");
            }
            [self discardConnectionLocked];
            return NULL;
        }
    }
    if (self.connection == NULL || self.libpq->api.status(self.connection) != SKConnectionOK) {
        NSString *message = self.connection == NULL
                              ? @"Could not create Postgres connection."
                              : SKStringFromCString(self.libpq->api.errorMessage(self.connection));
        if (error != NULL) {
            *error = [NSError errorWithDomain:SKPostgresJobStoreErrorDomain
                                         code:3
                                     userInfo:@{ NSLocalizedDescriptionKey: message }];
        }
        if (self.connection != NULL) {
            self.libpq->api.finish(self.connection);
            self.connection = NULL;
        }
        self.sessionInitialized = NO;
        return NULL;
    }
    if (self.connection && self.libpq->api.setNonblocking(self.connection, 1) != 0) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(
                3,
                @"Could not enable nonblocking PostgreSQL job-store I/O.");
        }
        [self discardConnectionLocked];
        return NULL;
    }
    if (remoteConnection && self.libpq->api.sslInUse(self.connection) != 1) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(5, @"Remote Postgres job store did not negotiate TLS.");
        }
        self.libpq->api.finish(self.connection);
        self.connection = NULL;
        self.sessionInitialized = NO;
        return NULL;
    }
    if (![self initializeSessionWithError:error]) {
        return NULL;
    }
    return self.connection;
}

- (BOOL)initializeSessionWithError:(NSError **)error {
    if (self.sessionInitialized) {
        return YES;
    }
    NSArray<NSString *> *commands = @[
        @"SET search_path = pg_catalog",
        @"SET statement_timeout = 10000",
        @"SET lock_timeout = 5000",
        @"SET idle_in_transaction_session_timeout = 10000"
    ];
    for (NSString *command in commands) {
        BOOL cancelled = NO;
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:SKPostgresJobStoreDefaultQueryTimeout];
        PGresult *result = [self executeCommandLockedOnConnection:self.connection
                                                              sql:command
                                                         deadline:deadline
                                                     wasCancelled:&cancelled];
        if (cancelled) {
            [self discardConnectionLocked];
            if (error != NULL) {
                *error = SKPostgresJobStoreError(4, @"Postgres job store session initialization exceeded its deadline and was cancelled.");
            }
            if (result != NULL) {
                self.libpq->api.clear(result);
            }
            return NO;
        }
        BOOL ok = [self result:result hasStatus:SKPGRES_COMMAND_OK error:error];
        if (result != NULL) {
            self.libpq->api.clear(result);
        }
        if (!ok) {
            return NO;
        }
    }
    self.sessionInitialized = YES;
    return YES;
}

- (PGresult *)executeCommandLockedOnConnection:(PGconn *)connection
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

- (PGresult *)finishNonblockingQueryOnConnection:(PGconn *)connection
                                             sent:(int)sent
                                         deadline:(NSDate *)deadline
                                     wasCancelled:(BOOL *)wasCancelled {
    bool cancelled = false;
    PGresult *result = NULL;
    if (sent != 1 || !sk_pq_drain(&self.libpq->api, connection, deadline.timeIntervalSinceNow,
                                  &result, &cancelled)) {
        [self discardConnectionLocked];
    }
    if (wasCancelled) *wasCancelled = cancelled;
    return result;
}

- (void)discardConnectionLocked {
    if (self.connection != NULL) {
        self.libpq->api.finish(self.connection);
        self.connection = NULL;
    }
    self.sessionInitialized = NO;
}

- (BOOL)result:(PGresult *)result hasStatus:(int)expectedStatus error:(NSError **)error {
    if (result != NULL && self.libpq->api.resultStatus(result) == expectedStatus) {
        return YES;
    }
    NSString *message = self.connection == NULL
                          ? @"Postgres command failed."
                          : SKStringFromCString(self.libpq->api.errorMessage(self.connection));
    if (error != NULL) {
        *error = [NSError errorWithDomain:SKPostgresJobStoreErrorDomain
                                     code:4
                                 userInfo:@{ NSLocalizedDescriptionKey: message }];
    }
    return NO;
}

static NSString *SKStringFromCString(const char *string) {
    if (string == NULL) {
        return @"";
    }
    return [NSString stringWithUTF8String:string] ?: @"";
}

static NSError *SKPostgresJobStoreError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:SKPostgresJobStoreErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Postgres job store error." }];
}

static BOOL SKStringContainsNUL(NSString *string) {
    for (NSUInteger index = 0; index < string.length; index += 1) {
        if ([string characterAtIndex:index] == 0) {
            return YES;
        }
    }
    return NO;
}

static BOOL SKValidateNoNUL(NSString *string, NSString *label, NSError **error) {
    if (!SKStringContainsNUL(string ?: @"")) {
        return YES;
    }
    if (error != NULL) {
        *error = SKPostgresJobStoreError(4,
                                         [NSString stringWithFormat:@"%@ cannot contain embedded NUL characters.",
                                          label ?: @"Value"]);
    }
    return NO;
}

static BOOL SKPostgresHostIsLocal(NSString *host) {
    NSString *value = host.lowercaseString ?: @"";
    return value.length == 0 ||
           [value hasPrefix:@"/"] ||
           [value isEqualToString:@"localhost"] ||
           [value isEqualToString:@"127.0.0.1"] ||
           [value isEqualToString:@"::1"];
}

static BOOL SKPostgresConnectionStringUsesRemoteHost(NSString *connectionString) {
    NSString *host = SKPostgresConnectionOptionValue(connectionString, @"host");
    NSString *hostaddr = SKPostgresConnectionOptionValue(connectionString, @"hostaddr");
    if (hostaddr.length > 0 && !SKPostgresHostIsLocal(hostaddr)) {
        return YES;
    }
    return !SKPostgresHostIsLocal(host);
}

static BOOL SKPostgresConnectionStringRequiresVerifiedTLS(NSString *connectionString) {
    return [SKPostgresConnectionOptionValue(connectionString, @"sslmode").lowercaseString isEqualToString:@"verify-full"];
}

static BOOL SKPostgresConnectionStringHasTrustRoot(NSString *connectionString) {
    NSString *sslrootcert = SKPostgresConnectionOptionValue(connectionString, @"sslrootcert");
    return sslrootcert.length > 0;
}

static BOOL SKPostgresConnectionStringHasConnectTimeout(NSString *connectionString) {
    return SKPostgresConnectionOptionValue(connectionString, @"connect_timeout").length > 0;
}

static BOOL SKPostgresConnectionStringUsesService(NSString *connectionString) {
    return SKPostgresConnectionOptionValue(connectionString, @"service").length > 0;
}

static BOOL SKPostgresValidateNoUnsafeLibPQEnvironment(NSError **error) {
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
                *error = SKPostgresJobStoreError(5,
                                                 [NSString stringWithFormat:@"Postgres job stores cannot use implicit libpq environment option %@. Put endpoint and TLS settings in the connection string.",
                                                  name]);
            }
            return NO;
        }
    }
    return YES;
}

static BOOL SKPostgresValidateConnectionStringOptions(NSString *connectionString,
                                                      BOOL *remoteConnection,
                                                      BOOL *hasConnectTimeout,
                                                      NSError **error) {
    NSArray<NSString *> *guardedOptions = @[ @"host", @"hostaddr", @"sslmode", @"sslrootcert", @"connect_timeout" ];
    for (NSString *option in guardedOptions) {
        if (SKPostgresConnectionStringHasDuplicateOption(connectionString, option)) {
            if (error != NULL) {
                *error = SKPostgresJobStoreError(4,
                                                 [NSString stringWithFormat:@"Postgres connection string cannot repeat security-sensitive option '%@'.",
                                                  option]);
            }
            return NO;
        }
    }
    if (SKPostgresConnectionStringUsesService(connectionString)) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(5,
                                             @"Postgres job store connection strings cannot use service=. Put endpoint and TLS settings directly in the connection string.");
        }
        return NO;
    }
    if (SKPostgresConnectionStringUsesMultipleHosts(connectionString)) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(
                5,
                @"Postgres multi-host connection strings are not supported. Configure one explicit endpoint.");
        }
        return NO;
    }

    BOOL timeoutPresent = SKPostgresConnectionStringHasConnectTimeout(connectionString);
    if (timeoutPresent && !SKPostgresConnectionStringConnectTimeoutIsValid(connectionString)) {
        if (error != NULL) {
            *error = SKPostgresJobStoreError(4, @"Postgres connect_timeout must be between 1 and 3600 seconds.");
        }
        return NO;
    }

    if (remoteConnection != NULL) {
        *remoteConnection = SKPostgresConnectionStringUsesRemoteHost(connectionString);
    }
    if (hasConnectTimeout != NULL) {
        *hasConnectTimeout = timeoutPresent;
    }
    return YES;
}

static BOOL SKPostgresConnectionStringHasDuplicateOption(NSString *connectionString, NSString *name) {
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
    return SKPostgresKeywordConnectionStringOptionCount(connectionString, name) > 1;
}

static BOOL SKPostgresConnectionStringUsesMultipleHosts(NSString *connectionString) {
    NSString *host = SKPostgresConnectionOptionValue(connectionString, @"host");
    NSString *hostaddr = SKPostgresConnectionOptionValue(connectionString, @"hostaddr");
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

static NSUInteger SKPostgresKeywordConnectionStringOptionCount(NSString *connectionString, NSString *name) {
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

static BOOL SKPostgresConnectionStringConnectTimeoutIsValid(NSString *connectionString) {
    NSString *value = SKPostgresConnectionOptionValue(connectionString, @"connect_timeout");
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

static NSString *SKPostgresConnectionStringByAddingConnectTimeout(NSString *connectionString) {
    if (SKPostgresConnectionStringHasConnectTimeout(connectionString)) {
        return connectionString;
    }
    NSString *lowercase = connectionString.lowercaseString;
    if ([lowercase hasPrefix:@"postgres://"] || [lowercase hasPrefix:@"postgresql://"]) {
        NSString *separator = [connectionString rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&";
        return [connectionString stringByAppendingFormat:@"%@connect_timeout=5", separator];
    }
    return [connectionString stringByAppendingString:@" connect_timeout=5"];
}

static NSString *SKPostgresConnectionOptionValue(NSString *connectionString, NSString *name) {
    NSString *lowercase = connectionString.lowercaseString;
    if ([lowercase hasPrefix:@"postgres://"] || [lowercase hasPrefix:@"postgresql://"]) {
        NSURLComponents *components = [NSURLComponents componentsWithString:connectionString];
        NSString *queryValue = SKPostgresURIQueryValue(components, name);
        if (queryValue.length > 0) {
            return queryValue;
        }
        if ([name isEqualToString:@"host"]) {
            return components.host ?: @"";
        }
        return @"";
    }

    return SKPostgresKeywordConnectionStringOptionValue(connectionString, name);
}

static NSString *SKPostgresKeywordConnectionStringOptionValue(NSString *connectionString, NSString *name) {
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

static NSString *SKPostgresURIQueryValue(NSURLComponents *components, NSString *name) {
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        if ([item.name.lowercaseString isEqualToString:name]) {
            return item.value ?: @"";
        }
    }
    return @"";
}

static NSString *SKStringFromPGValue(SKLibPQ *libpq, PGresult *result, int row, int column) {
    return SKStringFromCString(libpq->api.getvalue(result, row, column));
}

static NSString *SKPostgresTimestamp(NSDate *date) {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    return [formatter stringFromDate:date];
}

@end
