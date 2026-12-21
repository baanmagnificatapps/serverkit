#include "ServerKitCore/transport.h"
#include "ServerKitCore/worker.h"
#import "../Platform/SKPlatform.h"
#import "SKProcessManager.h"

#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <signal.h>
#import <spawn.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/wait.h>
#import <unistd.h>

extern char **environ;

NSString * const SKProcessManagerErrorDomain = @"SKProcessManagerErrorDomain";

static NSError *SKProcessError(SKProcessManagerErrorCode code, NSString *message) {
    return [NSError errorWithDomain:SKProcessManagerErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"Process manager error."}];
}

#pragma mark - Launch descriptor

@implementation SKProcessLaunchDescriptor

- (instancetype)initWithIdentifier:(NSString *)identifier
                    executablePath:(NSString *)executablePath
                         arguments:(NSArray<NSString *> *)arguments
                       environment:(NSDictionary<NSString *,NSString *> *)environment {
    return [self initWithIdentifier:identifier
                     executablePath:executablePath
                          arguments:arguments
                        environment:environment
               inheritedDescriptors:@[]
                       outputPrefix:nil];
}

- (instancetype)initWithIdentifier:(NSString *)identifier
                    executablePath:(NSString *)executablePath
                         arguments:(NSArray<NSString *> *)arguments
                       environment:(NSDictionary<NSString *,NSString *> *)environment
              inheritedDescriptors:(NSArray<NSNumber *> *)inheritedDescriptors
                      outputPrefix:(NSString *)outputPrefix {
    self = [super init];
    if (self) {
        _identifier = [identifier copy] ?: @"";
        _executablePath = [executablePath copy] ?: @"";
        _arguments = [arguments copy] ?: @[];
        _environment = [environment copy] ?: @{};
        _inheritedDescriptors = [inheritedDescriptors copy] ?: @[];
        _outputPrefix = [outputPrefix copy];
    }
    return self;
}

@end

#pragma mark - Output relay

/// Serializes whole prefixed lines from every worker onto the parent's output.
static SKLock SKOutputWriteLock = SK_LOCK_INIT;

static void SKWriteAll(int descriptor, const uint8_t *bytes, size_t length) {
    while (length > 0) {
        ssize_t written = write(descriptor, bytes, length);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return;
        bytes += written;
        length -= (size_t)written;
    }
}

/// Reads a child's output pipe and writes each line to `target` with a prefix.
@interface SKOutputRelay : NSObject
- (instancetype)initWithReadDescriptor:(int)descriptor target:(int)target prefix:(NSString *)prefix;
- (void)start;
@end

@implementation SKOutputRelay {
    int _descriptor;
    int _target;
    NSData *_prefix;
    NSMutableData *_pending;
    dispatch_queue_t _queue;
    dispatch_source_t _source;
}

#ifndef __APPLE__
- (void)dealloc { SKDispatchRelease(_queue); }
#endif

- (instancetype)initWithReadDescriptor:(int)descriptor target:(int)target prefix:(NSString *)prefix {
    self = [super init];
    if (self) {
        _descriptor = descriptor;
        _target = target;
        _prefix = [prefix dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
        _pending = [NSMutableData data];
        _queue = dispatch_queue_create("com.serverkit.process-output", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)start {
    fcntl(_descriptor, F_SETFL, fcntl(_descriptor, F_GETFL) | O_NONBLOCK);
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_descriptor, 0, _queue);
    // The relay keeps itself alive until end-of-file through this cycle, which
    // the cancel handler breaks.
    dispatch_source_set_event_handler(_source, ^{ [self readAvailable]; });
    int descriptor = _descriptor;
    dispatch_source_set_cancel_handler(_source, ^{
        close(descriptor);
        SKDispatchRelease(self->_source);
        self->_source = NULL;
    });
    dispatch_resume(_source);
}

- (void)readAvailable {
    uint8_t buffer[16384];
    for (;;) {
        ssize_t count = read(_descriptor, buffer, sizeof(buffer));
        if (count > 0) {
            [_pending appendBytes:buffer length:(NSUInteger)count];
            [self emitCompleteLines:NO];
            continue;
        }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        [self emitCompleteLines:YES];
        if (_source) dispatch_source_cancel(_source);
        return;
    }
}

- (void)emitCompleteLines:(BOOL)flushRemainder {
    const uint8_t *bytes = _pending.bytes;
    NSUInteger length = _pending.length;
    NSUInteger start = 0;
    for (NSUInteger index = 0; index < length; index++) {
        // Very long lines are emitted in pieces so one child cannot grow memory.
        BOOL newline = bytes[index] == '\n';
        if (!newline && index - start < 64 * 1024) continue;
        [self emitLine:bytes + start length:index - start];
        start = newline ? index + 1 : index;
    }
    if (flushRemainder && start < length) {
        [self emitLine:bytes + start length:length - start];
        start = length;
    }
    [_pending replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
}

- (void)emitLine:(const uint8_t *)bytes length:(NSUInteger)length {
    NSMutableData *line = [NSMutableData dataWithCapacity:_prefix.length + length + 1];
    [line appendData:_prefix];
    [line appendBytes:bytes length:length];
    [line appendBytes:"\n" length:1];
    SKLockAcquire(&SKOutputWriteLock);
    SKWriteAll(_target, line.bytes, line.length);
    SKLockRelease(&SKOutputWriteLock);
}

@end

#pragma mark - posix_spawn launcher

@interface SKSpawnManagedProcess : NSObject <SKManagedProcess>
- (instancetype)initWithDescriptor:(SKProcessLaunchDescriptor *)descriptor;
@end

@implementation SKSpawnManagedProcess {
    SKProcessLaunchDescriptor *_descriptor;
    dispatch_queue_t _queue;
    dispatch_source_t _exitSource;
    _Atomic int _pid;
    _Atomic int _status;
    _Atomic BOOL _running;
    BOOL _finished;
    SKManagedProcessTerminationHandler _terminationHandler;
}

@synthesize terminationHandler = _terminationHandler;

// Set from the manager and read on the process queue: guard with a lock.
#ifndef __APPLE__
- (void)dealloc { SKDispatchRelease(_queue); }
#endif

- (SKManagedProcessTerminationHandler)terminationHandler {
    @synchronized (self) {
        return _terminationHandler;
    }
}

- (void)setTerminationHandler:(SKManagedProcessTerminationHandler)terminationHandler {
    @synchronized (self) {
        _terminationHandler = [terminationHandler copy];
    }
}

- (instancetype)initWithDescriptor:(SKProcessLaunchDescriptor *)descriptor {
    self = [super init];
    if (self) {
        _descriptor = descriptor;
        _queue = dispatch_queue_create("com.serverkit.process", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (int)processIdentifier {
    return _pid;
}

- (BOOL)isRunning {
    return _running;
}

- (int)terminationStatus {
    return _status;
}

static char **SKCStringArray(NSArray<NSString *> *strings) {
    char **result = calloc(strings.count + 1, sizeof(char *));
    if (!result) return NULL;
    for (NSUInteger index = 0; index < strings.count; index++) {
        result[index] = strdup(strings[index].UTF8String ?: "");
        if (!result[index]) {
            while (index) free(result[--index]);
            free(result);
            return NULL;
        }
    }
    return result;
}

static void SKFreeCStringArray(char **strings) {
    if (strings == NULL) return;
    for (char **cursor = strings; *cursor != NULL; cursor++) free(*cursor);
    free(strings);
}

- (BOOL)launchAndReturnError:(NSError **)error {
    if (_pid > 0) {
        if (error != NULL) *error = SKProcessError(SKProcessManagerErrorLaunchFailed, @"Process was already launched.");
        return NO;
    }
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObject:_descriptor.executablePath];
    [arguments addObjectsFromArray:_descriptor.arguments];
    NSMutableDictionary<NSString *, NSString *> *environment = [NSMutableDictionary dictionary];
    for (char **entry = environ; entry != NULL && *entry != NULL; entry++) {
        NSString *pair = @(*entry);
        NSRange separator = [pair rangeOfString:@"="];
        if (pair == nil || separator.location == NSNotFound) continue;
        environment[[pair substringToIndex:separator.location]] = [pair substringFromIndex:NSMaxRange(separator)];
    }
    [environment addEntriesFromDictionary:_descriptor.environment];
    NSMutableArray<NSString *> *environmentPairs = [NSMutableArray arrayWithCapacity:environment.count];
    for (NSString *key in [environment.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [environmentPairs addObject:[NSString stringWithFormat:@"%@=%@", key, environment[key]]];

    size_t count = _descriptor.inheritedDescriptors.count;
    int *fds = calloc(count+1, sizeof(int));
    if (fds) {
        for (size_t i = 0; i < count; i++) fds[i] = _descriptor.inheritedDescriptors[i].intValue;
    }
    BOOL prefixed = _descriptor.outputPrefix != nil;
    int capture[2];
    pid_t pid;
    char **argv = SKCStringArray(arguments);
    char **envp = SKCStringArray(environmentPairs);
    int rc = fds && argv && envp
        ? sk_spawn(_descriptor.executablePath.fileSystemRepresentation, argv, envp, fds, count,
                   prefixed ? capture : NULL, &pid) : ENOMEM;
    free(fds);
    SKFreeCStringArray(argv);
    SKFreeCStringArray(envp);
    if (rc) {
        if (error) *error = SKProcessError(SKProcessManagerErrorLaunchFailed,
            [NSString stringWithFormat:@"Cannot launch %@: %s", _descriptor.executablePath, strerror(rc)]);
        return NO;
    }
    _pid = pid;
    _running = YES;
    if (prefixed) {
        [[[SKOutputRelay alloc] initWithReadDescriptor:capture[0] target:STDOUT_FILENO
                                                prefix:_descriptor.outputPrefix] start];
        [[[SKOutputRelay alloc] initWithReadDescriptor:capture[1] target:STDERR_FILENO
                                                prefix:_descriptor.outputPrefix] start];
    }
    // The handler holds the process object until the child is reaped, so no
    // zombie is left behind even if every other reference is dropped first;
    // cancelling the source after reaping releases it.
#ifdef __APPLE__
    _exitSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, _queue);
#else
    // Keep waitpid and kill serialized on the process queue, including early exits.
    _exitSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_exitSource, DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC, 10 * NSEC_PER_MSEC);
#endif
    dispatch_source_set_event_handler(_exitSource, ^{ [self reapIfExited]; });
    dispatch_resume(_exitSource);
    // The child may have exited before the source was registered.
    dispatch_async(_queue, ^{ [self reapIfExited]; });
    return YES;
}

/// Runs on the process queue.
- (void)reapIfExited {
    if (_finished || _pid <= 0) return;
    int status;
    if (!sk_reap(_pid, &status)) return;
    _finished = YES;
    _status = status;
    _running = NO;
    if (_exitSource) {
        dispatch_source_cancel(_exitSource);
        SKDispatchRelease(_exitSource);
        _exitSource = NULL;
    }
    SKManagedProcessTerminationHandler handler = self.terminationHandler;
    if (handler != nil) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ handler(self); });
    }
}

- (void)signal:(int)signalNumber {
    int pid = _pid;
    if (_running && pid > 0) kill(pid, signalNumber);
}

- (void)interrupt {
    [self signal:SIGINT];
}

- (void)terminate {
    [self signal:SIGTERM];
}

- (void)kill {
    [self signal:SIGKILL];
}

@end

@implementation SKSpawnProcessLauncher

- (id<SKManagedProcess>)processWithDescriptor:(SKProcessLaunchDescriptor *)descriptor
                                        error:(NSError **)error {
    (void)error;
    return [[SKSpawnManagedProcess alloc] initWithDescriptor:descriptor];
}

@end

#pragma mark - Worker control channel

/// The supervisor's end of one worker's control socket.
@interface SKWorkerChannel : NSObject
@property (atomic, assign, getter=isReady) BOOL ready;
- (instancetype)initWithDescriptor:(int)descriptor readyHandler:(void (^)(void))readyHandler;
- (void)close;
@end

@implementation SKWorkerChannel {
    int _descriptor;
    dispatch_source_t _source;
    NSMutableData *_received;
    void (^_readyHandler)(void);
}

- (instancetype)initWithDescriptor:(int)descriptor readyHandler:(void (^)(void))readyHandler {
    self = [super init];
    if (self) {
        _descriptor = descriptor;
        _received = [NSMutableData data];
        _readyHandler = [readyHandler copy];
        fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
        int one = 1;
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
        dispatch_queue_t queue = dispatch_queue_create("com.serverkit.worker-channel", DISPATCH_QUEUE_SERIAL);
        _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)descriptor, 0, queue);
        SKDispatchRelease(queue);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(_source, ^{ [weakSelf readAvailable]; });
        dispatch_source_set_cancel_handler(_source, ^{ close(descriptor); });
        // An already closed peer can deliver EOF as soon as the source resumes.
        // Serialize activation with close so it cannot clear _source mid-resume.
        @synchronized (self) {
            dispatch_resume(_source);
        }
    }
    return self;
}

- (void)readAvailable {
    uint8_t buffer[256];
    for (;;) {
        ssize_t count = read(_descriptor, buffer, sizeof(buffer));
        if (count > 0) {
            // Only the readiness line is meaningful; bound what is kept.
            if (_received.length < 1024) [_received appendBytes:buffer length:(NSUInteger)count];
            if (!self.ready) {
                NSString *text = [[NSString alloc] initWithData:_received encoding:NSUTF8StringEncoding];
                if ([text containsString:@"READY\n"]) {
                    self.ready = YES;
                    if (_readyHandler) _readyHandler();
                }
            }
            continue;
        }
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
        [self close];
        return;
    }
}

- (void)close {
    @synchronized (self) {
        if (_source) {
            dispatch_source_cancel(_source);
            SKDispatchRelease(_source);
            _source = NULL;
        }
    }
}

- (void)dealloc {
    [self close];
}

@end

#pragma mark - Manager

@interface SKWorkerHistory : NSObject {
@public
    sk_restart_history history;
}
@end
@implementation SKWorkerHistory
- (void)dealloc { sk_restart_clear(&history); }
@end

@interface SKProcessManager ()
@property (nonatomic, copy, readwrite) SKProcessManagerConfiguration *configuration;
@property (nonatomic, strong, readwrite) id<SKProcessLauncher> launcher;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<SKManagedProcess>> *workers;
@property (nonatomic, strong) NSObject *lock;
@property (nonatomic, assign, readwrite, getter=isRunning) BOOL running;
@property (nonatomic, assign) BOOL stopping;
@property (nonatomic, assign) NSUInteger lifecycleGeneration;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *workerStartedAt;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SKWorkerHistory *> *restartHistory;
/// Control channels keyed by process object, including retiring workers.
@property (nonatomic, strong) NSMapTable<id<SKManagedProcess>, SKWorkerChannel *> *channels;
/// Replacement processes started by a rolling restart that have not taken
/// over yet; their exit must not trigger the normal restart path.
@property (nonatomic, strong) NSHashTable<id<SKManagedProcess>> *pendingReplacements;
@property (nonatomic, strong) NSCondition *readinessCondition;
@property (nonatomic, assign) BOOL rollingRestartInProgress;
@end

@implementation SKProcessManager

- (instancetype)initWithConfiguration:(SKProcessManagerConfiguration *)configuration {
    return [self initWithConfiguration:configuration
                              launcher:[[SKSpawnProcessLauncher alloc] init]];
}

- (instancetype)initWithConfiguration:(SKProcessManagerConfiguration *)configuration
                             launcher:(id<SKProcessLauncher>)launcher {
    if (configuration == nil || launcher == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Process manager requires a configuration and launcher."];
    }

    self = [super init];
    if (self) {
        _configuration = [configuration copy];
        _launcher = launcher;
        _workers = [NSMutableDictionary dictionary];
        _lock = [[NSObject alloc] init];
        _workerStartedAt = [NSMutableDictionary dictionary];
        _restartHistory = [NSMutableDictionary dictionary];
        _channels = [NSMapTable strongToStrongObjectsMapTable];
        _pendingReplacements = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
        _readinessCondition = [[NSCondition alloc] init];
    }
    return self;
}

- (NSUInteger)runningWorkerCount {
    @synchronized (self.lock) {
        NSUInteger count = 0;
        for (id<SKManagedProcess> process in self.workers.allValues) {
            if (process.isRunning) {
                count += 1;
            }
        }
        return count;
    }
}

- (NSUInteger)readyWorkerCount {
    @synchronized (self.lock) {
        NSUInteger count = 0;
        for (id<SKManagedProcess> process in self.workers.allValues) {
            if (process.isRunning && [self.channels objectForKey:process].isReady) count += 1;
        }
        return count;
    }
}

- (void)signalReadinessChange {
    [self.readinessCondition lock];
    [self.readinessCondition broadcast];
    [self.readinessCondition unlock];
}

- (BOOL)waitForReadyWorkerCount:(NSUInteger)count timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [self.readinessCondition lock];
    BOOL reached = NO;
    while (YES) {
        if (self.readyWorkerCount >= count) {
            reached = YES;
            break;
        }
        if (!self.isRunning || ![self.readinessCondition waitUntilDate:deadline]) break;
    }
    [self.readinessCondition unlock];
    return reached || self.readyWorkerCount >= count;
}

- (BOOL)startWithError:(NSError **)error {
    NSUInteger generation = 0;
    @synchronized (self.lock) {
        if (self.running) {
            return YES;
        }
        if (![self validateConfigurationWithError:error]) {
            return NO;
        }
        self.running = YES;
        self.stopping = NO;
        self.lifecycleGeneration += 1;
        generation = self.lifecycleGeneration;
        [self.restartHistory removeAllObjects];
    }

    for (NSUInteger index = 0; index < self.configuration.workerCount; index += 1) {
        NSString *identifier = [NSString stringWithFormat:@"web.%lu", (unsigned long)(index + 1)];
        NSError *launchError = nil;
        if (![self launchWorkerWithIdentifier:identifier
                                    generation:generation
                                   replacement:NO
                                       process:NULL
                                         error:&launchError]) {
            [self stop];
            if (error != NULL) {
                *error = launchError;
            }
            return NO;
        }
    }
    return YES;
}

- (void)stop {
    NSArray<id<SKManagedProcess>> *processes = nil;
    @synchronized (self.lock) {
        if (!self.running && self.workers.count == 0 && self.pendingReplacements.count == 0) {
            return;
        }
        self.stopping = YES;
        self.running = NO;
        self.lifecycleGeneration += 1;
        NSMutableArray<id<SKManagedProcess>> *all = [self.workers.allValues mutableCopy];
        for (id<SKManagedProcess> process in self.pendingReplacements) [all addObject:process];
        processes = [all copy];
        [self.workers removeAllObjects];
        [self.workerStartedAt removeAllObjects];
        [self.pendingReplacements removeAllObjects];
    }
    [self signalReadinessChange];

    for (id<SKManagedProcess> process in processes) {
        process.terminationHandler = nil;
        if (process.isRunning) {
            [process interrupt];
        }
    }

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:self.configuration.gracefulShutdownTimeout];
    while ([self anyProcessRunning:processes] &&
           [deadline timeIntervalSinceNow] > 0.0) {
        [self waitBriefly];
    }

    for (id<SKManagedProcess> process in processes) {
        if (process.isRunning) {
            [process terminate];
        }
    }

    NSDate *terminateDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while ([self anyProcessRunning:processes] &&
           [terminateDeadline timeIntervalSinceNow] > 0.0) {
        [self waitBriefly];
    }

    for (id<SKManagedProcess> process in processes) {
        if (process.isRunning) {
            [process kill];
        }
    }
    @synchronized (self.lock) {
        for (id<SKManagedProcess> process in processes) {
            [[self.channels objectForKey:process] close];
            [self.channels removeObjectForKey:process];
        }
        self.stopping = NO;
    }
}

/// Lets run-loop work proceed on the main thread;
/// sleeps elsewhere.
- (void)waitBriefly {
    if ([NSThread isMainThread]) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    } else {
        usleep(50 * 1000);
    }
}

- (NSUInteger)workerIndexForIdentifier:(NSString *)identifier {
    NSInteger number = [[identifier componentsSeparatedByString:@"."].lastObject integerValue];
    return number > 0 ? (NSUInteger)(number - 1) : 0;
}

/// Launches the worker `identifier`. A replacement launch (rolling restart)
/// leaves the current worker in place and returns the new process through
/// `processOut`; it is tracked as a pending replacement until it takes over.
- (BOOL)launchWorkerWithIdentifier:(NSString *)identifier
                         generation:(NSUInteger)generation
                        replacement:(BOOL)replacement
                            process:(id<SKManagedProcess> __autoreleasing *)processOut
                              error:(NSError **)error {
    @synchronized (self.lock) {
        if (!self.running || self.stopping || self.lifecycleGeneration != generation) {
            if (error != NULL) {
                *error = SKProcessError(SKProcessManagerErrorLaunchFailed,
                                        @"Worker launch was cancelled by a lifecycle transition.");
            }
            return NO;
        }
    }
    NSMutableDictionary<NSString *, NSString *> *environment =
        [self.configuration.environment mutableCopy];
    environment[@"SERVERKIT_WORKER_ID"] = identifier;
    environment[@"SERVERKIT_WORKER_INDEX"] =
        [NSString stringWithFormat:@"%lu", (unsigned long)[self workerIndexForIdentifier:identifier]];
    environment[@"SERVERKIT_WORKER_COUNT"] =
        [NSString stringWithFormat:@"%lu", (unsigned long)self.configuration.workerCount];

    NSMutableArray<NSNumber *> *inherited = [self.configuration.inheritedDescriptors mutableCopy] ?: [NSMutableArray array];
    int pair[2] = {-1, -1};
    if (self.configuration.providesWorkerControlChannel) {
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
            if (error != NULL) {
                *error = SKProcessError(SKProcessManagerErrorLaunchFailed,
                    [NSString stringWithFormat:@"Cannot create worker control socket: %s", strerror(errno)]);
            }
            return NO;
        }
        fcntl(pair[0], F_SETFD, FD_CLOEXEC);
        fcntl(pair[1], F_SETFD, FD_CLOEXEC);
        environment[@"SERVERKIT_WORKER_CONTROL_FD"] =
            [NSString stringWithFormat:@"%lu", (unsigned long)(3 + inherited.count)];
        [inherited addObject:@(pair[1])];
    }
    int parentControl = pair[0];
    int childControl = pair[1];
    void (^closeControl)(BOOL) = ^(BOOL keepParentEnd) {
        if (childControl >= 0) close(childControl);
        if (!keepParentEnd && parentControl >= 0) close(parentControl);
    };

    NSString *prefix = self.configuration.prefixesWorkerOutput
        ? [NSString stringWithFormat:@"[%@] ", identifier] : nil;
    SKProcessLaunchDescriptor *descriptor =
        [[SKProcessLaunchDescriptor alloc] initWithIdentifier:identifier
                                               executablePath:self.configuration.executablePath
                                                    arguments:self.configuration.arguments
                                                  environment:environment
                                         inheritedDescriptors:inherited
                                                 outputPrefix:prefix];
    id<SKManagedProcess> process = [self.launcher processWithDescriptor:descriptor error:error];
    if (process == nil) {
        closeControl(NO);
        if (error != NULL && *error == nil) {
            *error = SKProcessError(SKProcessManagerErrorLaunchFailed, @"Worker process launch failed.");
        }
        return NO;
    }

    __weak typeof(self) weakSelf = self;
    process.terminationHandler = ^(id<SKManagedProcess> finishedProcess) {
        [weakSelf workerDidTerminate:finishedProcess identifier:identifier];
    };

    @synchronized (self.lock) {
        if (!self.running || self.stopping || self.lifecycleGeneration != generation) {
            process.terminationHandler = nil;
            closeControl(NO);
            return NO;
        }
        if (replacement) {
            [self.pendingReplacements addObject:process];
        } else {
            self.workers[identifier] = process;
            self.workerStartedAt[identifier] = @(sk_now());
        }
    }

    if (![process launchAndReturnError:error]) {
        @synchronized (self.lock) {
            if (self.workers[identifier] == process) {
                [self.workers removeObjectForKey:identifier];
                [self.workerStartedAt removeObjectForKey:identifier];
            }
            [self.pendingReplacements removeObject:process];
        }
        closeControl(NO);
        if (error != NULL && *error == nil) {
            *error = SKProcessError(SKProcessManagerErrorLaunchFailed, @"Worker process launch failed.");
        }
        return NO;
    }
    closeControl(YES);
    if (parentControl >= 0) {
        SKWorkerChannel *channel = [[SKWorkerChannel alloc] initWithDescriptor:parentControl readyHandler:^{
            typeof(self) strongSelf = weakSelf;
            if (strongSelf.configuration.logProcessLifecycle) {
                NSLog(@"ServerKit process manager: %@ pid=%d is ready", identifier, process.processIdentifier);
            }
            [strongSelf signalReadinessChange];
        }];
        @synchronized (self.lock) {
            [self.channels setObject:channel forKey:process];
        }
    }

    BOOL launchBecameStale = NO;
    @synchronized (self.lock) {
        BOOL tracked = replacement ? [self.pendingReplacements containsObject:process]
                                   : self.workers[identifier] == process;
        launchBecameStale = !self.running || self.stopping || self.lifecycleGeneration != generation || !tracked;
        if (launchBecameStale) {
            if (self.workers[identifier] == process) {
                [self.workers removeObjectForKey:identifier];
                [self.workerStartedAt removeObjectForKey:identifier];
            }
            [self.pendingReplacements removeObject:process];
            process.terminationHandler = nil;
        }
    }
    if (launchBecameStale) {
        if (process.isRunning) {
            [process interrupt];
        }
        if (error != NULL) {
            *error = SKProcessError(SKProcessManagerErrorLaunchFailed,
                                    @"Worker launch was cancelled by a lifecycle transition.");
        }
        return NO;
    }

    if (self.configuration.logProcessLifecycle) {
        NSLog(@"ServerKit process manager started %@ pid=%d%@",
              identifier,
              process.processIdentifier,
              replacement ? @" (replacement)" : @"");
    }
    if (processOut != NULL) *processOut = process;
    return YES;
}

- (void)workerDidTerminate:(id<SKManagedProcess>)process identifier:(NSString *)identifier {
    BOOL shouldRestart = NO;
    BOOL circuitOpened = NO;
    NSTimeInterval restartDelay = 0.0;
    NSUInteger generation = 0;
    BOOL notTracked = NO;
    @synchronized (self.lock) {
        [[self.channels objectForKey:process] close];
        [self.channels removeObjectForKey:process];
        if ([self.pendingReplacements containsObject:process]) {
            // A replacement that never took over: the rolling restart reports it.
            [self.pendingReplacements removeObject:process];
            notTracked = YES;
        } else if (self.workers[identifier] != process) {
            // A retired worker from a rolling restart.
            notTracked = YES;
        }
    }
    if (notTracked) {
        [self signalReadinessChange];
        return;
    }
    @synchronized (self.lock) {
        if (self.workers[identifier] != process) return;
        NSNumber *startedAt = self.workerStartedAt[identifier];
        [self.workers removeObjectForKey:identifier];
        [self.workerStartedAt removeObjectForKey:identifier];

        SKProcessManagerConfiguration *c = self.configuration;
        if (self.running && !self.stopping && sk_restart_allowed((int)c.restartPolicy, process.terminationStatus)) {
            SKWorkerHistory *state = self.restartHistory[identifier];
            if (!state) self.restartHistory[identifier] = state = [SKWorkerHistory new];
            double now = sk_now();
            sk_restart_config settings = {
                .healthy = c.minimumHealthyRuntime, .window = c.restartWindow,
                .initial = c.initialRestartDelay, .maximum = c.maximumRestartDelay,
                .jitter = c.restartJitter, .limit = c.maximumRestartsInWindow
            };
            shouldRestart = sk_restart_schedule(&state->history, settings, now,
                startedAt ? now-startedAt.doubleValue : 0, arc4random_uniform(10001)/10000.0, &restartDelay);
            circuitOpened = !shouldRestart;
            generation = self.lifecycleGeneration;
        }
    }
    [self signalReadinessChange];

    if (self.configuration.logProcessLifecycle) {
        NSLog(@"ServerKit process manager observed %@ exit status=%d",
              identifier,
              process.terminationStatus);
    }

    if (circuitOpened) {
        if (self.configuration.logProcessLifecycle) {
            NSLog(@"ServerKit process manager opened restart circuit for %@ after %lu restarts in %.3f seconds",
                  identifier,
                  (unsigned long)self.configuration.maximumRestartsInWindow,
                  self.configuration.restartWindow);
        }
        void (^handler)(NSString *) = self.restartCircuitOpenedHandler;
        if (handler != nil) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ handler(identifier); });
        }
    }

    if (shouldRestart) {
        [self scheduleRestartForIdentifier:identifier
                                generation:generation
                                     delay:restartDelay];
    }
}

- (void)scheduleRestartForIdentifier:(NSString *)identifier
                           generation:(NSUInteger)generation
                                delay:(NSTimeInterval)delay {
    __weak typeof(self) weakSelf = self;
    void (^restart)(void) = ^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        NSError *error = nil;
        if (![strongSelf launchWorkerWithIdentifier:identifier
                                         generation:generation
                                        replacement:NO
                                            process:NULL
                                              error:&error] &&
            strongSelf.configuration.logProcessLifecycle) {
            NSLog(@"ServerKit process manager failed to restart %@: %@",
                  identifier,
                  error.localizedDescription);
        }
    };
    if (delay <= 0.0) {
        restart();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0),
                   restart);
}

#pragma mark - Rolling restart

- (BOOL)waitUntilProcess:(id<SKManagedProcess>)process becomesReadyWithin:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [self.readinessCondition lock];
    BOOL ready = NO;
    while (YES) {
        @synchronized (self.lock) {
            ready = [self.channels objectForKey:process].isReady;
        }
        if (ready || !process.isRunning || !self.isRunning) break;
        if (![self.readinessCondition waitUntilDate:deadline]) break;
    }
    [self.readinessCondition unlock];
    @synchronized (self.lock) {
        ready = [self.channels objectForKey:process].isReady && process.isRunning;
    }
    return ready;
}

- (void)retireProcess:(id<SKManagedProcess>)process {
    [process interrupt];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:self.configuration.gracefulShutdownTimeout];
    while (process.isRunning && [deadline timeIntervalSinceNow] > 0.0) usleep(50 * 1000);
    if (process.isRunning) [process terminate];
    NSDate *terminateDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (process.isRunning && [terminateDeadline timeIntervalSinceNow] > 0.0) usleep(50 * 1000);
    if (process.isRunning) [process kill];
}

- (BOOL)performRollingRestartWithError:(NSError **)error {
    if (!self.configuration.providesWorkerControlChannel) {
        if (error != NULL) {
            *error = SKProcessError(SKProcessManagerErrorRestartFailed,
                                    @"Rolling restarts need worker control channels for readiness.");
        }
        return NO;
    }
    NSArray<NSString *> *identifiers = nil;
    NSUInteger generation = 0;
    @synchronized (self.lock) {
        if (!self.running || self.stopping || self.rollingRestartInProgress) {
            if (error != NULL) {
                *error = SKProcessError(SKProcessManagerErrorRestartFailed,
                                        @"The manager is not running or a restart is already in progress.");
            }
            return NO;
        }
        self.rollingRestartInProgress = YES;
        generation = self.lifecycleGeneration;
        identifiers = [self.workers.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [a compare:b options:NSNumericSearch];
        }];
    }

    BOOL succeeded = YES;
    for (NSString *identifier in identifiers) {
        id<SKManagedProcess> old = nil;
        @synchronized (self.lock) {
            old = self.workers[identifier];
        }
        if (old == nil) continue;  // Crashed meanwhile; the normal restart path owns it.

        id<SKManagedProcess> replacement = nil;
        NSError *launchError = nil;
        if (![self launchWorkerWithIdentifier:identifier
                                    generation:generation
                                   replacement:YES
                                       process:&replacement
                                         error:&launchError]) {
            if (error != NULL) *error = launchError;
            succeeded = NO;
            break;
        }
        if (![self waitUntilProcess:replacement becomesReadyWithin:self.configuration.readinessTimeout]) {
            @synchronized (self.lock) {
                [self.pendingReplacements removeObject:replacement];
            }
            replacement.terminationHandler = nil;
            [self retireProcess:replacement];
            if (self.configuration.logProcessLifecycle) {
                NSLog(@"ServerKit process manager: replacement for %@ did not become ready; keeping the old worker",
                      identifier);
            }
            if (error != NULL) {
                *error = SKProcessError(SKProcessManagerErrorRestartFailed,
                    [NSString stringWithFormat:@"Replacement for %@ did not become ready within %.0f seconds.",
                     identifier, self.configuration.readinessTimeout]);
            }
            succeeded = NO;
            break;
        }
        BOOL tookOver = NO;
        @synchronized (self.lock) {
            if (self.running && !self.stopping && self.workers[identifier] == old) {
                [self.pendingReplacements removeObject:replacement];
                self.workers[identifier] = replacement;
                self.workerStartedAt[identifier] = @(sk_now());
                [self.restartHistory removeObjectForKey:identifier];
                tookOver = YES;
            }
        }
        if (!tookOver) {
            // Stopped, or the old worker crashed and was restarted meanwhile.
            @synchronized (self.lock) {
                [self.pendingReplacements removeObject:replacement];
            }
            replacement.terminationHandler = nil;
            [self retireProcess:replacement];
            continue;
        }
        if (self.configuration.logProcessLifecycle) {
            NSLog(@"ServerKit process manager: %@ replaced (pid %d -> %d)", identifier,
                  old.processIdentifier, replacement.processIdentifier);
        }
        [self retireProcess:old];
    }

    @synchronized (self.lock) {
        self.rollingRestartInProgress = NO;
    }
    return succeeded;
}

#pragma mark - Validation

- (BOOL)validateConfigurationWithError:(NSError **)error {
    NSString *executablePath = self.configuration.executablePath;
    if (executablePath.length == 0 || !executablePath.isAbsolutePath) {
        return [self failValidation:@"Worker executable path must be absolute." error:error];
    }
    if (self.configuration.workerCount == 0 || self.configuration.workerCount > 64) {
        return [self failValidation:@"Worker count must be between 1 and 64." error:error];
    }
    if (self.configuration.gracefulShutdownTimeout < 0.0) {
        return [self failValidation:@"Graceful shutdown timeout cannot be negative." error:error];
    }
    if (self.configuration.readinessTimeout <= 0.0) {
        return [self failValidation:@"Readiness timeout must be positive." error:error];
    }
    if (self.configuration.inheritedDescriptors.count > 16) {
        return [self failValidation:@"At most 16 descriptors can be inherited." error:error];
    }
    for (NSNumber *descriptor in self.configuration.inheritedDescriptors) {
        if (descriptor.intValue < 0 || fcntl(descriptor.intValue, F_GETFD) < 0) {
            return [self failValidation:@"Inherited descriptors must be open." error:error];
        }
    }
    if (self.configuration.initialRestartDelay < 0.0 ||
        self.configuration.maximumRestartDelay < self.configuration.initialRestartDelay ||
        self.configuration.restartWindow <= 0.0 ||
        self.configuration.maximumRestartsInWindow == 0 ||
        self.configuration.minimumHealthyRuntime < 0.0 ||
        self.configuration.restartJitter < 0.0 ||
        self.configuration.restartJitter > 0.5) {
        return [self failValidation:@"Process restart controls are invalid." error:error];
    }

    BOOL isDirectory = NO;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    if (![fileManager fileExistsAtPath:executablePath isDirectory:&isDirectory] || isDirectory) {
        return [self failValidation:@"Worker executable does not exist." error:error];
    }
    if (![fileManager isExecutableFileAtPath:executablePath]) {
        return [self failValidation:@"Worker executable is not executable." error:error];
    }
    return YES;
}

- (BOOL)failValidation:(NSString *)message error:(NSError **)error {
    if (error != NULL) {
        *error = SKProcessError(SKProcessManagerErrorInvalidConfiguration, message);
    }
    return NO;
}

- (BOOL)anyProcessRunning:(NSArray<id<SKManagedProcess>> *)processes {
    for (id<SKManagedProcess> process in processes) {
        if (process.isRunning) {
            return YES;
        }
    }
    return NO;
}

@end
