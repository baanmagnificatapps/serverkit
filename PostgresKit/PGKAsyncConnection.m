#include "ServerKitCore/pool.h"
#import "../Platform/SKPlatform.h"
#import "../Platform/SKLibPQ.h"
#import "PGKAsyncConnection.h"

#import "PGKConnection.h"

#import <limits.h>
#import <math.h>

static const int PGKAsyncCommandOK = 1;
static const int PGKAsyncTuplesOK = 2;
static const int PGKAsyncSingleTuple = 9;

typedef NS_ENUM(NSUInteger, PGKAsyncPhase) {
    PGKAsyncPhaseIdle,
    PGKAsyncPhaseConnecting,
    PGKAsyncPhaseSessionFlushing,
    PGKAsyncPhaseSessionReading,
    PGKAsyncPhaseQueryFlushing,
    PGKAsyncPhaseQueryReading,
    PGKAsyncPhaseResetFlushing,
    PGKAsyncPhaseResetReading,
    PGKAsyncPhaseClosed
};

static NSError *PGKAsyncError(PGKConnectionErrorCode code, NSString *message) {
    return [NSError errorWithDomain:PGKConnectionErrorDomain code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Postgres error."}];
}

@interface PGKAsyncRequest : NSObject
@property (nonatomic, copy) NSString *sql;
@property (nonatomic, copy) NSArray *parameters;
@property (nonatomic, strong) NSDate *deadline;
@property (nonatomic, copy) PGKAsyncQueryCompletion completion;
@property (nonatomic, strong) PGKAsyncQuery *operation;
@end
@implementation PGKAsyncRequest
@end

@interface PGKAsyncQuery ()
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, copy) dispatch_block_t cancellation;
@property (atomic, assign, readwrite, getter=isCancelled) BOOL cancelled;
@end

@implementation PGKAsyncQuery
- (instancetype)init { self = [super init]; if (self) _lock = [[NSLock alloc] init]; return self; }
- (void)cancel {
    [self.lock lock];
    if (self.cancelled) { [self.lock unlock]; return; }
    self.cancelled = YES;
    dispatch_block_t block = self.cancellation;
    self.cancellation = nil;
    [self.lock unlock];
    if (block) block();
}
- (void)finish {
    [self.lock lock]; self.cancellation = nil; [self.lock unlock];
}
@end

static BOOL PGKAsyncHasNUL(NSString *s) {
    for (NSUInteger index = 0; index < s.length; index++) if ([s characterAtIndex:index] == 0) return YES;
    return NO;
}
static BOOL PGKAsyncSchemaValid(NSString *s) {
    if (s.length == 0 || s.length > 63 || [s.lowercaseString hasPrefix:@"pg_"] || [s.lowercaseString isEqual:@"information_schema"]) return NO;
    NSCharacterSet *first = [NSCharacterSet characterSetWithCharactersInString:@"_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"];
    NSCharacterSet *rest = [NSCharacterSet characterSetWithCharactersInString:@"_ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"];
    return [first characterIsMember:[s characterAtIndex:0]] && [s rangeOfCharacterFromSet:[rest invertedSet]].location == NSNotFound;
}
static BOOL PGKAsyncLocalHost(NSString *host) {
    NSString *h = host.lowercaseString ?: @"";
    return h.length == 0 || [h isEqual:@"localhost"] || [h isEqual:@"127.0.0.1"] || [h isEqual:@"::1"] || [h hasPrefix:@"/"];
}

@interface PGKAsyncConnection ()
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_queue_t stateQueue;
@property (nonatomic, strong) NSMutableArray<PGKAsyncRequest *> *requests;
@property (nonatomic, strong) PGKAsyncRequest *current;
@property (nonatomic, strong) SKLibPQ *libpq;
@property (nonatomic, assign) PGconn *connection;
@property (nonatomic, assign) PGresult *lastResult;
@property (nonatomic, assign) BOOL resultFailed;
@property (nonatomic, strong) NSMutableArray<DBKRow *> *resultRows;
@property (nonatomic, assign) NSUInteger resultBytes;
@property (nonatomic, strong) DBKResult *pendingResult;
@property (nonatomic, assign) BOOL remote;
@property (nonatomic, copy) NSString *effectiveConnectionString;
@property (nonatomic, assign) BOOL discardingSession;
@property (nonatomic, assign) PGKAsyncPhase phase;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_source_t ioSource;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_source_t timerSource;
@property (atomic, assign, readwrite, getter=isHealthy) BOOL healthy;
@property (atomic, assign, readwrite) NSUInteger pendingQueryCount;
@end

@implementation PGKAsyncConnection

- (instancetype)initWithConnectionString:(NSString *)connectionString {
    return [self initWithConnectionString:connectionString applicationSchema:@"public"];
}

- (instancetype)initWithConnectionString:(NSString *)connectionString applicationSchema:(NSString *)schema {
    if (PGKAsyncHasNUL(connectionString) || !PGKAsyncSchemaValid(schema)) {
        [NSException raise:NSInvalidArgumentException format:@"Async Postgres requires a NUL-free URI and a safe application schema."];
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:connectionString];
    if (!components || (![[components.scheme lowercaseString] isEqual:@"postgres"] && ![[components.scheme lowercaseString] isEqual:@"postgresql"]) ||
        components.host.length == 0 || [components.host containsString:@","]) {
        [NSException raise:NSInvalidArgumentException format:@"Async Postgres requires one explicit postgres:// or postgresql:// host."];
    }
    NSArray *guarded = @[@"host", @"hostaddr", @"sslmode", @"sslrootcert", @"connect_timeout", @"service"];
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in components.queryItems ?: @[]) {
        NSString *name = item.name.lowercaseString;
        if ([guarded containsObject:name]) { counts[name] = @([counts[name] unsignedIntegerValue] + 1); values[name] = item.value ?: @""; }
    }
    for (NSString *name in guarded) if ([counts[name] unsignedIntegerValue] > 1) {
        [NSException raise:NSInvalidArgumentException format:@"Postgres security option %@ may appear only once.", name];
    }
    if ([counts[@"service"] unsignedIntegerValue] || [counts[@"host"] unsignedIntegerValue] || [counts[@"hostaddr"] unsignedIntegerValue]) {
        [NSException raise:NSInvalidArgumentException format:@"Put the single endpoint in the Postgres URI authority; service and host overrides are rejected."];
    }
    BOOL remote = !PGKAsyncLocalHost(components.host);
    if (remote && (![values[@"sslmode"] isEqual:@"verify-full"] || [values[@"sslrootcert"] length] == 0)) {
        [NSException raise:NSInvalidArgumentException format:@"Remote async Postgres requires sslmode=verify-full and sslrootcert."];
    }
    for (NSString *name in @[@"PGHOST", @"PGHOSTADDR", @"PGSSLMODE", @"PGSERVICE", @"PGSERVICEFILE", @"PGSYSCONFDIR"]) {
        if ([SKProcessEnvironment()[name] length]) {
            [NSException raise:NSInvalidArgumentException format:@"Implicit libpq environment option %@ is not allowed.", name];
        }
    }
    self = [super init];
    if (self) {
        _connectionString = [connectionString copy]; _applicationSchema = [schema copy]; _remote = remote;
        _stateQueue = dispatch_queue_create("com.serverkit.postgres.async", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_stateQueue, (__bridge const void *)self, (__bridge void *)self, NULL);
        _requests = [NSMutableArray array]; _maximumPendingQueries = 128; _connectTimeout = 5;
        _statementTimeout = 10; _lockTimeout = 5; _idleInTransactionSessionTimeout = 10;
        _maximumResultRows = 10000; _maximumResultBytes = 16 * 1024 * 1024;
        _callbackQueue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0); _healthy = YES; _phase = PGKAsyncPhaseIdle;
        _effectiveConnectionString = components.string;
    }
    return self;
}

- (PGKAsyncQuery *)execute:(NSString *)sql parameters:(NSArray *)parameters completion:(PGKAsyncQueryCompletion)completion {
    return [self execute:sql parameters:parameters deadline:[NSDate dateWithTimeIntervalSinceNow:MAX(0.001, self.statementTimeout)] completion:completion];
}

- (PGKAsyncQuery *)execute:(NSString *)sql parameters:(NSArray *)parameters deadline:(NSDate *)deadline completion:(PGKAsyncQueryCompletion)completion {
    PGKAsyncQuery *operation = [[PGKAsyncQuery alloc] init];
    if (!completion) return operation;
    if (sql.length == 0 || PGKAsyncHasNUL(sql) || parameters.count > INT_MAX) {
        dispatch_async(self.callbackQueue, ^{ completion(nil, PGKAsyncError(PGKConnectionErrorInvalidInput, @"SQL and parameters are invalid.")); }); return operation;
    }
    NSMutableArray *safe = [NSMutableArray arrayWithCapacity:parameters.count];
    for (id value in parameters ?: @[]) {
        if (value == NSNull.null) [safe addObject:value];
        else { NSString *s = [value description] ?: @""; if (PGKAsyncHasNUL(s)) {
            dispatch_async(self.callbackQueue, ^{ completion(nil, PGKAsyncError(PGKConnectionErrorInvalidInput, @"Postgres text parameters cannot contain NUL bytes.")); }); return operation;
        } [safe addObject:s]; }
    }
    PGKAsyncRequest *request = [[PGKAsyncRequest alloc] init]; request.sql = sql; request.parameters = safe;
    request.deadline = deadline ?: [NSDate distantFuture]; request.completion = completion; request.operation = operation;
    __weak typeof(self) weakSelf = self; __weak PGKAsyncRequest *weakRequest = request;
    operation.cancellation = ^{
        typeof(self) self = weakSelf; PGKAsyncRequest *request = weakRequest;
        if (!self || !request) return;
        dispatch_async(self.stateQueue, ^{ [self cancelRequest:request]; });
    };
    dispatch_async(self.stateQueue, ^{
        if (self.phase == PGKAsyncPhaseClosed) { [self callback:request result:nil error:PGKAsyncError(PGKConnectionErrorPoolStateInvalid, @"Postgres connection is closed.")]; return; }
        if (self.requests.count + (self.current ? 1 : 0) >= self.maximumPendingQueries) {
            [self callback:request result:nil error:PGKAsyncError(PGKConnectionErrorPoolExhausted, @"Async Postgres queue is full.")]; return;
        }
        [self.requests addObject:request]; self.pendingQueryCount += 1; [self startNext];
    });
    return operation;
}

- (void)startNext {
    if (self.current || self.requests.count == 0 || self.phase == PGKAsyncPhaseClosed) return;
    self.current = self.requests.firstObject; [self.requests removeObjectAtIndex:0];
    if (self.current.deadline.timeIntervalSinceNow <= 0) { [self failCurrent:PGKAsyncError(PGKConnectionErrorQueryCancelled, @"Postgres query deadline expired.") reset:NO]; return; }
    [self armTimer];
    if (!self.connection) { [self beginConnect]; return; }
    [self beginUserQuery];
}

- (void)beginConnect {
    NSError *error = nil;
    if (!self.libpq) self.libpq = [SKLibPQ loadMode:SK_PG_ASYNC domain:PGKConnectionErrorDomain
                               unavailable:PGKConnectionErrorLibPQUnavailable
                                   missing:PGKConnectionErrorMissingLibPQSymbol error:&error];
    if (!self.libpq) { [self failCurrent:error reset:NO]; return; }
    NSURLComponents *components = [NSURLComponents componentsWithString:self.connectionString];
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray array];
    for (NSURLQueryItem *item in components.queryItems ?: @[])
        if (![item.name.lowercaseString isEqual:@"connect_timeout"]) [items addObject:item];
    [items addObject:[NSURLQueryItem queryItemWithName:@"connect_timeout"
                                                 value:[NSString stringWithFormat:@"%lu", (unsigned long)MAX(1, ceil(self.connectTimeout))]]];
    components.queryItems = items;
    self.effectiveConnectionString = components.string;
    self.connection = self.libpq->api.connectStart(self.effectiveConnectionString.UTF8String);
    if (!self.connection) { [self failCurrent:PGKAsyncError(PGKConnectionErrorConnectionFailed, @"Could not start Postgres connection.") reset:YES]; return; }
    self.phase = PGKAsyncPhaseConnecting; [self driveConnect];
}

- (void)driveConnect {
    sk_pg_step status = sk_pq_handshake(&self.libpq->api, self.connection, self.remote);
    if (status == SK_PG_READ || status == SK_PG_WRITE) {
        [self waitForRead:status == SK_PG_READ];
        return;
    }
    if (status == SK_PG_ERROR) {
        [self failCurrent:[self connectionError:@"Postgres connection failed."] reset:YES]; return;
    }
    if (status == SK_PG_NO_TLS) {
        [self failCurrent:PGKAsyncError(PGKConnectionErrorInsecureConfiguration, @"Remote Postgres did not negotiate TLS.") reset:YES]; return;
    }
    self.healthy = YES; [self beginSessionSetup];
}

- (void)beginSessionSetup {
    NSString *sql = [NSString stringWithFormat:@"SET search_path = \"%@\"; SET statement_timeout = %.0f; SET lock_timeout = %.0f; SET idle_in_transaction_session_timeout = %.0f",
                     self.applicationSchema, self.statementTimeout * 1000, self.lockTimeout * 1000, self.idleInTransactionSessionTimeout * 1000];
    if (self.libpq->api.sendQuery(self.connection, sql.UTF8String) != 1) { [self failCurrent:[self connectionError:@"Could not initialize Postgres session."] reset:YES]; return; }
    self.phase = PGKAsyncPhaseSessionFlushing; [self driveFlush];
}

- (void)beginUserQuery {
    NSUInteger count = self.current.parameters.count;
    const char **values = count ? calloc(count, sizeof(char *)) : NULL;
    if (count && !values) {
        [self failCurrent:PGKAsyncError(PGKConnectionErrorQueryFailed, @"Cannot allocate query parameters.") reset:YES];
        return;
    }
    for (NSUInteger i = 0; i < count; i++) values[i] = self.current.parameters[i] == NSNull.null ? NULL : [self.current.parameters[i] UTF8String];
    int sent = self.libpq->api.sendQueryParams(self.connection, self.current.sql.UTF8String, (int)count, NULL, values, NULL, NULL, 0);
    free(values);
    if (sent != 1) { [self failCurrent:[self connectionError:@"Could not send Postgres query."] reset:YES]; return; }
    if (self.libpq->api.setSingleRowMode(self.connection) != 1) {
        [self failCurrent:PGKAsyncError(PGKConnectionErrorQueryFailed, @"Could not enable bounded Postgres result streaming.") reset:YES];
        return;
    }
    self.resultRows = [NSMutableArray array];
    self.resultBytes = 0;
    self.phase = PGKAsyncPhaseQueryFlushing; [self driveFlush];
}

- (void)beginSessionReset {
    self.discardingSession = NO;
    if (self.libpq->api.sendQuery(self.connection, "ROLLBACK") != 1) {
        [self failCurrent:[self connectionError:@"Could not reset Postgres session."] reset:YES]; return;
    }
    self.phase = PGKAsyncPhaseResetFlushing; [self driveFlush];
}

- (void)driveFlush {
    sk_pg_step status = sk_pq_flush(&self.libpq->api, self.connection);
    if (status == SK_PG_WRITE) { [self waitForRead:NO]; return; }
    if (status == SK_PG_ERROR) { [self failCurrent:[self connectionError:@"Postgres write failed."] reset:YES]; return; }
    if (self.phase == PGKAsyncPhaseSessionFlushing) self.phase = PGKAsyncPhaseSessionReading;
    else if (self.phase == PGKAsyncPhaseResetFlushing) self.phase = PGKAsyncPhaseResetReading;
    else self.phase = PGKAsyncPhaseQueryReading;
    [self driveRead];
}

- (void)driveRead {
    bool consume = true;
    for (;;) {
        PGresult *next;
        sk_pg_step step = sk_pq_next(&self.libpq->api, self.connection, consume, &next);
        consume = false;
        if (step == SK_PG_ERROR) {
            [self failCurrent:[self connectionError:@"Postgres read failed."] reset:YES];
            return;
        }
        if (step == SK_PG_READ) { [self waitForRead:YES]; return; }
        if (step == SK_PG_DONE) {
            if (self.phase == PGKAsyncPhaseSessionReading) {
                if (self.resultFailed) { [self failCurrent:[self connectionError:@"Postgres session setup failed."] reset:YES]; return; }
                [self clearLastResult];
                if (self.pendingResult) { DBKResult *result = self.pendingResult; self.pendingResult = nil; [self completeCurrent:result]; }
                else [self beginUserQuery];
                return;
            }
            if (self.phase == PGKAsyncPhaseResetReading) {
                if (self.resultFailed) { [self failCurrent:[self connectionError:@"Postgres session reset failed."] reset:YES]; return; }
                [self clearLastResult];
                if (!self.discardingSession) {
                    self.discardingSession = YES;
                    if (self.libpq->api.sendQuery(self.connection, "DISCARD ALL") != 1) {
                        [self failCurrent:[self connectionError:@"Could not discard Postgres session state."] reset:YES];
                        return;
                    }
                    self.phase = PGKAsyncPhaseResetFlushing;
                    [self driveFlush];
                    return;
                }
                [self beginSessionSetup]; return;
            }
            NSError *error = nil; DBKResult *result = [self resultFromPGResult:self.lastResult error:&error];
            [self clearLastResult];
            if (!result) { [self failCurrent:error reset:YES]; return; }
            self.pendingResult = result; [self beginSessionReset]; return;
        }
        int status = self.libpq->api.resultStatus(next);
        if (self.phase == PGKAsyncPhaseQueryReading && status == PGKAsyncSingleTuple) {
            NSError *rowError = nil;
            if (![self appendRowsFromPGResult:next error:&rowError]) {
                self.libpq->api.clear(next); [self failCurrent:rowError reset:YES]; return;
            }
            self.libpq->api.clear(next);
        } else {
            if (status != PGKAsyncCommandOK && status != PGKAsyncTuplesOK) self.resultFailed = YES;
            [self clearLastResult]; self.lastResult = next;
        }
    }
}

- (void)waitForRead:(BOOL)read {
    [self cancelIOSource];
    int fd = self.libpq->api.socket(self.connection);
    if (fd < 0) { [self failCurrent:PGKAsyncError(PGKConnectionErrorConnectionFailed, @"Postgres socket is unavailable.") reset:YES]; return; }
    self.ioSource = dispatch_source_create(read ? DISPATCH_SOURCE_TYPE_READ : DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)fd, 0, self.stateQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(self.ioSource, ^{
        typeof(self) self = weakSelf; if (!self) return; [self cancelIOSource];
        if (self.phase == PGKAsyncPhaseConnecting) [self driveConnect];
        else if (self.phase == PGKAsyncPhaseSessionFlushing || self.phase == PGKAsyncPhaseQueryFlushing || self.phase == PGKAsyncPhaseResetFlushing) [self driveFlush];
        else [self driveRead];
    });
    dispatch_resume(self.ioSource);
}

- (void)armTimer {
    [self cancelTimer]; NSTimeInterval delay = self.current.deadline.timeIntervalSinceNow;
    self.timerSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.stateQueue);
    dispatch_source_set_timer(self.timerSource, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, delay) * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, NSEC_PER_MSEC * 10);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(self.timerSource, ^{ [weakSelf failCurrent:PGKAsyncError(PGKConnectionErrorQueryCancelled, @"Postgres query exceeded its deadline.") reset:YES]; });
    dispatch_resume(self.timerSource);
}

- (DBKResult *)resultFromPGResult:(PGresult *)result error:(NSError **)error {
    int status = result ? self.libpq->api.resultStatus(result) : 0;
    if (self.resultFailed || (status != PGKAsyncCommandOK && status != PGKAsyncTuplesOK)) {
        if (error) *error = [self connectionError:@"Postgres query failed."]; return nil;
    }
    if (status == PGKAsyncCommandOK) {
        NSString *count = self.libpq->api.cmdTuples(result) ? [NSString stringWithUTF8String:self.libpq->api.cmdTuples(result)] : @"";
        return [[DBKResult alloc] initWithRows:@[] rowsAffected:count.length ? count.integerValue : -1];
    }
    if (![self appendRowsFromPGResult:result error:error]) return nil;
    return [[DBKResult alloc] initWithRows:self.resultRows ?: @[] rowsAffected:(NSInteger)self.resultRows.count];
}

- (BOOL)appendRowsFromPGResult:(PGresult *)result error:(NSError **)error {
    int rows = self.libpq->api.ntuples(result), fields = self.libpq->api.nfields(result);
    if (rows < 0 || fields < 0 || (NSUInteger)rows > self.maximumResultRows - MIN(self.resultRows.count, self.maximumResultRows)) {
        if (error) *error = PGKAsyncError(PGKConnectionErrorQueryFailed, @"Postgres result row limit exceeded.");
        return NO;
    }
    for (int r = 0; r < rows; r++) { NSMutableDictionary *values = [NSMutableDictionary dictionary];
        for (int f = 0; f < fields; f++) { const char *rawName = self.libpq->api.fname(result, f); if (!rawName) continue;
            NSString *name = [NSString stringWithUTF8String:rawName] ?: @""; id value = NSNull.null;
            NSUInteger nameBytes = strlen(rawName);
            int rawLength = self.libpq->api.getisnull(result, r, f) ? 0 : self.libpq->api.getlength(result, r, f);
            if (rawLength < 0 || self.resultBytes > self.maximumResultBytes ||
                nameBytes > self.maximumResultBytes - self.resultBytes) {
                if (error) *error = PGKAsyncError(PGKConnectionErrorQueryFailed, @"Postgres result byte limit exceeded.");
                return NO;
            }
            self.resultBytes += nameBytes;
            if ((NSUInteger)rawLength > self.maximumResultBytes - self.resultBytes) {
                if (error) *error = PGKAsyncError(PGKConnectionErrorQueryFailed, @"Postgres result byte limit exceeded.");
                return NO;
            }
            self.resultBytes += (NSUInteger)rawLength;
            if (!self.libpq->api.getisnull(result, r, f)) {
                const char *raw = self.libpq->api.getvalue(result, r, f);
                NSString *text = raw ? [[NSString alloc] initWithBytes:raw length:(NSUInteger)rawLength encoding:NSUTF8StringEncoding] : @"";
                if (!text) {
                    if (error) *error = PGKAsyncError(PGKConnectionErrorQueryFailed, @"Postgres returned invalid UTF-8 text data.");
                    return NO;
                }
                value = text;
            }
            if (name.length) values[name] = value;
        }
        [self.resultRows addObject:[[DBKRow alloc] initWithValues:values]];
    }
    return YES;
}

- (NSError *)connectionError:(NSString *)fallback {
    NSString *message = self.connection && self.libpq->api.errorMessage(self.connection) ? [NSString stringWithUTF8String:self.libpq->api.errorMessage(self.connection)] : fallback;
    return PGKAsyncError(PGKConnectionErrorQueryFailed, message.length ? message : fallback);
}
- (void)completeCurrent:(DBKResult *)result { PGKAsyncRequest *r = self.current; [self finishCurrent]; [self callback:r result:result error:nil]; [self startNext]; }
- (void)cancelRequest:(PGKAsyncRequest *)request {
    if (request == self.current) {
        [self failCurrent:PGKAsyncError(PGKConnectionErrorQueryCancelled, @"Postgres query was cancelled.") reset:YES];
        return;
    }
    NSUInteger index = [self.requests indexOfObjectIdenticalTo:request];
    if (index == NSNotFound) return;
    [self.requests removeObjectAtIndex:index];
    self.pendingQueryCount -= MIN(self.pendingQueryCount, (NSUInteger)1);
    [self callback:request result:nil error:PGKAsyncError(PGKConnectionErrorQueryCancelled, @"Postgres query was cancelled.")];
}
- (void)failCurrent:(NSError *)error reset:(BOOL)reset {
    if (!self.current) return; PGKAsyncRequest *r = self.current; if (reset) [self resetConnection]; [self finishCurrent];
    [self callback:r result:nil error:error]; [self startNext];
}
- (void)finishCurrent {
    [self cancelIOSource]; [self cancelTimer]; [self clearLastResult]; self.resultFailed = NO;
    [self.current.operation finish]; self.resultRows = nil; self.resultBytes = 0; self.pendingResult = nil; self.current = nil;
    self.pendingQueryCount -= MIN(self.pendingQueryCount, (NSUInteger)1); if (self.phase != PGKAsyncPhaseClosed) self.phase = PGKAsyncPhaseIdle;
}
- (void)callback:(PGKAsyncRequest *)request result:(DBKResult *)result error:(NSError *)error {
    dispatch_async(self.callbackQueue, ^{ request.completion(result, error); });
}
- (void)clearLastResult { if (self.lastResult) { self.libpq->api.clear(self.lastResult); self.lastResult = NULL; } }
- (void)cancelIOSource { if (self.ioSource) { dispatch_source_cancel(self.ioSource); SKDispatchRelease(_ioSource); self.ioSource = NULL; } }
- (void)cancelTimer { if (self.timerSource) { dispatch_source_cancel(self.timerSource); SKDispatchRelease(_timerSource); self.timerSource = NULL; } }
- (void)resetConnection { [self cancelIOSource]; [self clearLastResult]; if (self.connection) self.libpq->api.finish(self.connection); self.connection = NULL; self.healthy = NO; }

- (void)disconnect {
    void (^closeBlock)(void) = ^{
        if (self.phase == PGKAsyncPhaseClosed) return;
        NSArray *queued = [self.requests copy]; [self.requests removeAllObjects];
        PGKAsyncRequest *active = self.current; [self resetConnection]; [self cancelTimer]; self.phase = PGKAsyncPhaseClosed; self.current = nil; self.pendingQueryCount = 0;
        NSError *error = PGKAsyncError(PGKConnectionErrorPoolStateInvalid, @"Postgres connection was closed.");
        if (active) { [active.operation finish]; [self callback:active result:nil error:error]; }
        for (PGKAsyncRequest *r in queued) { [r.operation finish]; [self callback:r result:nil error:error]; }
    };
    if (dispatch_get_specific((__bridge const void *)self)) closeBlock(); else dispatch_sync(self.stateQueue, closeBlock);
}
#ifndef __APPLE__
- (void)setCallbackQueue:(dispatch_queue_t)queue {
    SKDispatchRetain(queue);
    SKDispatchRelease(_callbackQueue);
    _callbackQueue = queue;
}
#endif
- (void)dealloc {
    [self cancelIOSource];
    [self cancelTimer];
    SKDispatchRelease(_stateQueue);
    SKDispatchRelease(_callbackQueue);
    if (_connection && _libpq) _libpq->api.finish(_connection);
}

@end

@interface PGKAsyncConnectionPool ()
@property (nonatomic, copy, readwrite) NSString *connectionString;
@property (nonatomic, assign, readwrite) NSUInteger maximumConnections;
@property (nonatomic, strong) NSArray<PGKAsyncConnection *> *connections;
@property (nonatomic, strong) NSLock *lock;
@end
@implementation PGKAsyncConnectionPool
- (instancetype)initWithConnectionString:(NSString *)s maximumConnections:(NSUInteger)n {
    return [self initWithConnectionString:s maximumConnections:n applicationSchema:@"public"];
}
- (instancetype)initWithConnectionString:(NSString *)s maximumConnections:(NSUInteger)n applicationSchema:(NSString *)schema {
    if (n == 0 || n > 1024) [NSException raise:NSInvalidArgumentException format:@"Async Postgres pool requires 1...1024 connections."];
    self = [super init]; if (self) { _connectionString = [s copy]; _maximumConnections = n; _maximumPendingQueriesPerConnection = 128; _lock = [[NSLock alloc] init];
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:n]; for (NSUInteger i = 0; i < n; i++) [items addObject:[[PGKAsyncConnection alloc] initWithConnectionString:s applicationSchema:schema]]; _connections = items;
    } return self;
}
- (void)setMaximumPendingQueriesPerConnection:(NSUInteger)value { _maximumPendingQueriesPerConnection = MAX(1, value); for (PGKAsyncConnection *c in self.connections) c.maximumPendingQueries = _maximumPendingQueriesPerConnection; }
- (PGKAsyncQuery *)execute:(NSString *)sql parameters:(NSArray *)params deadline:(NSDate *)deadline completion:(PGKAsyncQueryCompletion)completion {
    size_t loads[1024];
    [self.lock lock];
    for (NSUInteger i = 0; i < self.connections.count; ++i) loads[i] = self.connections[i].pendingQueryCount;
    size_t index = sk_pool_choose(loads, self.connections.count, self.maximumPendingQueriesPerConnection);
    [self.lock unlock];
    if (index == SIZE_MAX) {
        PGKAsyncQuery *operation = [[PGKAsyncQuery alloc] init];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ completion(nil, PGKAsyncError(PGKConnectionErrorPoolExhausted, @"Async Postgres pool is full.")); });
        return operation;
    }
    return [self.connections[index] execute:sql parameters:params deadline:deadline completion:completion];
}
- (void)disconnectAll { for (PGKAsyncConnection *c in self.connections) [c disconnect]; }
- (void)dealloc { [self disconnectAll]; }
@end
