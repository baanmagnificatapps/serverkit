#include "ServerKitCore/output.h"
#include "ServerKitCore/http.h"
#include "ServerKitCore/connection.h"
#include "ServerKitCore/websocket.h"
#import "Platform/SKBridge.h"
#import "../Platform/SKPlatform.h"
#import "SKHTTPTransport.h"

#import "SKHTTPRequest.h"
#import "SKHTTPResponse.h"
#import "SKHTTPRequestParser.h"
#import "SKHTTPRequest+Internal.h"
#import "SKHTTPResponseSerializer.h"
#import "SKHTTPWirePolicy.h"
#import "SKWebSocket.h"
#import "SKWebSocketCodec.h"
#import "SKWebSocketFrame.h"

#include <errno.h>
#include <float.h>
#include <sys/socket.h>
#include <unistd.h>

// Late callbacks can outlive both the connection and the server. ARC captures
// Apple queues directly. Native libdispatch pointers need an owning capture.
#ifdef __APPLE__
typedef dispatch_queue_t SKQueueCapture;
#define SKCaptureQueue(q) (q)
#define SKCapturedQueue(q) (q)
#define SKCaptureConnection(c) ((c).queue)
#define SKSubmit(q, ...) dispatch_async(q, __VA_ARGS__)
#else
@interface SKHTTPQueueOwner : NSObject
@property (nonatomic, assign, readonly) dispatch_queue_t queue;
@property (nonatomic, strong, readonly) SKHTTPEventLoop *loop;
- (instancetype)initWithQueue:(dispatch_queue_t)queue loop:(SKHTTPEventLoop *)loop;
- (void)enqueue:(dispatch_block_t)work;
@end
@implementation SKHTTPQueueOwner
- (instancetype)initWithQueue:(dispatch_queue_t)queue loop:(SKHTTPEventLoop *)loop {
    self = [super init];
    if (self) {
        _queue = queue;
        _loop = loop;
        SKDispatchRetain(queue);
    }
    return self;
}
- (void)enqueue:(dispatch_block_t)work {
    if (_loop) [_loop enqueue:work fallback:_queue];
    else dispatch_async(_queue, work);
}
- (void)dealloc { SKDispatchRelease(_queue); }
@end
typedef SKHTTPQueueOwner *SKQueueCapture;
#define SKCaptureQueue(q) [[SKHTTPQueueOwner alloc] initWithQueue:(q) loop:nil]
#define SKCaptureConnection(c) ((c)->_owner)
#define SKSubmit(q, ...) do { dispatch_block_t job = __VA_ARGS__; [(q) enqueue:job]; } while (0)
#define SKCapturedQueue(q) ((q).queue)
#endif

@interface SKWebSocketMessage (SKHTTPTransport)
- (instancetype)initWithType:(SKWebSocketMessageType)type data:(NSData *)data;
@end

typedef void (^SKWebSocketEnqueueBlock)(SKWebSocketMessageType type,
                                         NSData *data,
                                         SKWebSocketSendCompletion completion);
typedef void (^SKWebSocketCloseBlock)(NSUInteger code, NSString * _Nullable reason);

@interface SKWebSocket (SKHTTPTransport)
@property (atomic, assign, readwrite, getter=isOpen) BOOL open;
- (instancetype)initWithSubprotocol:(nullable NSString *)subprotocol
                            enqueue:(SKWebSocketEnqueueBlock)enqueue
                              close:(SKWebSocketCloseBlock)close;
@end

enum {
    SKHTTPReadChunkBytes = 16 * 1024,
    SKHTTPReadsPerEvent = 4,
    SKHTTPMaximumHeldUpgradeBytes = 64 * 1024,
    SKHTTPMaximumLingerDiscardBytes = 1024 * 1024,
};
static const NSTimeInterval SKHTTPLingerTimeout = 2.0;
static const NSTimeInterval SKHTTPShutdownLingerTimeout = 0.2;

@interface SKHTTPTransportConnection ()
@property (nonatomic, weak) SKHTTPTransportServer *server;
@property (nonatomic, assign) int descriptor;
@property (nonatomic, copy) NSString *remoteAddress;
@property (nonatomic, assign, readwrite) uint64_t identifier;
@property (nonatomic, SK_DISPATCH_PROPERTY, readwrite) dispatch_queue_t queue;
@property (nonatomic, strong) SKHTTPServerConfiguration *configuration;
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_source_t readSource;
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_source_t writeSource;
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_source_t timerSource;
@property (nonatomic, assign) BOOL readSuspended;
@property (nonatomic, assign) BOOL writeActive;
@property (nonatomic, assign) NSUInteger lingerDiscardedBytes;

// HTTP request state.
@property (nonatomic, strong, nullable) SKHTTPRequestParser *parser;
@property (nonatomic, strong, nullable) SKHTTPRequest *requestHead;
@property (nonatomic, assign) NSUInteger reservedRequestBodyBytes;
@property (nonatomic, assign) NSUInteger reservedResponseBytes;

// Streaming response state, confined to the connection loop.
@property (nonatomic, strong, nullable) SKHTTPResponseStream *responseStream;
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_queue_t producerQueue;
@property (nonatomic, assign) BOOL sentLastChunk;

// Streaming upload state.
@property (nonatomic, strong, nullable) id<SKHTTPRequestBodyReceiver> receiver;
@property (nonatomic, assign) BOOL ownsStreamingSlot;

// WebSocket state.
@property (nonatomic, strong, nullable) SKWebSocketCodec *codec;
@property (nonatomic, strong, nullable) SKWebSocket *socket;
@property (nonatomic, strong, nullable) SKHTTPRequest *upgradeRequest;
@property (atomic, assign, readwrite, getter=isWebSocket) BOOL webSocket;
/// Serial queue (targeting the handler queue) that keeps open, message, and
/// close callbacks for one WebSocket in order.
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_queue_t webSocketEventQueue;
@property (nonatomic, copy, nullable) NSString *closeReason;
@end

@implementation SKHTTPTransportConnection {
    sk_buffer _input, _body;
    sk_ws_session _ws;
    sk_connection _flow;
    sk_output _output;
    sk_upload _upload;
#ifdef __linux__
    SKHTTPQueueOwner *_owner;
    sk_watch *_watch;
#endif
}

- (void)dealloc {
    sk_upload_clear(&_upload, &_flow);
    sk_output_clear(&_output);
    sk_dispose(&_input);
    sk_dispose(&_body);
#ifndef __APPLE__
    SKDispatchRelease(_queue);
    SKDispatchRelease(_webSocketEventQueue);
#endif
}

- (instancetype)initWithServer:(SKHTTPTransportServer *)server
                         queue:(dispatch_queue_t)queue
                    descriptor:(int)descriptor
                 remoteAddress:(NSString *)remoteAddress
                    identifier:(uint64_t)identifier {
    self = [super init];
    if (self) {
        _server = server;
        _queue = queue;
        SKDispatchRetain(queue);
        _configuration = server.configuration;
        _descriptor = descriptor;
        _remoteAddress = [remoteAddress copy] ?: @"";
        _identifier = identifier;
        _output = (sk_output){.release = SKReleaseOutput, .context = (__bridge void *)self};
        _ws.code = SKWSCloseAbnormal;
        _flow.config = (sk_connection_config){
            .connection = _configuration.connectionTimeout, .read = _configuration.readTimeout,
            .header = _configuration.requestHeaderTimeout, .body = _configuration.requestBodyTimeout,
            .admission = _configuration.uploadAdmissionTimeout, .handler = _configuration.handlerTimeout,
            .write = _configuration.writeTimeout, .idle = _configuration.keepAliveIdleTimeout,
            .upload_idle = _configuration.uploadReceiveIdleTimeout,
            .upload_total = _configuration.uploadReceiveTotalTimeout,
            .finalization = _configuration.uploadFinalizationTimeout,
            .upgrade = _configuration.webSocketUpgradeTimeout, .message = _configuration.webSocketMessageTimeout,
            .max_requests = _configuration.enableKeepAlive ? _configuration.maxKeepAliveRequests : 0,
            .max_upload_buffer = _configuration.maxUploadBufferedBytesPerRequest
        };

        _readSuspended = YES;
#ifdef __linux__
        _owner = [[SKHTTPQueueOwner alloc] initWithQueue:queue loop:[server loopForQueue:queue]];
        if (_owner.loop) return self;
#endif
        __weak typeof(self) weakSelf = self;
        _readSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)descriptor, 0, queue);
        _writeSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)descriptor, 0, queue);
        _timerSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        dispatch_source_set_event_handler(_readSource, ^{ [weakSelf readEvent]; });
        dispatch_source_set_event_handler(_writeSource, ^{ [weakSelf flushOutput]; });
        dispatch_source_set_event_handler(_timerSource, ^{ [weakSelf timerFired]; });
        // The descriptor is closed only after both descriptor sources have
        // been cancelled, so GCD never observes a reused descriptor number.
        __block NSUInteger pendingCancellations = 2;
        dispatch_block_t descriptorSourceCancelled = ^{
            pendingCancellations -= 1;
            if (pendingCancellations == 0) close(descriptor);
        };
        dispatch_source_set_cancel_handler(_readSource, descriptorSourceCancelled);
        dispatch_source_set_cancel_handler(_writeSource, descriptorSourceCancelled);
        dispatch_source_set_timer(_timerSource, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        dispatch_resume(_timerSource);
    }
    return self;
}

#pragma mark - Lifecycle

- (void)enqueue:(dispatch_block_t)work {
    SKSubmit(SKCaptureConnection(self), work);
}

#ifdef __linux__
// The server table (or a queued force-close block during shutdown) owns
// each registered connection. Pin it through callbacks that remove it.
void SKHTTPConnectionReady(void *context, unsigned ready) {
    @autoreleasepool {
        __attribute__((objc_precise_lifetime)) SKHTTPTransportConnection *connection =
            (__bridge SKHTTPTransportConnection *)context;
        if (ready & SK_READY_TIMEOUT) [connection timerFired];
        if (ready & SK_READY_READ) [connection readEvent];
        if ((ready & SK_READY_WRITE) && connection.writeActive) [connection flushOutput];
    }
}

- (BOOL)updateInterest {
    unsigned interest = (_readSuspended ? 0 : SK_READY_READ) | (_writeActive ? SK_READY_WRITE : 0);
    if (sk_epoll_interest(_watch, interest)) return YES;
    [self closeNow];
    return NO;
}
#endif

- (void)start {
    if (_flow.phase == SKHTTPConnectionPhaseClosed) return;
#ifdef __linux__
    if (_owner.loop) {
        _watch = sk_epoll_add(_owner.loop.handle, _descriptor, (__bridge void *)self);
        if (!_watch) {
            [self closeNow];
            return;
        }
    }
#endif
    [self beginRequest];
}

- (void)beginRequest {
    if (self.parser) {
        if (![self.parser resetForNextRequest]) {
            [self closeNow];
            return;
        }
    } else {
        SKHTTPRequestParserLimits limits = {
            .maxRequestTargetBytes = self.configuration.maxRequestTargetBytes,
            .maxRequestLineBytes = self.configuration.maxRequestLineBytes,
            .maxRequestHeaderBytes = self.configuration.maxRequestHeaderBytes,
            .maxRequestHeaderCount = self.configuration.maxRequestHeaderCount,
            .maxRequestHeaderNameBytes = self.configuration.maxRequestHeaderNameBytes,
            .maxRequestHeaderValueBytes = self.configuration.maxRequestHeaderValueBytes
        };
        self.parser = [[SKHTTPRequestParser alloc] initWithLimits:limits
                                                   allowedMethods:self.configuration.allowedHTTPMethods
                                                    remoteAddress:self.remoteAddress];
        if (!self.parser) {
            [self closeNow];
            return;
        }
    }
    sk_enter(&_flow, SKHTTPConnectionPhaseHead, sk_now());
    self.requestHead = nil;
    sk_dispose(&_body);
    [self rearmTimer];
    [self resumeReading];
}

- (void)beginShutdown {
    switch (_flow.phase) {
        case SKHTTPConnectionPhaseHead:
            [self closeNow];
            break;
        case SKHTTPConnectionPhaseAdmission:
        case SKHTTPConnectionPhaseBody:
            _flow.pending = 0;
            [self rejectWithStatus:503 reason:@"Service Unavailable"];
            break;
        case SKHTTPConnectionPhaseStreaming:
        case SKHTTPConnectionPhaseFinalizing:
            [self failUploadWithStatus:503 reason:@"Server is shutting down."];
            break;
        case SKHTTPConnectionPhaseHandler:
        case SKHTTPConnectionPhaseResponding:
            _flow.close_after = YES;
            break;
        case SKHTTPConnectionPhaseUpgradeDecision:
            _flow.pending = 0;
            [self rejectWithStatus:503 reason:@"Service Unavailable"];
            break;
        case SKHTTPConnectionPhaseWebSocket:
            [self failWebSocketWithCode:SKWSCloseServiceRestart reason:@"Service Restart"];
            break;
        case SKHTTPConnectionPhaseLingering:
            _flow.deadlines[SKHTTPDeadlineLinger] = MIN(_flow.deadlines[SKHTTPDeadlineLinger],
                                                   SKHTTPMonotonicTime() + SKHTTPShutdownLingerTimeout);
            [self rearmTimer];
            break;
        case SKHTTPConnectionPhaseClosed:
            break;
    }
}

- (void)forceClose {
    [self closeNow];
}

/// Sends FIN after the queued output and discards further input briefly, so
/// unread peer bytes cannot turn the close into a reset that destroys the
/// response in flight.
- (void)closeGracefully {
    if (_flow.phase == SKHTTPConnectionPhaseClosed || _flow.phase == SKHTTPConnectionPhaseLingering) return;
    SKHTTPTransportServer *lingerServer = self.server;
    if (lingerServer != nil && ![lingerServer connectionWillLinger:self]) {
        // Too many connections are already lingering: send FIN and close now
        // rather than hold another descriptor.
        shutdown(self.descriptor, SHUT_WR);
        [self closeNow];
        return;
    }
    [self finishWebSocketSession];
    [self releaseHTTPReservations];
    self.parser = nil;
    sk_enter(&_flow, SKHTTPConnectionPhaseLingering, sk_now());
    shutdown(self.descriptor, SHUT_WR);
    _input.length = 0;
    SKHTTPTransportServer *server = self.server;
    NSTimeInterval linger = server.shuttingDown ? SKHTTPShutdownLingerTimeout : SKHTTPLingerTimeout;
    _flow.deadlines[SKHTTPDeadlineLinger] = SKHTTPMonotonicTime() + linger;
    [self rearmTimer];
    if (_flow.eof) {
        [self closeNow];
        return;
    }
    [self resumeReading];
}

- (void)closeNow {
    if (_flow.phase == SKHTTPConnectionPhaseClosed) return;
    SKHTTPConnectionPhase previous = _flow.phase;
    sk_enter(&_flow, SKHTTPConnectionPhaseClosed, sk_now());
    if (previous == SKHTTPConnectionPhaseAdmission || previous == SKHTTPConnectionPhaseStreaming ||
        previous == SKHTTPConnectionPhaseFinalizing || self.receiver != nil) {
        [self cancelUploadWithStatus:499 reason:@"Upload connection closed."];
    }
    _ws.token = 0;
    [self finishWebSocketSession];
    [self releaseHTTPReservations];
    sk_output_clear(&_output);
    [self.codec invalidate];
    self.codec = nil;
    self.parser = nil;
    _input.length = 0;

#ifdef __linux__
    if (_owner.loop) {
        sk_epoll_remove(_watch);
        _watch = NULL;
        close(_descriptor);
        _descriptor = -1;
    }
#endif
    if (self.readSource) {
        dispatch_source_cancel(self.readSource);
        if (self.readSuspended) dispatch_resume(self.readSource);
        SKDispatchRelease(_readSource); self.readSource = NULL;
    }
    if (self.writeSource) {
        dispatch_source_cancel(self.writeSource);
        if (!self.writeActive) dispatch_resume(self.writeSource);
        SKDispatchRelease(_writeSource); self.writeSource = NULL;
    }
    if (self.timerSource) {
        dispatch_source_cancel(self.timerSource);
        SKDispatchRelease(_timerSource); self.timerSource = NULL;
    }
    [self.server connectionDidClose:self];
}

- (void)releaseHTTPReservations {
    [self finishResponseStream:NO];
    SKHTTPTransportServer *server = self.server;
    if (self.reservedRequestBodyBytes > 0) [server releaseRequestBodyBytes:self.reservedRequestBodyBytes];
    self.reservedRequestBodyBytes = 0;
    if (self.reservedResponseBytes > 0) [server releaseResponseBytes:self.reservedResponseBytes];
    self.reservedResponseBytes = 0;
    [self releaseUploadBuffers];
    if (self.ownsStreamingSlot) [server releaseStreamingUploadSlot];
    self.ownsStreamingSlot = NO;
}

#pragma mark - Reading

- (void)resumeReading {
#ifdef __linux__
    if (_watch && _readSuspended) {
        _readSuspended = NO;
        [self updateInterest];
        return;
    }
#endif
    if (self.readSource && self.readSuspended) {
        self.readSuspended = NO;
        dispatch_resume(self.readSource);
    }
}

- (void)suspendReading {
#ifdef __linux__
    if (_watch && !_readSuspended) {
        _readSuspended = YES;
        [self updateInterest];
        return;
    }
#endif
    if (self.readSource && !self.readSuspended) {
        self.readSuspended = YES;
        dispatch_suspend(self.readSource);
    }
}

- (NSUInteger)readAllowance {
    return sk_read_allowance(_flow.phase, SKHTTPReadChunkBytes,
        _flow.phase == SKHTTPConnectionPhaseStreaming ? [self uploadAllowance] : 0,
        _ws.token != 0 || _ws.received);
}

- (void)readEvent {
    for (NSUInteger iteration = 0; iteration < SKHTTPReadsPerEvent; iteration++) {
        if (_flow.phase == SKHTTPConnectionPhaseClosed) return;
        NSUInteger allowance = [self readAllowance];
        if (allowance == 0 || _input.length >= SKHTTPReadChunkBytes) {
            [self probePausedSocket];
            return;
        }
        ssize_t count = sk_receive(self.descriptor, &_input, allowance, SKHTTPReadChunkBytes);
        if (count > 0) {
            if (_flow.phase == SKHTTPConnectionPhaseLingering) {
                _input.length = 0;
                self.lingerDiscardedBytes += (NSUInteger)count;
                if (self.lingerDiscardedBytes > SKHTTPMaximumLingerDiscardBytes) [self closeNow];
                continue;
            }
            if (_flow.phase == SKHTTPConnectionPhaseHead || _flow.phase == SKHTTPConnectionPhaseBody)
                _flow.deadlines[SKHTTPDeadlineRead] = sk_now() + _flow.config.read;
            [self processInput];
            [self rearmTimer];
            continue;
        }
        if (count == 0) {
            [self handleEndOfInput];
            return;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) return;
        [self closeNow];
        return;
    }
}

/// While input is paused, the read source still reports readiness. Peek to
/// tell new data (pipelining, early WebSocket frames) from a peer close, then
/// stop watching until the phase wants input again.
- (void)probePausedSocket {
    uint8_t byte = 0;
    ssize_t count = recv(self.descriptor, &byte, 1, MSG_PEEK);
    if (count == 0) {
        [self handleEndOfInput];
        return;
    }
    if (count < 0) {
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) return;
        [self closeNow];
        return;
    }
    if (_flow.phase == SKHTTPConnectionPhaseHandler || _flow.phase == SKHTTPConnectionPhaseResponding ||
        _flow.phase == SKHTTPConnectionPhaseFinalizing) {
        // Bytes after a complete request are pipelining, which is not
        // supported: finish this response, then close.
        _flow.close_after = YES;
    }
    [self suspendReading];
}

- (void)handleEndOfInput {
    _flow.eof = YES;
    switch (_flow.phase) {
        case SKHTTPConnectionPhaseHead:
            if (!self.parser.receivedAnyBytes) {
                [self closeNow];
                return;
            }
            [self.parser finishInput];
            [self handleParserState];
            return;
        case SKHTTPConnectionPhaseBody:
            [self processInput];
            if (_flow.phase == SKHTTPConnectionPhaseBody) {
                [self.parser finishInput];
                [self handleParserState];
            }
            return;
        case SKHTTPConnectionPhaseStreaming:
            [self processInput];
            if (_flow.phase != SKHTTPConnectionPhaseStreaming) return;
            if (!_flow.upload_complete && _input.length == 0) {
                [self failUploadWithStatus:400 reason:@"Incomplete upload body"];
                return;
            }
            // The body (or the rest of it, already buffered) is complete; stop
            // watching the closed read side while acknowledgements finish.
            _flow.close_after = YES;
            [self suspendReading];
            return;
        case SKHTTPConnectionPhaseAdmission:
        case SKHTTPConnectionPhaseHandler:
        case SKHTTPConnectionPhaseResponding:
        case SKHTTPConnectionPhaseFinalizing:
            // A half-closed client may still read the response.
            _flow.close_after = YES;
            [self suspendReading];
            return;
        case SKHTTPConnectionPhaseUpgradeDecision:
        case SKHTTPConnectionPhaseWebSocket:
        case SKHTTPConnectionPhaseLingering:
            [self closeNow];
            return;
        case SKHTTPConnectionPhaseClosed:
            return;
    }
}

- (void)processInput {
    while (_flow.phase != SKHTTPConnectionPhaseClosed) {
        SKHTTPConnectionPhase phase = _flow.phase;
        switch (phase) {
            case SKHTTPConnectionPhaseHead:
            case SKHTTPConnectionPhaseBody:
            case SKHTTPConnectionPhaseStreaming: {
                NSUInteger length = _input.length;
                if (phase == SKHTTPConnectionPhaseStreaming) length = MIN(length, [self uploadAllowance]);
                if (length == 0) return;
                NSUInteger consumed = [self.parser consumeBytes:_input.bytes length:length];
                sk_consume(&_input, consumed);
                [self handleParserState];
                if (phase == SKHTTPConnectionPhaseStreaming) [self deliverNextUploadChunk];
                if (consumed == 0 && _flow.phase == phase) return;
                continue;
            }
            case SKHTTPConnectionPhaseWebSocket:
                [self processWebSocketInput];
                return;
            case SKHTTPConnectionPhaseLingering:
                _input.length = 0;
                return;
            case SKHTTPConnectionPhaseUpgradeDecision:
                if (_input.length > SKHTTPMaximumHeldUpgradeBytes) [self closeNow];
                return;
            case SKHTTPConnectionPhaseHandler:
            case SKHTTPConnectionPhaseResponding:
            case SKHTTPConnectionPhaseFinalizing:
                if (_input.length > 0) _flow.close_after = YES;
                return;
            default:
                return;
        }
    }
}

- (void)handleParserState {
    SKHTTPRequestParser *parser = self.parser;
    if (parser == nil) return;
    switch (parser.state) {
        case SKHTTPRequestParserStateFailed:
            if (_flow.phase == SKHTTPConnectionPhaseStreaming || _flow.phase == SKHTTPConnectionPhaseFinalizing) {
                [self failUploadWithStatus:parser.failureStatus ?: 400
                                    reason:parser.failureReason ?: @"Bad Request"];
            } else {
                [self rejectWithStatus:parser.failureStatus ?: 400 reason:parser.failureReason ?: @"Bad Request"];
            }
            return;
        case SKHTTPRequestParserStateHeadersComplete:
            if (_flow.phase == SKHTTPConnectionPhaseHead) [self beginAdmission];
            return;
        case SKHTTPRequestParserStateUpgrade:
            if (_flow.phase == SKHTTPConnectionPhaseHead) [self beginUpgrade];
            return;
        case SKHTTPRequestParserStateComplete:
            if (_flow.phase == SKHTTPConnectionPhaseBody) {
                [self dispatchRequest];
            } else if (_flow.phase == SKHTTPConnectionPhaseStreaming) {
                _flow.upload_complete = YES;
            }
            if (_input.length > 0) _flow.close_after = YES;
            return;
        case SKHTTPRequestParserStateHead:
        case SKHTTPRequestParserStateBody:
            return;
    }
}

#pragma mark - Admission and buffered requests

- (void)beginAdmission {
    SKHTTPTransportServer *server = self.server;
    sk_enter(&_flow, SKHTTPConnectionPhaseAdmission, sk_now());
    id<SKHTTPServerDelegate> delegate = server.delegate;
    // Only skip the admission snapshot when the built-in delegate guarantees
    // buffering and no body reservation or upload can fail before dispatch.
    if (!self.parser.declaredBodyLength &&
        [delegate respondsToSelector:@selector(sk_buffersAllRequests)] &&
        [(id<SKHTTPBufferedDelegate>)delegate sk_buffersAllRequests]) {
        [self applyAdmission:SKHTTPRequestBodyAdmissionBuffer receiver:nil limit:0 rejection:nil];
        return;
    }
    self.requestHead = self.parser.requestHead;
    if (server == nil || ![delegate respondsToSelector:@selector(HTTPServer:didReceiveRequestHeaders:completion:)]) {
        [self applyAdmission:SKHTTPRequestBodyAdmissionBuffer receiver:nil limit:0 rejection:nil];
        return;
    }
    if (server.delegateFiltersAdmission) {
        // A delegate that streams no bodies for this request lets the transport
        // buffer it directly, skipping a full admission round trip.
        BOOL admit = YES;
        @try {
            admit = [delegate HTTPServer:server shouldAdmitRequestHeaders:self.requestHead];
        } @catch (__unused NSException *exception) {
            [self applyAdmission:SKHTTPRequestBodyAdmissionReject receiver:nil limit:0
                       rejection:[SKHTTPResponse text:@"Internal Server Error" statusCode:500]];
            return;
        }
        if (!admit) {
            [self applyAdmission:SKHTTPRequestBodyAdmissionBuffer receiver:nil limit:0 rejection:nil];
            return;
        }
    }
    uint64_t token = [server nextToken];
    _flow.pending = token;
    [self rearmTimer];
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    __weak SKHTTPTransportServer *weakServer = server;
    SKHTTPRequestBodyAdmissionCompletion completion = ^(SKHTTPRequestBodyAdmissionDisposition disposition,
                                                        id<SKHTTPRequestBodyReceiver> receiver,
                                                        unsigned long long maximumBodyBytes,
                                                        SKHTTPResponse *rejection) {
        SKSubmit(queue, ^{
            SKHTTPTransportConnection *connection = weakSelf;
            if (connection == nil || !sk_complete_callback(&connection->_flow, SKHTTPConnectionPhaseAdmission, token)) {
                if (disposition == SKHTTPRequestBodyAdmissionStream && receiver != nil)
                    [SKHTTPTransportConnection cancelReceiver:receiver
                                                       status:499
                                                       reason:@"Upload admission is no longer active."
                                                        queue:weakServer.handlerQueue];
                return;
            }
            [connection applyAdmission:disposition receiver:receiver limit:maximumBodyBytes rejection:rejection];
        });
    };
    SKHTTPRequest *request = self.requestHead;
    dispatch_block_t invoke = ^{
        @autoreleasepool {
            @try {
                [delegate HTTPServer:server didReceiveRequestHeaders:request completion:completion];
            } @catch (__unused NSException *exception) {
                completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                           [SKHTTPResponse text:@"Internal Server Error" statusCode:500]);
            }
        }
    };
    // Completions always re-enter asynchronously, so an inline
    // delegate that completes synchronously cannot re-enter this method.
    if (server.inlineRequestCallbacks) invoke();
    else dispatch_async(server.handlerQueue, invoke);
}

- (void)applyAdmission:(SKHTTPRequestBodyAdmissionDisposition)disposition
              receiver:(id<SKHTTPRequestBodyReceiver>)receiver
                 limit:(unsigned long long)maximumBodyBytes
             rejection:(SKHTTPResponse *)rejection {
    SKHTTPTransportServer *server = self.server;
    unsigned long long declared = self.parser.declaredBodyLength;

    if (disposition == SKHTTPRequestBodyAdmissionReject) {
        _flow.close_after = YES;
        [self sendResponse:rejection ?: [SKHTTPResponse text:@"Forbidden" statusCode:403]];
        return;
    }

    if (disposition == SKHTTPRequestBodyAdmissionStream) {
        unsigned long long limit = MIN(maximumBodyBytes, self.configuration.maxStreamingRequestBodyBytes);
        self.receiver = receiver;
        if (receiver == nil || limit == 0 || declared > limit) {
            [self failUploadWithStatus:413 reason:@"Payload Too Large"];
            return;
        }
        if (![server acquireStreamingUploadSlot]) {
            [self failUploadWithStatus:503 reason:@"Streaming upload capacity exhausted"];
            return;
        }
        self.ownsStreamingSlot = YES;
        _flow.requests += 1;
        sk_enter(&_flow, SKHTTPConnectionPhaseStreaming, sk_now());
        __weak typeof(self) weakSelf = self;
        self.parser.bodyHandler = ^NSInteger(const uint8_t *bytes, NSUInteger length) {
            return [weakSelf queueUploadBytes:bytes length:length];
        };
        [self.parser resumeBody];
        [self handleParserState];
        [self processInput];
        [self deliverNextUploadChunk];
        [self rearmTimer];
        if (_flow.phase == SKHTTPConnectionPhaseStreaming) [self resumeReading];
        return;
    }

    if (declared > self.configuration.maxRequestBodyBytes) {
        [self rejectWithStatus:413 reason:@"Payload Too Large"];
        return;
    }
    if (declared > 0) {
        if (![server reserveRequestBodyBytes:(NSUInteger)declared]) {
            [self rejectWithStatus:503 reason:@"Service Unavailable"];
            return;
        }
        self.reservedRequestBodyBytes = (NSUInteger)declared;
    }
    sk_enter(&_flow, SKHTTPConnectionPhaseBody, sk_now());
    if (!declared) {
        [self.parser resumeBody];
        [self handleParserState];
        [self rearmTimer];
        return;
    }
    __weak typeof(self) weakSelf = self;
    NSUInteger maximum = self.configuration.maxRequestBodyBytes;
    self.parser.bodyHandler = ^NSInteger(const uint8_t *bytes, NSUInteger length) {
        SKHTTPTransportConnection *connection = weakSelf;
        if (connection == nil) return 400;
        if (length > maximum - MIN(connection->_body.length, maximum)) return 413;
        if (!sk_append(&connection->_body, bytes, length, maximum)) return 503;
        return 0;
    };
    [self.parser resumeBody];
    [self handleParserState];
    if (_flow.phase == SKHTTPConnectionPhaseBody) {
        [self processInput];
        if (_flow.phase == SKHTTPConnectionPhaseBody && _flow.eof) {
            [self.parser finishInput];
            [self handleParserState];
        }
    }
    [self rearmTimer];
    if (_flow.phase == SKHTTPConnectionPhaseBody) [self resumeReading];
}

- (void)dispatchRequest {
    SKHTTPTransportServer *server = self.server;
    _flow.requests += 1;
    sk_enter(&_flow, SKHTTPConnectionPhaseHandler, sk_now());
    [self rearmTimer];
    SKHTTPRequest *request = [self.parser bufferedRequestWithBody:SKTakeBuffer(&_body)];
    if (!self.requestHead) self.requestHead = request;
    sk_dispose(&_body);
    self.parser.bodyHandler = nil;
    id<SKHTTPServerDelegate> delegate = server.delegate;
    if (server == nil || delegate == nil) {
        [self sendResponse:[SKHTTPResponse text:@"Service Unavailable" statusCode:503]];
        return;
    }
    uint64_t token = [server nextToken];
    _flow.pending = token;
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKHTTPResponseCompletion completion = ^(SKHTTPResponse *response) {
        SKSubmit(queue, ^{
            SKHTTPTransportConnection *connection = weakSelf;
            if (connection == nil || !sk_complete_callback(&connection->_flow, SKHTTPConnectionPhaseHandler, token)) return;
            [connection sendResponse:response];
        });
    };
    // Watch for pipelined bytes or a peer close while the handler runs.
    [self resumeReading];
    dispatch_block_t invoke = ^{
        @autoreleasepool {
            @try {
                [delegate HTTPServer:server didReceiveRequest:request completion:completion];
            } @catch (__unused NSException *exception) {
                completion([SKHTTPResponse text:@"Internal Server Error" statusCode:500]);
            }
        }
    };
    if (server.inlineRequestCallbacks) invoke();
    else dispatch_async(server.handlerQueue, invoke);
}

#pragma mark - Responses

- (void)rejectWithStatus:(NSInteger)status reason:(NSString *)reason {
    [self.server logEvent:@"http_request_rejected" fields:@{
        @"status": [NSString stringWithFormat:@"%ld", (long)status],
        @"reason": reason ?: @"bad_request",
        @"remote": self.remoteAddress ?: @""
    }];
    _flow.close_after = YES;
    NSInteger effectiveStatus = (status >= 200 && status <= 599) ? status : 400;
    NSMutableDictionary<NSString *, NSString *> *headers =
        [NSMutableDictionary dictionaryWithObject:@"text/plain; charset=utf-8" forKey:@"Content-Type"];
    if (effectiveStatus == 426) headers[@"Sec-WebSocket-Version"] = @"13";
    NSData *body = [[SKHTTPResponseSerializer reasonPhraseForStatus:effectiveStatus]
                    dataUsingEncoding:NSUTF8StringEncoding];
    [self sendResponse:[[SKHTTPResponse alloc] initWithStatusCode:effectiveStatus headers:headers body:body]];
}

- (void)sendResponse:(SKHTTPResponse *)candidate {
    if (_flow.phase == SKHTTPConnectionPhaseClosed || _flow.phase == SKHTTPConnectionPhaseLingering ||
        _flow.phase == SKHTTPConnectionPhaseResponding) return;
    SKHTTPTransportServer *server = self.server;
    if (server == nil) {
        [self closeNow];
        return;
    }
    SKHTTPResponse *response = candidate ?: [SKHTTPResponse text:@"Internal Server Error" statusCode:500];
    if (response.stream) {
        self.responseStream = response.stream;
        self.producerQueue = dispatch_queue_create("com.serverkit.http.producer", DISPATCH_QUEUE_SERIAL);
        self.sentLastChunk = NO;
        if (self.requestHead.HTTPMinorVersion != 1) {
            [self finishResponseStream:NO];
            response = [SKHTTPResponse text:@"HTTP/1.1 required for streaming" statusCode:505];
        } else if ([self.requestHead.method isEqual:@"HEAD"] || sk_no_body((int)response.statusCode)) {
            [self finishResponseStream:NO];
        }
    }
    // Request-side state is finished once a response is chosen.
    if (self.reservedRequestBodyBytes > 0) [server releaseRequestBodyBytes:self.reservedRequestBodyBytes];
    self.reservedRequestBodyBytes = 0;
    sk_dispose(&_body);
    self.parser.bodyHandler = nil;
    [self releaseUploadBuffers];
    if (self.ownsStreamingSlot) [server releaseStreamingUploadSlot];
    self.ownsStreamingSlot = NO;
    self.receiver = nil;

    sk_enter(&_flow, SKHTTPConnectionPhaseResponding, sk_now());
    [self rearmTimer];

    NSString *method = self.requestHead.method ?: @"GET";
    NSString *connectionHeader = SKHTTPHeaderValue(self.requestHead.headers ?: @{}, @"Connection");
    BOOL keepAlive = sk_can_reuse(&_flow, server.shuttingDown, self.requestHead.HTTPMinorVersion == 1,
                                  SKHTTPHeaderTokenListContains(connectionHeader, @"close"), _input.length);
    NSData *head = nil;
    NSData *body = nil;
    NSUInteger bodyLength = 0;
    for (NSUInteger attempt = 0; attempt < 2; attempt++) {
        @try {
            bodyLength = [SKHTTPResponseSerializer transmittedBodyLengthForResponse:response requestMethod:method];
            head = [SKHTTPResponseSerializer headForResponse:response
                                               requestMethod:method
                                                   keepAlive:keepAlive
                                            keepAliveTimeout:(NSUInteger)ceil(self.configuration.keepAliveIdleTimeout)
                                  remainingKeepAliveRequests:self.configuration.maxKeepAliveRequests - MIN(_flow.requests, self.configuration.maxKeepAliveRequests)
                                                extraHeaders:nil];
        } @catch (__unused NSException *exception) {
            [self closeNow];
            return;
        }
        // Reserve before touching body bytes or allocating in proportion to them.
        BOOL fits = bodyLength <= NSUIntegerMax - head.length &&
                    [server reserveResponseBytes:head.length + bodyLength];
        if (fits) {
            self.reservedResponseBytes = head.length + bodyLength;
            break;
        }
        [server logEvent:@"http_response_rejected" fields:@{ @"reason": @"aggregate_response_limit" }];
        [self finishResponseStream:NO];
        head = nil;
        keepAlive = NO;
        _flow.close_after = YES;
        response = [SKHTTPResponse text:@"Service Unavailable" statusCode:503];
    }
    if (head == nil) {
        [self closeNow];
        return;
    }
    if (bodyLength > 0) {
        @try {
            NSData *candidateBody = response.body;
            const void *bytes = candidateBody.bytes;
            if (bytes == NULL || candidateBody.length < bodyLength) {
                [self closeNow];
                return;
            }
            body = candidateBody;
        } @catch (__unused NSException *exception) {
            [self closeNow];
            return;
        }
    }
    _flow.keep_alive = keepAlive;
    if (!keepAlive) _flow.close_after = YES;
    if (![self enqueueData:head kind:SK_OUT_HTTP webSocketBytes:0]) return;
    if (body) {
        NSData *transmitted = body.length == bodyLength ? body : [body subdataWithRange:NSMakeRange(0, bodyLength)];
        if (![self enqueueData:transmitted kind:SK_OUT_HTTP webSocketBytes:0]) return;
    }
    [self flushOutput];
}

- (void)finishResponseStream:(BOOL)finished {
    if (!_responseStream) return;
    void (^close)(BOOL) = _responseStream.onClose;
    _responseStream = nil;
    if (close) dispatch_async(_producerQueue, ^{
        @autoreleasepool {
            @try { close(finished); }
            @catch (__unused NSException *exception) { NSLog(@"ServerKitHTTP event=stream_close_callback_failed"); }
        }
    });
    SKDispatchRelease(_producerQueue);
    _producerQueue = NULL;
}

// Exactly one outstanding pull. Reserve before copying mutable input or
// queuing bytes, including when a completion arrives on a foreign thread.
- (void)requestResponseChunk {
    __weak SKHTTPTransportServer *weakServer = self.server;
    uint64_t token = [self.server nextToken];
    _flow.pending = token;
    _flow.deadlines[SKHTTPDeadlineWrite] = sk_now() + _flow.config.write;
    [self rearmTimer];
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKHTTPChunkProducer producer = self.responseStream.nextChunk;
    NSObject *gate = [NSObject new];
    __block BOOL completed = NO;
    SKHTTPChunkCompletion send = ^(NSData *data, NSError *error) {
        @synchronized (gate) {
            if (completed) return;
            completed = YES;
        }
        SKHTTPTransportServer *server = weakServer;
        if (!server || !weakSelf) return;
        BOOL valid = !error && (!data || [data isKindOfClass:NSData.class]);
        NSUInteger size = valid ? data.length : 0;
        valid = valid && (!data || (size && size <= 1024 * 1024));
        char prefix[32];
        int length = snprintf(prefix, sizeof(prefix), "%lx\r\n", (unsigned long)size);
        NSUInteger charge = valid ? size + length + 2 : 0;
        NSMutableData *frame = nil;
        if (valid && [server reserveResponseBytes:charge]) {
            frame = [NSMutableData dataWithCapacity:charge];
            [frame appendBytes:prefix length:length];
            if (data) [frame appendData:data];
            [frame appendBytes:"\r\n" length:2];
        }
        SKSubmit(queue, ^{
            SKHTTPTransportConnection *connection = weakSelf;
            if (!connection || !sk_complete_callback(&connection->_flow, SKHTTPConnectionPhaseResponding, token)) {
                if (frame) [server releaseResponseBytes:charge];
                return;
            }
            if (!frame) {
                [connection closeNow];
                return;
            }
            connection.reservedResponseBytes = charge;
            connection.sentLastChunk = !size;
            connection->_flow.deadlines[SKHTTPDeadlineWrite] = sk_now() + connection->_flow.config.write;
            [connection rearmTimer];
            if ([connection enqueueData:frame kind:SK_OUT_HTTP webSocketBytes:0]) [connection flushOutput];
        });
    };
    dispatch_async(_producerQueue, ^{
        @autoreleasepool {
            @try { producer(send); }
            @catch (__unused NSException *exception) {
                send(nil, [NSError errorWithDomain:@"ServerKitHTTP" code:500 userInfo:nil]);
            }
        }
    });
}

- (void)responseDidFinish {
    SKHTTPTransportServer *server = self.server;
    BOOL closing = sk_should_close(&_flow, server.shuttingDown, _input.length);
    // Send FIN right after the last response byte, before any bookkeeping, so
    // the server closes first. Otherwise a client that closes as soon as it has
    // read the response holds the connection in TIME_WAIT, and clients that
    // open a connection per request run out of local ports.
    if (closing) shutdown(self.descriptor, SHUT_WR);
    if (self.reservedResponseBytes > 0) [server releaseResponseBytes:self.reservedResponseBytes];
    self.reservedResponseBytes = 0;
    if (closing) {
        [self closeGracefully];
        return;
    }
    [self beginRequest];
}

#pragma mark - Writing

static void SKReleaseOutput(void *ctx, void *owner, sk_output_kind kind, size_t charge) {
    __unsafe_unretained SKHTTPTransportConnection *connection = (__bridge SKHTTPTransportConnection *)ctx;
    if (kind == SK_OUT_MESSAGE) {
        if (charge) [connection.server releaseWebSocketOutgoingBytes:charge];
        sk_ws_dequeue(&connection->_ws, charge, true);
    }
    (void)(__bridge_transfer NSData *)owner;
}

- (BOOL)enqueueData:(NSData *)data kind:(sk_output_kind)kind webSocketBytes:(NSUInteger)bytes {
    if (sk_enqueue(&_output, kind, data.bytes, data.length, (__bridge_retained void *)data, bytes)) return YES;
    [self closeNow];
    return NO;
}

- (void)flushOutput {
    if (_flow.phase == SKHTTPConnectionPhaseClosed) return;
    sk_write_result result = sk_flush(&_output, self.descriptor, &_flow);
    if (result == SK_IO_ERROR) {
        [self closeNow];
        return;
    }
    if (result == SK_BLOCKED) {
        if (_flow.phase == SKHTTPConnectionPhaseWebSocket) [self rearmTimer];
#ifdef __linux__
        if (_watch && !_writeActive) {
            _writeActive = YES;
            [self updateInterest];
            return;
        }
#endif
        if (!self.writeActive && self.writeSource) {
            self.writeActive = YES;
            dispatch_resume(self.writeSource);
        }
        return;
    }
#ifdef __linux__
    if (_watch && _writeActive) {
        _writeActive = NO;
        if (![self updateInterest]) return;
    }
#endif
    if (self.writeActive && self.writeSource) {
        self.writeActive = NO;
        dispatch_suspend(self.writeSource);
    }
    [self outputDidDrain];
}

- (void)outputDidDrain {
    switch (_flow.phase) {
        case SKHTTPConnectionPhaseResponding:
            if (self.responseStream) {
                if (_flow.pending) return;
                if (!self.sentLastChunk) {
                    [self.server releaseResponseBytes:self.reservedResponseBytes];
                    self.reservedResponseBytes = 0;
                    [self requestResponseChunk];
                    return;
                }
                [self finishResponseStream:YES];
            }
            [self responseDidFinish];
            break;
        case SKHTTPConnectionPhaseWebSocket:
            _flow.deadlines[SKHTTPDeadlineWrite] = DBL_MAX;
            if (_ws.sent && (_ws.received || _ws.aborting)) {
                [self closeGracefully];
                return;
            }
            [self rearmTimer];
            break;
        default:
            break;
    }
}

#pragma mark - Streaming uploads

- (NSUInteger)uploadAllowance {
    return sk_upload_allowance(&_flow, [self.server availableUploadBufferedBytes]);
}

- (NSInteger)queueUploadBytes:(const uint8_t *)bytes length:(NSUInteger)length {
    SKHTTPTransportServer *server = self.server;
    if (server == nil || self.receiver == nil) return 499;
    if (![server reserveUploadBufferedBytes:length]) return 503;
    if (sk_upload_push(&_upload, &_flow, bytes, length, self.configuration.maxUploadChunkBytes)) return 0;
    [server releaseUploadBufferedBytes:length];
    return 503;
}

- (void)releaseUploadBuffers {
    size_t n = sk_upload_clear(&_upload, &_flow);
    if (n) [self.server releaseUploadBufferedBytes:n];
}

- (void)deliverNextUploadChunk {
    if (_flow.phase != SKHTTPConnectionPhaseStreaming || _flow.pending != 0) return;
    sk_buffer buffer = sk_upload_take(&_upload);
    if (!buffer.length) {
        if (_flow.upload_complete) [self finishStreamingUpload];
        else if ([self uploadAllowance] > 0) [self resumeReading];
        return;
    }
    SKHTTPTransportServer *server = self.server;
    uint64_t token = [server nextToken];
    _flow.pending = token;
    NSData *chunk = SKTakeBuffer(&buffer);
    id<SKHTTPRequestBodyReceiver> receiver = self.receiver;
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKHTTPRequestBodyChunkCompletion completion = ^(NSError *error) {
        SKSubmit(queue, ^{
            [weakSelf acknowledgeChunkWithToken:token error:error failed:NO];
        });
    };
    dispatch_async(server.handlerQueue, ^{
        @autoreleasepool {
            @try {
                [receiver receiveData:chunk completion:completion];
            } @catch (__unused NSException *exception) {
                SKSubmit(queue, ^{
                    [weakSelf acknowledgeChunkWithToken:token error:nil failed:YES];
                });
            }
        }
    });
}

- (void)acknowledgeChunkWithToken:(uint64_t)token error:(NSError *)error failed:(BOOL)failed {
    if (!sk_complete_callback(&_flow, SKHTTPConnectionPhaseStreaming, token)) return;
    size_t n = sk_upload_ack(&_upload, &_flow);
    if (n) [self.server releaseUploadBufferedBytes:n];
    if (error != nil || failed) {
        [self failUploadWithStatus:500 reason:@"Upload receiver failed"];
        return;
    }
    _flow.deadlines[SKHTTPDeadlineUploadIdle] = sk_now() + _flow.config.upload_idle;
    [self processInput];
    [self deliverNextUploadChunk];
    if (_flow.phase == SKHTTPConnectionPhaseStreaming && _flow.eof && !_flow.upload_complete &&
        _input.length == 0) {
        [self failUploadWithStatus:400 reason:@"Incomplete upload body"];
        return;
    }
    [self rearmTimer];
}

- (void)finishStreamingUpload {
    SKHTTPTransportServer *server = self.server;
    sk_enter(&_flow, SKHTTPConnectionPhaseFinalizing, sk_now());
    [self rearmTimer];
    uint64_t token = [server nextToken];
    _flow.pending = token;
    id<SKHTTPRequestBodyReceiver> receiver = self.receiver;
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKHTTPRequestBodyFinishCompletion completion = ^(SKHTTPResponse *response) {
        SKSubmit(queue, ^{
            SKHTTPTransportConnection *connection = weakSelf;
            if (connection == nil || !sk_complete_callback(&connection->_flow, SKHTTPConnectionPhaseFinalizing, token)) return;
            [connection sendResponse:response];
        });
    };
    [self resumeReading];
    dispatch_async(server.handlerQueue, ^{
        @autoreleasepool {
            @try {
                [receiver finishWithCompletion:completion];
            } @catch (__unused NSException *exception) {
                SKSubmit(queue, ^{
                    SKHTTPTransportConnection *connection = weakSelf;
                    if (connection == nil || !sk_complete_callback(&connection->_flow, SKHTTPConnectionPhaseFinalizing, token)) return;
                    [connection failUploadWithStatus:500 reason:@"Upload receiver failed"];
                });
            }
        }
    });
}

+ (void)cancelReceiver:(id<SKHTTPRequestBodyReceiver>)receiver
                status:(NSInteger)status
                reason:(NSString *)reason
                 queue:(dispatch_queue_t)queue {
    if (receiver == nil) return;
    NSError *error = [NSError errorWithDomain:SKHTTPServerErrorDomain
                                         code:status
                                     userInfo:@{ NSLocalizedDescriptionKey: reason ?: @"Upload cancelled." }];
    dispatch_async(queue ?: dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        @try {
            [receiver cancelWithError:error];
        } @catch (__unused NSException *exception) {
        }
    });
}

/// Cancels the receiver exactly once and releases upload capacity.
- (void)cancelUploadWithStatus:(NSInteger)status reason:(NSString *)reason {
    id<SKHTTPRequestBodyReceiver> receiver = self.receiver;
    self.receiver = nil;
    _flow.pending = 0;
    [self releaseUploadBuffers];
    if (self.ownsStreamingSlot) [self.server releaseStreamingUploadSlot];
    self.ownsStreamingSlot = NO;
    self.parser.bodyHandler = nil;
    [SKHTTPTransportConnection cancelReceiver:receiver status:status reason:reason queue:self.server.handlerQueue];
}

- (void)failUploadWithStatus:(NSInteger)status reason:(NSString *)reason {
    if (_flow.phase == SKHTTPConnectionPhaseClosed) return;
    [self cancelUploadWithStatus:status reason:reason];
    _flow.close_after = YES;
    _flow.pending = 0;
    [self sendResponse:[SKHTTPResponse text:reason ?: @"Upload failed" statusCode:status]];
}

#pragma mark - WebSocket upgrade

- (void)beginUpgrade {
    SKHTTPTransportServer *server = self.server;
    SKHTTPRequestParser *parser = self.parser;
    self.requestHead = parser.requestHead;
    _flow.requests += 1;
    id<SKHTTPServerDelegate> delegate = server.delegate;
    if (server == nil || server.shuttingDown) {
        sk_enter(&_flow, SKHTTPConnectionPhaseHandler, sk_now());
        [self rejectWithStatus:503 reason:@"Service Unavailable"];
        return;
    }
    NSString *accept = [SKWebSocketCodec acceptValueForClientKey:parser.webSocketKey ?: @""];
    if (accept == nil ||
        ![delegate respondsToSelector:@selector(HTTPServer:didReceiveWebSocketUpgrade:completion:)] ||
        ![delegate respondsToSelector:@selector(HTTPServer:webSocket:didReceiveMessage:completion:)]) {
        sk_enter(&_flow, SKHTTPConnectionPhaseHandler, sk_now());
        [self rejectWithStatus:400 reason:@"WebSocket upgrade is not accepted"];
        return;
    }
    sk_enter(&_flow, SKHTTPConnectionPhaseUpgradeDecision, sk_now());
    self.upgradeRequest = self.requestHead;
    NSArray<NSString *> *offered = parser.offeredSubprotocols;
    uint64_t token = [server nextToken];
    _flow.pending = token;
    [self rearmTimer];
    // Early WebSocket bytes are held, never parsed as HTTP. Watch only for a
    // peer close until the application decides.
    if (_input.length > SKHTTPMaximumHeldUpgradeBytes) {
        [self closeNow];
        return;
    }
    [self resumeReading];

    __weak typeof(self) weakSelf = self;
    __weak SKHTTPTransportServer *weakServer = server;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKHTTPRequest *request = self.upgradeRequest;
    SKWebSocketUpgradeCompletion completion = ^(BOOL accepted, NSString *subprotocol, SKHTTPResponse *rejection) {
        SKSubmit(queue, ^{
            SKHTTPTransportConnection *connection = weakSelf;
            BOOL current = connection != nil && sk_complete_callback(&connection->_flow, SKHTTPConnectionPhaseUpgradeDecision, token);
            BOOL validSubprotocol = subprotocol.length == 0 || [offered containsObject:subprotocol];
            if (!current || !accepted || !validSubprotocol) {
                if (accepted) [SKHTTPTransportConnection notifyUpgradeCancelled:request server:weakServer];
                if (!current) return;
                connection.upgradeRequest = nil;
                [connection rejectUpgradeWithResponse:accepted ? nil : rejection];
                return;
            }
            [connection acceptUpgradeWithAcceptValue:accept subprotocol:subprotocol];
        });
    };
    dispatch_async(server.handlerQueue, ^{
        @autoreleasepool {
            @try {
                [delegate HTTPServer:server didReceiveWebSocketUpgrade:request completion:completion];
            } @catch (__unused NSException *exception) {
                completion(NO, nil, [SKHTTPResponse text:@"Internal Server Error" statusCode:500]);
            }
        }
    });
}

+ (void)notifyUpgradeCancelled:(SKHTTPRequest *)request server:(SKHTTPTransportServer *)server {
    id<SKHTTPServerDelegate> delegate = server.delegate;
    if (request == nil || server == nil ||
        ![delegate respondsToSelector:@selector(HTTPServer:webSocketUpgradeDidCancelForRequest:)]) return;
    dispatch_async(server.handlerQueue, ^{
        [delegate HTTPServer:server webSocketUpgradeDidCancelForRequest:request];
    });
}

- (void)rejectUpgradeWithResponse:(SKHTTPResponse *)rejection {
    sk_enter(&_flow, SKHTTPConnectionPhaseHandler, sk_now());
    _flow.close_after = YES;
    // Held bytes were sent speculatively as WebSocket frames; they are
    // discarded by the lingering close and never interpreted as HTTP.
    _input.length = 0;
    [self sendResponse:rejection ?: [SKHTTPResponse text:@"Forbidden" statusCode:403]];
}

- (void)acceptUpgradeWithAcceptValue:(NSString *)accept subprotocol:(NSString *)subprotocol {
    SKHTTPTransportServer *server = self.server;
    sk_enter(&_flow, SKHTTPConnectionPhaseWebSocket, sk_now());
    self.webSocket = YES;
    self.parser = nil;
    __weak SKHTTPTransportServer *weakServer = server;
    SKWebSocketCodecReserveBlock reserve = ^BOOL(NSUInteger bytes) {
        return [weakServer reserveWebSocketIncomingBytes:bytes];
    };
    SKWebSocketCodecReleaseBlock releaseBytes = ^(NSUInteger bytes) {
        [weakServer releaseWebSocketIncomingBytes:bytes];
    };
    self.codec = [[SKWebSocketCodec alloc]
        initWithMaximumMessageBytes:self.configuration.maxWebSocketMessageBytes
                   maximumFragments:self.configuration.maxWebSocketFragmentsPerMessage
                            reserve:reserve
                            release:releaseBytes];
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKQueueCapture handlerQueue = SKCaptureQueue(server.handlerQueue);
    SKWebSocketEnqueueBlock enqueue = ^(SKWebSocketMessageType type, NSData *data,
                                        SKWebSocketSendCompletion completion) {
        SKSubmit(queue, ^{
            SKWebSocketSendResult result = SKWebSocketSendResultClosed;
            SKHTTPTransportConnection *connection = weakSelf;
            if (connection) result = [connection enqueueMessageOfType:type data:data];
            dispatch_async(SKCapturedQueue(handlerQueue), ^{ completion(result); });
        });
    };
    SKWebSocketCloseBlock closeSocket = ^(NSUInteger code, NSString *reason) {
        SKSubmit(queue, ^{
            [weakSelf closeWebSocketWithCode:code reason:reason];
        });
    };
    self.socket = [[SKWebSocket alloc] initWithSubprotocol:subprotocol.length > 0 ? subprotocol : nil
                                                  enqueue:enqueue close:closeSocket];
    self.webSocketEventQueue = dispatch_queue_create_with_target("com.serverkit.http.websocket",
                                                                 DISPATCH_QUEUE_SERIAL, SKCapturedQueue(handlerQueue));
    // Announce the open before writing the 101 so that any later close
    // notification on the same serial queue is always ordered after it.
    id<SKHTTPServerDelegate> delegate = server.delegate;
    SKWebSocket *socket = self.socket;
    SKHTTPRequest *request = self.upgradeRequest;
    self.upgradeRequest = nil;
    if ([delegate respondsToSelector:@selector(HTTPServer:webSocketDidOpen:request:)]) {
        dispatch_async(self.webSocketEventQueue, ^{
            [delegate HTTPServer:server webSocketDidOpen:socket request:request];
        });
    }
    [self enqueueData:[SKHTTPResponseSerializer webSocketAcceptHeadWithAcceptValue:accept subprotocol:subprotocol]
                 kind:SK_OUT_CONTROL
       webSocketBytes:0];
    [self flushOutput];
    [self processInput];
    if (_flow.phase == SKHTTPConnectionPhaseWebSocket) [self resumeReading];
}

#pragma mark - WebSocket session

- (SKWebSocketSendResult)enqueueMessageOfType:(SKWebSocketMessageType)type data:(NSData *)data {
    if (_flow.phase != SKHTTPConnectionPhaseWebSocket || _ws.sent) return SKWebSocketSendResultClosed;
    NSUInteger length = data.length;
    if (length > self.configuration.maxWebSocketMessageBytes) return SKWebSocketSendResultInvalidMessage;
    if (!sk_ws_queue(&_ws, length, self.configuration.maxWebSocketQueuedMessagesPerConnection,
                     self.configuration.maxWebSocketQueuedBytesPerConnection))
        return SKWebSocketSendResultBackpressure;
    if (![self.server reserveWebSocketOutgoingBytes:length]) {
        sk_ws_dequeue(&_ws, length, true);
        return SKWebSocketSendResultBackpressure;
    }
    uint8_t opcode = type == SKWebSocketMessageTypeText ? SKWSOpcodeText : SKWSOpcodeBinary;
    if (![self enqueueData:[SKWebSocketCodec frameWithOpcode:opcode payload:data ?: [NSData data]]
                 kind:SK_OUT_MESSAGE
       webSocketBytes:length]) return SKWebSocketSendResultClosed;
    [self flushOutput];
    return SKWebSocketSendResultAccepted;
}

- (void)processWebSocketInput {
    while (_flow.phase == SKHTTPConnectionPhaseWebSocket && _input.length > 0 &&
           _ws.token == 0 && !_ws.received) {
        SKWebSocketCodecEvent *event = nil;
        NSUInteger consumed = [self.codec consumeBytes:_input.bytes length:_input.length event:&event];
        sk_consume(&_input, consumed);
        if (event == nil) {
            if (consumed == 0) return;
            continue;
        }
        switch (event.type) {
            case SKWebSocketCodecEventMessage:
                [self deliverMessage:event];
                break;
            case SKWebSocketCodecEventPing:
                [self queuePongWithPayload:event.payload];
                break;
            case SKWebSocketCodecEventPong:
                break;
            case SKWebSocketCodecEventClose:
                [self handlePeerCloseWithCode:event.closeCode reason:event.closeReason];
                return;
            case SKWebSocketCodecEventFailure:
                [self failWebSocketWithCode:event.closeCode reason:nil];
                return;
        }
    }
}

- (void)deliverMessage:(SKWebSocketCodecEvent *)event {
    SKHTTPTransportServer *server = self.server;
    if (_ws.sent) return; // Data after our close frame is ignored.
    id<SKHTTPServerDelegate> delegate = server.delegate;
    if (![delegate respondsToSelector:@selector(HTTPServer:webSocket:didReceiveMessage:completion:)]) {
        [self failWebSocketWithCode:SKWSCloseInternalError reason:nil];
        return;
    }
    uint64_t token = [server nextToken];
    _ws.token = token;
    _flow.deadlines[SKHTTPDeadlineWebSocketMessage] = sk_now() + _flow.config.message;
    [self rearmTimer];
    SKWebSocketMessage *message = [[SKWebSocketMessage alloc] initWithType:event.messageType data:event.payload];
    SKWebSocket *socket = self.socket;
    __weak typeof(self) weakSelf = self;
    SKQueueCapture queue = SKCaptureConnection(self);
    SKWebSocketMessageCompletion completion = ^{
        SKSubmit(queue, ^{
            [weakSelf messageConsumedWithToken:token];
        });
    };
    dispatch_async(self.webSocketEventQueue ?: server.handlerQueue, ^{
        @autoreleasepool {
            [delegate HTTPServer:server webSocket:socket didReceiveMessage:message completion:completion];
        }
    });
}

- (void)messageConsumedWithToken:(uint64_t)token {
    if (_ws.token != token || _flow.phase != SKHTTPConnectionPhaseWebSocket) return;
    _ws.token = 0;
    _flow.deadlines[SKHTTPDeadlineWebSocketMessage] = DBL_MAX;
    [self processWebSocketInput];
    [self rearmTimer];
    if (_flow.phase == SKHTTPConnectionPhaseWebSocket) [self resumeReading];
}

- (void)queuePongWithPayload:(NSData *)payload {
    if (_ws.sent) return;
    NSData *frame = [SKWebSocketCodec frameWithOpcode:SKWSOpcodePong payload:payload];
    if ([self enqueueData:frame kind:SK_OUT_PONG webSocketBytes:0]) [self flushOutput];
}

- (void)queueCloseFrameWithCode:(NSUInteger)code reason:(NSString *)reason payloadless:(BOOL)payloadless {
    NSData *frame = payloadless ? [SKWebSocketCodec frameWithOpcode:SKWSOpcodeClose payload:[NSData data]]
                                : [SKWebSocketCodec closeFrameWithCode:code reason:reason];
    [self enqueueData:frame kind:SK_OUT_CONTROL webSocketBytes:0];
}

- (void)handlePeerCloseWithCode:(NSUInteger)code reason:(NSString *)reason {
    self.closeReason = reason;
    if (sk_ws_close(&_ws, SK_WS_PEER, code, _flow.deadlines, sk_now())) {
        sk_drop_messages(&_output);
        [self queueCloseFrameWithCode:code reason:nil payloadless:code == SKWSCloseNoStatus];
    }
    [self rearmTimer];
    [self flushOutput];
}

/// Application-initiated close: queued messages are sent first, then the close
/// frame; the connection closes when the peer answers or after a deadline.
- (void)closeWebSocketWithCode:(NSUInteger)code reason:(NSString *)reason {
    if (_flow.phase != SKHTTPConnectionPhaseWebSocket || _ws.sent) return;
    NSUInteger safeCode = [SKWebSocketCodec isSendableCloseCode:code] ? code : SKWSCloseNormal;
    sk_ws_close(&_ws, SK_WS_LOCAL, safeCode, _flow.deadlines, sk_now());
    self.closeReason = reason;
    self.socket.open = NO;
    [self queueCloseFrameWithCode:safeCode reason:reason payloadless:NO];
    [self rearmTimer];
    [self flushOutput];
}

/// Protocol failure, policy failure, or shutdown: unsent messages are dropped,
/// the close frame goes out next, and the connection closes once it is written.
- (void)failWebSocketWithCode:(NSUInteger)code reason:(NSString *)reason {
    if (_flow.phase != SKHTTPConnectionPhaseWebSocket) return;
    if (sk_ws_close(&_ws, SK_WS_ABORT, code, _flow.deadlines, sk_now())) {
        self.closeReason = reason;
        self.socket.open = NO;
        sk_drop_messages(&_output);
        [self queueCloseFrameWithCode:code reason:reason payloadless:NO];
    }
    [self rearmTimer];
    [self flushOutput];
}

- (void)finishWebSocketSession {
    if (!self.webSocket || _ws.finished) return;
    _ws.finished = YES;
    SKWebSocket *socket = self.socket;
    socket.open = NO;
    [self.codec invalidate];
    SKHTTPTransportServer *server = self.server;
    id<SKHTTPServerDelegate> delegate = server.delegate;
    if (socket && [delegate respondsToSelector:@selector(HTTPServer:webSocketDidClose:code:reason:)]) {
        NSUInteger code = (_ws.received || _ws.sent) ? _ws.code : SKWSCloseAbnormal;
        NSString *reason = self.closeReason;
        dispatch_async(self.webSocketEventQueue ?: server.handlerQueue, ^{
            [delegate HTTPServer:server webSocketDidClose:socket code:code reason:reason];
        });
    }
}

#pragma mark - Deadlines

- (void)rearmTimer {
#ifdef __linux__
    if (_watch) {
        sk_epoll_deadline(_watch, sk_next_deadline(_flow.deadlines));
        return;
    }
#endif
    if (self.timerSource == NULL) return;
    NSTimeInterval earliest = sk_next_deadline(_flow.deadlines);
    if (earliest == DBL_MAX) {
        dispatch_source_set_timer(self.timerSource, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        return;
    }
    NSTimeInterval delay = MAX(0.0, earliest - SKHTTPMonotonicTime());
    dispatch_source_set_timer(self.timerSource,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(0.001 * NSEC_PER_SEC));
}

- (void)timerFired {
    if (_flow.phase == SKHTTPConnectionPhaseClosed) return;
    switch (sk_expiration(_flow.phase, _flow.deadlines, SKHTTPMonotonicTime())) {
        case SKHTTPDeadlineCount: [self rearmTimer]; return;
        case SKHTTPDeadlineHeader:
        case SKHTTPDeadlineBody:
            if (_flow.phase == SKHTTPConnectionPhaseHead && !self.parser.receivedAnyBytes && _flow.requests > 0)
                [self closeNow];
            else [self rejectWithStatus:408 reason:_flow.phase == SKHTTPConnectionPhaseHead
                    ? @"Request headers timed out." : @"Request body timed out."];
            return;
        case SKHTTPDeadlineAdmission:
        case SKHTTPDeadlineHandler:
            _flow.pending = 0;
            _flow.close_after = YES;
            [self sendResponse:[SKHTTPResponse text:@"Gateway Timeout" statusCode:504]];
            return;
        case SKHTTPDeadlineUploadTotal: [self failUploadWithStatus:408 reason:@"Upload total timeout"]; return;
        case SKHTTPDeadlineUploadIdle: [self failUploadWithStatus:408 reason:@"Upload receive timeout"]; return;
        case SKHTTPDeadlineFinalization: [self failUploadWithStatus:504 reason:@"Upload finalization timeout"]; return;
        case SKHTTPDeadlineUpgrade:
            _flow.pending = 0;
            self.upgradeRequest = nil;
            [self rejectUpgradeWithResponse:[SKHTTPResponse text:@"Gateway Timeout" statusCode:504]];
            return;
        case SKHTTPDeadlineWebSocketMessage:
            [self failWebSocketWithCode:SKWSClosePolicyViolation reason:@"Message processing timed out"];
            return;
        default: [self closeNow]; return;
    }
}
@end
