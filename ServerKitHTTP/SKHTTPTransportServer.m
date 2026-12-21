#import "Platform/SKBridge.h"
#import "../Platform/SKPlatform.h"
#import "SKHTTPTransport.h"

#import "SKHTTPResponse.h"
#import "SKHTTPResponseSerializer.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>

enum { SKHTTPAcceptBatchSize = 64, SKHTTPMaximumConnectionQueues = 16 };

/// Set on the control queue and every connection queue; the value is the queue itself.
static void *SKHTTPTransportQueueKey = &SKHTTPTransportQueueKey;

static dispatch_queue_t SKHTTPCreateTransportQueue(const char *label, dispatch_queue_attr_t base) {
    // Drain autoreleased objects after every block. The default for created
    // queues only drains when a worker thread goes idle, which under sustained
    // load lets autoreleased request objects accumulate.
    dispatch_queue_attr_t attributes =
        SKQueueAttributes(base);
    dispatch_queue_t queue = dispatch_queue_create(label, attributes);
    dispatch_queue_set_specific(queue, SKHTTPTransportQueueKey, SKQueueContext(queue), NULL);
    return queue;
}

static NSError *SKHTTPTransportError(SKHTTPServerErrorCode code, NSString *message) {
    return [NSError errorWithDomain:SKHTTPServerErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"HTTP transport error." }];
}

static BOOL SKHTTPConfigurationIsValid(SKHTTPServerConfiguration *c, NSError **error) {
#ifndef __linux__
    if (c.useEpoll) {
        if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                                                 @"The epoll transport requires Linux.");
        return NO;
    }
#endif
    NSCharacterSet *methodCharacters = [NSCharacterSet characterSetWithCharactersInString:
        @"!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"];
    BOOL methodsValid = c.allowedHTTPMethods.count > 0 && c.allowedHTTPMethods.count <= 32;
    for (NSString *method in c.allowedHTTPMethods) {
        if (method.length == 0 || method.length > 32 ||
            [method rangeOfCharacterFromSet:[methodCharacters invertedSet]].location != NSNotFound) {
            methodsValid = NO;
            break;
        }
    }
    BOOL valid = methodsValid && c.bindAddress.length > 0 &&
        c.maxConcurrentConnections >= 1 && c.maxConcurrentConnections <= 1024 && c.listenBacklog > 0 &&
        c.maxRequestTargetBytes > 0 && c.maxRequestTargetBytes <= 64 * 1024 &&
        c.maxRequestLineBytes >= 16 && c.maxRequestLineBytes <= 64 * 1024 &&
        c.maxRequestHeaderBytes >= c.maxRequestTargetBytes && c.maxRequestHeaderBytes <= 1024 * 1024 &&
        c.maxRequestHeaderCount > 0 && c.maxRequestHeaderCount <= 1000 &&
        c.maxRequestHeaderNameBytes > 0 && c.maxRequestHeaderNameBytes <= 1024 &&
        c.maxRequestHeaderValueBytes > 0 && c.maxRequestHeaderValueBytes <= 64 * 1024 &&
        c.maxRequestBodyBytes <= 1024ULL * 1024ULL * 1024ULL &&
        c.maxAggregateRequestBodyBytes >= c.maxRequestBodyBytes &&
        c.maxUploadChunkBytes > 0 && c.maxUploadChunkBytes <= 64 * 1024 &&
        c.maxUploadBufferedBytesPerRequest >= 64 * 1024 &&
        c.maxAggregateUploadBufferedBytes >= c.maxUploadBufferedBytesPerRequest &&
        c.maxConcurrentStreamingUploads > 0 && c.maxConcurrentStreamingUploads <= 1024 &&
        c.maxStreamingRequestBodyBytes > 0 && c.maxStreamingRequestBodyBytes <= 1024ULL * 1024ULL * 1024ULL &&
        c.uploadAdmissionTimeout >= 0.001 && c.uploadReceiveIdleTimeout >= 0.001 &&
        c.uploadReceiveTotalTimeout >= c.uploadReceiveIdleTimeout && c.uploadFinalizationTimeout >= 0.001 &&
        c.maxAggregateResponseBytes > 0 && c.maxWebSocketMessageBytes > 0 &&
        c.maxWebSocketFragmentsPerMessage > 0 && c.maxWebSocketFragmentsPerMessage <= 1048576 &&
        c.maxWebSocketQueuedMessagesPerConnection > 0 &&
        c.maxWebSocketQueuedBytesPerConnection >= c.maxWebSocketMessageBytes &&
        c.maxAggregateWebSocketIncomingBytes >= c.maxWebSocketMessageBytes &&
        c.maxAggregateWebSocketOutgoingBytes >= c.maxWebSocketQueuedBytesPerConnection &&
        c.connectionTimeout >= 0.001 && c.connectionTimeout <= 3600 &&
        c.requestHeaderTimeout >= 0.001 && c.requestHeaderTimeout <= 3600 &&
        c.requestBodyTimeout >= 0.001 && c.requestBodyTimeout <= 3600 &&
        c.readTimeout >= 0.001 && c.readTimeout <= 3600 &&
        c.writeTimeout >= 0.001 && c.writeTimeout <= 3600 &&
        c.handlerTimeout >= 0.001 && c.handlerTimeout <= 3600 &&
        c.webSocketUpgradeTimeout >= 0.001 && c.webSocketMessageTimeout >= 0.001 &&
        c.gracefulShutdownTimeout >= 0.0 && c.gracefulShutdownTimeout <= 3600 &&
        (!c.enableKeepAlive || (c.maxKeepAliveRequests > 0 && c.maxKeepAliveRequests <= 10000 &&
                                c.keepAliveIdleTimeout >= 0.001 && c.keepAliveIdleTimeout <= 3600));
    if (!valid && error) {
        *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                                      @"HTTP and WebSocket limits are invalid or internally inconsistent.");
    }
    return valid;
}

@implementation SKDefaultHTTPServerFactory

- (id<SKHTTPServer>)serverWithConfiguration:(SKHTTPServerConfiguration *)configuration
                                    delegate:(id<SKHTTPServerDelegate>)delegate {
    return [[SKHTTPTransportServer alloc] initWithConfiguration:configuration delegate:delegate];
}

@end

@interface SKHTTPTransportServer ()
@property (nonatomic, copy, readwrite) SKHTTPServerConfiguration *configuration;
@property (nonatomic, weak, readwrite, nullable) id<SKHTTPServerDelegate> delegate;
@property (nonatomic, SK_DISPATCH_PROPERTY, readwrite) dispatch_queue_t transportQueue;
@property (nonatomic, SK_DISPATCH_PROPERTY, readwrite) dispatch_queue_t handlerQueue;
@property (nonatomic, assign) NSUInteger connectionQueueCount;
@property (nonatomic, assign) NSUInteger nextConnectionQueue;
@property (nonatomic, assign, readwrite, getter=isRunning) BOOL running;
@property (nonatomic, assign, readwrite) NSUInteger port;
@property (atomic, assign, readwrite) BOOL shuttingDown;
@property (nonatomic, assign, readwrite) BOOL inlineRequestCallbacks;
@property (nonatomic, assign, readwrite) BOOL delegateFiltersAdmission;
@property (nonatomic, assign) BOOL hasStarted;
@property (atomic, assign) BOOL stopped;
@property (nonatomic, assign) NSUInteger activeConnectionCount;
@property (nonatomic, assign) NSUInteger lingeringConnectionCount;
@property (nonatomic, assign) NSUInteger suppressedRejections;
@property (nonatomic, assign) NSTimeInterval lastRejectionLog;
@property (nonatomic, assign) int listenerDescriptor;
@property (nonatomic, assign) BOOL restrictsUnixPeer;
@property (nonatomic, assign) uid_t allowedPeerUID;
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_source_t acceptSource;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, SKHTTPTransportConnection *> *connections;
@property (nonatomic, strong) NSCondition *drainCondition;
@property (nonatomic, assign) NSUInteger aggregateRequestBodyBytes;
@property (nonatomic, assign) NSUInteger aggregateResponseBytes;
@property (nonatomic, assign) NSUInteger aggregateUploadBufferedBytes;
@property (nonatomic, assign) NSUInteger activeStreamingUploads;
@property (nonatomic, assign) NSUInteger aggregateWebSocketIncomingBytes;
@property (nonatomic, assign) NSUInteger aggregateWebSocketOutgoingBytes;
@end

@implementation SKHTTPTransportServer {
    /// Guards the connection table, the connection counts, and every aggregate
    /// budget, which connection queues share.
    dispatch_queue_t _connectionQueues[SKHTTPMaximumConnectionQueues];
#ifdef __linux__
    NSArray<SKHTTPEventLoop *> *_loops;
#endif
    SKLock _stateLock;
    _Atomic uint64_t _tokenCounter;
    atomic_bool _running;
}

@synthesize port = _port;

- (BOOL)isRunning {
    return atomic_load_explicit(&_running, memory_order_acquire);
}

- (void)setRunning:(BOOL)running {
    atomic_store_explicit(&_running, running, memory_order_release);
}

- (instancetype)initWithConfiguration:(SKHTTPServerConfiguration *)configuration
                              delegate:(id<SKHTTPServerDelegate>)delegate {
    self = [super init];
    if (self) {
        _configuration = [configuration copy];
        _delegate = delegate;
#ifdef __APPLE__
        _stateLock = SK_LOCK_INIT;
#else
        pthread_mutex_init(&_stateLock, NULL);
#endif
        atomic_init(&_tokenCounter, 0);
        atomic_init(&_running, false);
        _transportQueue = SKHTTPCreateTransportQueue("com.serverkit.http.transport", DISPATCH_QUEUE_SERIAL);
        NSUInteger requestedQueues = _configuration.connectionQueueCount > 0
            ? _configuration.connectionQueueCount : [NSProcessInfo processInfo].activeProcessorCount;
        NSUInteger queueCount = MIN((NSUInteger)SKHTTPMaximumConnectionQueues, MAX((NSUInteger)1, requestedQueues));
        _connectionQueueCount = queueCount;
        for (NSUInteger index = 0; index < queueCount; index++)
            _connectionQueues[index] = SKHTTPCreateTransportQueue("com.serverkit.http.connection", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_attr_t handlerAttributes = SKQueueAttributes(DISPATCH_QUEUE_CONCURRENT);
        _handlerQueue = dispatch_queue_create("com.serverkit.http.handlers", handlerAttributes);
        _connections = [NSMutableDictionary dictionary];
        _drainCondition = [[NSCondition alloc] init];
        _listenerDescriptor = -1;
    }
    return self;
}

- (void)dealloc {
    [self stop];
#ifndef __APPLE__
    for (NSUInteger i = 0; i < _connectionQueueCount; ++i) SKDispatchRelease(_connectionQueues[i]);
    SKDispatchRelease(_transportQueue);
    SKDispatchRelease(_handlerQueue);
    pthread_mutex_destroy(&_stateLock);
#endif
}

- (BOOL)supportsStreamingRequestBodies {
    return YES;
}

#pragma mark - Start

- (BOOL)startOnPort:(NSUInteger)port error:(NSError **)error {
    @synchronized (self) {
        if (self.hasStarted) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                                                     @"Server instances are single-use.");
            return NO;
        }
        if (port > UINT16_MAX) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration, @"Invalid port.");
            return NO;
        }
        if (!SKHTTPConfigurationIsValid(self.configuration, error)) return NO;
        int listener = [self createTCPListenerOnPort:port error:error];
        if (listener < 0) return NO;
        [self captureDelegateCapabilities];
        self.hasStarted = YES;
        self.port = sk_bound_port(listener);
        return [self startAcceptingOnDescriptor:listener error:error];
    }
}

- (BOOL)startWithListeningSocket:(int)descriptor allowedPeerUID:(uid_t)uid error:(NSError **)error {
    @synchronized (self) {
        if (self.hasStarted) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                                                     @"Server instances are single-use.");
            return NO;
        }
        if (!SKHTTPConfigurationIsValid(self.configuration, error)) return NO;
        bool invalid;
        int listener = sk_inherit_listener(descriptor, true, self.configuration.listenBacklog, &invalid);
        if (invalid) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                @"Inherited listener must be a bound AF_UNIX stream socket with a filesystem path.");
            return NO;
        }
        if (listener < 0) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorListen,
                                                     @"Could not duplicate or listen on the inherited Unix socket.");
            return NO;
        }
        [self captureDelegateCapabilities];
        self.hasStarted = YES;
        self.restrictsUnixPeer = YES;
        self.allowedPeerUID = uid;
        self.port = 0;
        return [self startAcceptingOnDescriptor:listener error:error];
    }
}

- (BOOL)startWithInheritedTCPListeningSocket:(int)descriptor error:(NSError **)error {
    @synchronized (self) {
        if (self.hasStarted) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                                                     @"Server instances are single-use.");
            return NO;
        }
        if (!SKHTTPConfigurationIsValid(self.configuration, error)) return NO;
        bool invalid;
        int listener = sk_inherit_listener(descriptor, false, self.configuration.listenBacklog, &invalid);
        if (invalid) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorInvalidConfiguration,
                @"Inherited listener must be a bound, unconnected TCP stream socket.");
            return NO;
        }
        if (listener < 0) {
            if (error) *error = SKHTTPTransportError(SKHTTPServerErrorListen,
                                                     @"Could not duplicate or listen on the inherited TCP socket.");
            return NO;
        }
        [self captureDelegateCapabilities];
        self.hasStarted = YES;
        self.port = sk_bound_port(listener);
        return [self startAcceptingOnDescriptor:listener error:error];
    }
}

- (void)captureDelegateCapabilities {
    id<SKHTTPServerDelegate> delegate = self.delegate;
    self.inlineRequestCallbacks =
        [delegate respondsToSelector:@selector(HTTPServerShouldInvokeRequestCallbacksInline:)] &&
        [delegate HTTPServerShouldInvokeRequestCallbacksInline:self];
    self.delegateFiltersAdmission =
        [delegate respondsToSelector:@selector(HTTPServer:shouldAdmitRequestHeaders:)];
}

- (int)createTCPListenerOnPort:(NSUInteger)port error:(NSError **)error {
    return SKHTTPCreateTCPListeningSocket(self.configuration.bindAddress, port,
                                          self.configuration.listenBacklog, error);
}

#ifdef __linux__
- (SKHTTPEventLoop *)loopForQueue:(dispatch_queue_t)queue {
    for (NSUInteger i = 0; i < _loops.count; ++i)
        if (_connectionQueues[i] == queue) return _loops[i];
    return nil;
}
#endif

- (BOOL)startAcceptingOnDescriptor:(int)listener error:(NSError **)error {
#ifdef __linux__
    if (self.configuration.useEpoll) {
        NSMutableArray<SKHTTPEventLoop *> *loops = [NSMutableArray array];
        // Active and lingering connections have independent caps. Any
        // shard can end up owning the entire live population after churn.
        NSUInteger capacity = 2 * self.configuration.maxConcurrentConnections;
        for (NSUInteger i = 0; i < _connectionQueueCount; ++i) {
            SKHTTPEventLoop *loop = [[SKHTTPEventLoop alloc] initWithCapacity:capacity ready:SKHTTPConnectionReady];
            if (!loop) {
                for (SKHTTPEventLoop *started in loops) [started stop];
                close(listener);
                self.hasStarted = NO;
                self.restrictsUnixPeer = NO;
                self.port = 0;
                if (error) *error = SKHTTPTransportError(SKHTTPServerErrorSocketCreation,
                                                         @"Could not start Linux epoll transport.");
                return NO;
            }
            [loops addObject:loop];
        }
        _loops = [loops copy];
    }
#endif
    self.listenerDescriptor = listener;
    self.running = YES;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)listener, 0,
                                                      self.transportQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        [weakSelf acceptAvailableConnections];
    });
    dispatch_source_set_cancel_handler(source, ^{
        close(listener);
    });
    self.acceptSource = source;
    dispatch_resume(source);
    [self logEvent:@"http_started" fields:@{
        @"port": [NSString stringWithFormat:@"%lu", (unsigned long)self.port],
        @"transport": self.configuration.useEpoll ? @"epoll" : @"dispatch",
        @"bind": self.restrictsUnixPeer ? @"inherited-unix" : self.configuration.bindAddress,
        @"max_connections": [NSString stringWithFormat:@"%lu",
                             (unsigned long)self.configuration.maxConcurrentConnections]
    }];
    return YES;
}

#pragma mark - Accept

- (void)acceptAvailableConnections {
    for (NSUInteger accepted = 0; accepted < SKHTTPAcceptBatchSize; accepted++) {
        @autoreleasepool {
            if (![self acceptOneConnection]) return;
        }
    }
}

/// Accepts and admits or rejects one connection. Returns NO when there is
/// nothing more to accept right now.
- (BOOL)acceptOneConnection {
    if (self.shuttingDown || self.listenerDescriptor < 0) return NO;
    struct sockaddr_storage peer;
    socklen_t peerLength = sizeof(peer);
    int client = sk_accept(self.listenerDescriptor, &peer, &peerLength, self.restrictsUnixPeer);
    if (client < 0) {
        int acceptError = errno;
        if (acceptError == EINTR) return YES;
        if (acceptError == ECONNABORTED) return YES;
        if (acceptError != EAGAIN && acceptError != EWOULDBLOCK)
            [self logEvent:@"http_accept_failed" fields:@{ @"error": @(strerror(acceptError)) }];
        return NO;
    }
    if (self.restrictsUnixPeer) {
        uid_t effectiveUID = (uid_t)-1;
        if (!sk_peer_uid(client, &effectiveUID) || effectiveUID != self.allowedPeerUID) {
            [self logEvent:@"http_connection_rejected" fields:@{
                @"reason": @"unix_peer_uid",
                @"uid": [NSString stringWithFormat:@"%u", (unsigned int)effectiveUID]
            }];
            close(client);
            return YES;
        }
    }
    // Connections in lingering close do not count here: they have finished
    // their work and are bounded separately (see -connectionWillLinger:).
    SKLockAcquire(&_stateLock);
    BOOL admitted = self.activeConnectionCount < self.configuration.maxConcurrentConnections;
    if (admitted) self.activeConnectionCount += 1;
    SKLockRelease(&_stateLock);
    if (!admitted) {
        [self noteRejectedConnection];
        [self writeOverloadResponseToDescriptor:client];
        close(client);
        return YES;
    }
    uint64_t identifier = [self nextToken];
    NSString *remoteAddress = self.restrictsUnixPeer ? @"" : [self stringForPeer:&peer length:peerLength];
    dispatch_queue_t queue = _connectionQueues[self.nextConnectionQueue];
    self.nextConnectionQueue = (self.nextConnectionQueue + 1) % _connectionQueueCount;
    SKHTTPTransportConnection *connection = [[SKHTTPTransportConnection alloc] initWithServer:self
                                                                                         queue:queue
                                                                                    descriptor:client
                                                                                 remoteAddress:remoteAddress
                                                                                    identifier:identifier];
    SKLockAcquire(&_stateLock);
    self.connections[@(identifier)] = connection;
    SKLockRelease(&_stateLock);
    // As with SKPooledBlock, own the block before passing it across an Objective-C call.
    dispatch_block_t start = ^{ [connection start]; };
    [connection enqueue:start];
    return YES;
}

/// Logs connection-limit rejections at most once per second with a count, so
/// an overload does not also spend the accept path on logging.
- (void)noteRejectedConnection {
    self.suppressedRejections += 1;
    NSTimeInterval now = SKMonotonicTime();
    if (now - self.lastRejectionLog < 1.0) return;
    [self logEvent:@"http_connection_rejected" fields:@{
        @"reason": @"connection_limit",
        @"count": [NSString stringWithFormat:@"%lu", (unsigned long)self.suppressedRejections]
    }];
    self.suppressedRejections = 0;
    self.lastRejectionLog = now;
}

- (void)writeOverloadResponseToDescriptor:(int)client {
    SKHTTPResponse *response = [SKHTTPResponse text:@"Service Unavailable" statusCode:503];
    NSMutableData *data = [[SKHTTPResponseSerializer headForResponse:response
                                                       requestMethod:@"GET"
                                                           keepAlive:NO
                                                    keepAliveTimeout:0
                                          remainingKeepAliveRequests:0
                                                        extraHeaders:nil] mutableCopy];
    [data appendData:response.body];
    // Best effort on a fresh nonblocking socket; the kernel buffer always has room.
    (void)sk_send(client, data.bytes, data.length);
    shutdown(client, SHUT_WR);
}

#pragma mark - Stop

- (void)stopFromTransport {
    if (!self.hasStarted || self.stopped) return;
    [self beginShutdown];
    [self forceCloseConnectionsWaiting:NO];
    [self finishStop];
}

- (void)stop {
    void *currentQueue = dispatch_get_specific(SKHTTPTransportQueueKey);
    BOOL onTransport = currentQueue != NULL;
#ifdef __linux__
    onTransport = onTransport || [SKHTTPEventLoop isLoopThread];
#endif
    if (onTransport) {
        // Only the listener queue can stop admission. A connection callback
        // may synchronize with it but must never wait for its own drain.
        if (currentQueue == SKQueueContext(self.transportQueue)) {
            [self stopFromTransport];
        } else {
            dispatch_sync(self.transportQueue, ^{ [self stopFromTransport]; });
        }
        return;
    }
    __block BOOL needsShutdown = NO;
    dispatch_sync(self.transportQueue, ^{
        if (!self.hasStarted || self.stopped) return;
        needsShutdown = YES;
        [self beginShutdown];
    });
    if (!needsShutdown) return;

    NSTimeInterval timeout = self.configuration.gracefulShutdownTimeout;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    [self.drainCondition lock];
    // Accept has stopped. Read the table itself so concurrent close
    // notifications cannot publish stale counts out of order.
    while (timeout > 0) {
        SKLockAcquire(&_stateLock);
        BOOL drained = self.connections.count == 0;
        SKLockRelease(&_stateLock);
        if (drained || ![self.drainCondition waitUntilDate:deadline]) break;
    }
    [self.drainCondition unlock];

    [self forceCloseConnectionsWaiting:YES];
#ifdef __linux__
    // All close commands precede the stop fence. Join outside the control
    // queue so a delegate calling stop on its loop cannot deadlock.
    for (SKHTTPEventLoop *loop in _loops) [loop stop];
    for (SKHTTPEventLoop *loop in _loops) [loop waitUntilStopped];
#endif
    dispatch_sync(self.transportQueue, ^{
        [self finishStop];
    });
}

- (NSArray<SKHTTPTransportConnection *> *)connectionSnapshot {
    SKLockAcquire(&_stateLock);
    NSArray<SKHTTPTransportConnection *> *connections = self.connections.allValues;
    SKLockRelease(&_stateLock);
    return connections;
}

- (void)beginShutdown {
    if (self.shuttingDown) return;
    self.shuttingDown = YES;
    [self logEvent:@"http_shutdown_started" fields:@{
        @"timeout": [NSString stringWithFormat:@"%.3f", self.configuration.gracefulShutdownTimeout]
    }];
    dispatch_source_t source = self.acceptSource;
    self.acceptSource = NULL;
    self.listenerDescriptor = -1;
    // The cancel handler closes only our duplicated or created listener; an
    // inherited caller descriptor stays open.
    if (source) dispatch_source_cancel(source);
    SKDispatchRelease(source);
    for (SKHTTPTransportConnection *connection in [self connectionSnapshot]) {
        dispatch_block_t beginShutdown = ^{ [connection beginShutdown]; };
        [connection enqueue:beginShutdown];
    }
}

/// Close on each connection's owner. Dispatch synchronizes per queue.
/// Native loops drain the entire batch before the external stop returns.
- (void)forceCloseConnectionsWaiting:(BOOL)wait {
    NSArray<SKHTTPTransportConnection *> *connections = [self connectionSnapshot];
    if (connections.count > 0) {
        [self logEvent:@"http_shutdown_forced" fields:@{
            @"active_connections": [NSString stringWithFormat:@"%lu", (unsigned long)connections.count]
        }];
    }
    void *currentQueue = dispatch_get_specific(SKHTTPTransportQueueKey);
    for (SKHTTPTransportConnection *connection in connections) {
        dispatch_queue_t queue = connection.queue;
        if (currentQueue == SKQueueContext(queue)) {
            [connection forceClose];
        } else if (wait && !self.configuration.useEpoll) {
            dispatch_sync(queue, ^{ [connection forceClose]; });
        } else {
            dispatch_block_t forceClose = ^{ [connection forceClose]; };
            [connection enqueue:forceClose];
        }
    }
}

- (void)finishStop {
    if (self.stopped) return;
#ifdef __linux__
    for (SKHTTPEventLoop *loop in _loops) [loop stop];
#endif
    SKLockAcquire(&_stateLock);
    [self.connections removeAllObjects];
    self.activeConnectionCount = 0;
    self.lingeringConnectionCount = 0;
    SKLockRelease(&_stateLock);
    [self signalDrained];
    self.stopped = YES;
    self.running = NO;
    [self logEvent:@"http_shutdown_completed" fields:@{}];
}

- (BOOL)connectionWillLinger:(SKHTTPTransportConnection *)connection {
    SKLockAcquire(&_stateLock);
    BOOL allowed = YES;
    if (self.connections[@(connection.identifier)] == connection && !connection.countedAsLingering) {
        if (self.lingeringConnectionCount >= self.configuration.maxConcurrentConnections) {
            allowed = NO;
        } else {
            self.activeConnectionCount -= MIN(self.activeConnectionCount, (NSUInteger)1);
            self.lingeringConnectionCount += 1;
            connection.countedAsLingering = YES;
        }
    }
    SKLockRelease(&_stateLock);
    return allowed;
}

- (void)connectionDidClose:(SKHTTPTransportConnection *)connection {
    SKLockAcquire(&_stateLock);
    if (self.connections[@(connection.identifier)] != connection) {
        SKLockRelease(&_stateLock);
        return;
    }
    [self.connections removeObjectForKey:@(connection.identifier)];
    if (connection.countedAsLingering) {
        self.lingeringConnectionCount -= MIN(self.lingeringConnectionCount, (NSUInteger)1);
    } else {
        self.activeConnectionCount -= MIN(self.activeConnectionCount, (NSUInteger)1);
    }
    BOOL drained = self.connections.count == 0;
    SKLockRelease(&_stateLock);
    if (drained) [self signalDrained];
}

- (void)signalDrained {
    [self.drainCondition lock];
    [self.drainCondition broadcast];
    [self.drainCondition unlock];
}

#pragma mark - Statistics

- (void)statisticsWithCompletion:(void (^)(NSDictionary<NSString *, NSNumber *> *))completion {
    if (!completion) return;
    dispatch_async(self.transportQueue, ^{
        NSUInteger upgraded = 0;
        NSArray<SKHTTPTransportConnection *> *connections = [self connectionSnapshot];
        for (SKHTTPTransportConnection *connection in connections)
            if (connection.isWebSocket) upgraded++;
        SKLockAcquire(&self->_stateLock);
        NSDictionary<NSString *, NSNumber *> *statistics = @{
            @"supported": @YES,
            @"epoll": @(self.configuration.useEpoll),
            @"connections": @(connections.count),
            @"active_connections": @(self.activeConnectionCount),
            @"lingering_connections": @(self.lingeringConnectionCount),
            @"upgraded_connections": @(upgraded),
            @"request_body_bytes": @(self.aggregateRequestBodyBytes),
            @"upload_buffered_bytes": @(self.aggregateUploadBufferedBytes),
            @"streaming_uploads": @(self.activeStreamingUploads),
            @"response_bytes": @(self.aggregateResponseBytes),
            @"websocket_incoming_bytes": @(self.aggregateWebSocketIncomingBytes),
            @"websocket_outgoing_bytes": @(self.aggregateWebSocketOutgoingBytes)
        };
        SKLockRelease(&self->_stateLock);
        completion(statistics);
    });
}

#pragma mark - Budgets

- (uint64_t)nextToken {
    return atomic_fetch_add_explicit(&_tokenCounter, 1, memory_order_relaxed) + 1;
}

- (BOOL)reserveBytes:(NSUInteger)bytes in:(NSUInteger *)current limit:(NSUInteger)limit {
    SKLockAcquire(&_stateLock);
    BOOL reserved = sk_reserve(current, limit, bytes);
    SKLockRelease(&_stateLock);
    return reserved;
}

- (void)releaseBytes:(NSUInteger)bytes in:(NSUInteger *)current {
    SKLockAcquire(&_stateLock);
    sk_release(current, bytes);
    SKLockRelease(&_stateLock);
}

- (BOOL)reserveRequestBodyBytes:(NSUInteger)bytes {
    return [self reserveBytes:bytes in:&_aggregateRequestBodyBytes
                        limit:self.configuration.maxAggregateRequestBodyBytes];
}

- (void)releaseRequestBodyBytes:(NSUInteger)bytes {
    [self releaseBytes:bytes in:&_aggregateRequestBodyBytes];
}

- (BOOL)reserveResponseBytes:(NSUInteger)bytes {
    return [self reserveBytes:bytes in:&_aggregateResponseBytes limit:self.configuration.maxAggregateResponseBytes];
}

- (void)releaseResponseBytes:(NSUInteger)bytes {
    [self releaseBytes:bytes in:&_aggregateResponseBytes];
}

- (NSUInteger)availableUploadBufferedBytes {
    NSUInteger limit = self.configuration.maxAggregateUploadBufferedBytes;
    SKLockAcquire(&_stateLock);
    NSUInteger available = limit - MIN(_aggregateUploadBufferedBytes, limit);
    SKLockRelease(&_stateLock);
    return available;
}

- (BOOL)reserveUploadBufferedBytes:(NSUInteger)bytes {
    return [self reserveBytes:bytes in:&_aggregateUploadBufferedBytes
                        limit:self.configuration.maxAggregateUploadBufferedBytes];
}

- (void)releaseUploadBufferedBytes:(NSUInteger)bytes {
    [self releaseBytes:bytes in:&_aggregateUploadBufferedBytes];
}

- (BOOL)acquireStreamingUploadSlot {
    SKLockAcquire(&_stateLock);
    BOOL acquired = _activeStreamingUploads < self.configuration.maxConcurrentStreamingUploads;
    if (acquired) _activeStreamingUploads += 1;
    SKLockRelease(&_stateLock);
    return acquired;
}

- (void)releaseStreamingUploadSlot {
    SKLockAcquire(&_stateLock);
    if (_activeStreamingUploads > 0) _activeStreamingUploads -= 1;
    SKLockRelease(&_stateLock);
}

- (BOOL)reserveWebSocketIncomingBytes:(NSUInteger)bytes {
    return [self reserveBytes:bytes in:&_aggregateWebSocketIncomingBytes
                        limit:self.configuration.maxAggregateWebSocketIncomingBytes];
}

- (void)releaseWebSocketIncomingBytes:(NSUInteger)bytes {
    [self releaseBytes:bytes in:&_aggregateWebSocketIncomingBytes];
}

- (BOOL)reserveWebSocketOutgoingBytes:(NSUInteger)bytes {
    return [self reserveBytes:bytes in:&_aggregateWebSocketOutgoingBytes
                        limit:self.configuration.maxAggregateWebSocketOutgoingBytes];
}

- (void)releaseWebSocketOutgoingBytes:(NSUInteger)bytes {
    [self releaseBytes:bytes in:&_aggregateWebSocketOutgoingBytes];
}

#pragma mark - Helpers

- (NSString *)stringForPeer:(struct sockaddr_storage *)address length:(socklen_t)length {
    char host[NI_MAXHOST];
    if (getnameinfo((struct sockaddr *)address, length, host, sizeof(host), NULL, 0, NI_NUMERICHOST) != 0)
        return @"";
    return @(host);
}

- (void)logEvent:(NSString *)event fields:(NSDictionary<NSString *, NSString *> *)fields {
    if (!self.configuration.logOperationalEvents) return;
    NSMutableString *line = [NSMutableString stringWithFormat:@"ServerKitHTTP event=%@", event];
    for (NSString *key in [fields.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *value = fields[key] ?: @"";
        value = [value stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
        value = [value stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
        value = [value stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
        value = [value stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
        [line appendFormat:@" %@=\"%@\"", key, value];
    }
    NSLog(@"%@", line);
}

@end

int SKHTTPCreateTCPListeningSocket(NSString *bindAddress, NSUInteger port, NSUInteger backlog, NSError **error) {
    enum sk_listen_error stage;
    int listener = sk_listen(bindAddress.UTF8String, port, backlog, &stage);
    if (listener < 0 && error) {
        int code = stage == SK_ADDRESS ? SKHTTPServerErrorInvalidConfiguration :
                   stage == SK_BIND ? SKHTTPServerErrorBind : SKHTTPServerErrorListen;
        *error = SKHTTPTransportError(code, [NSString stringWithFormat:@"Cannot listen on %@:%lu: %s",
            bindAddress, (unsigned long)port, strerror(errno)]);
    }
    return listener;
}
