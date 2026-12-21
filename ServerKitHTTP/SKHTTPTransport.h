#import "../Platform/SKPlatform.h"
// Private declarations shared by the default ServerKitHTTP transport runtime.
//
// Threading model: the server's serial transport queue (the control queue)
// owns the listener, accepting, and the shutdown sequence. Each connection is
// assigned to one of several serial connection queues (one per core, at most
// 16) or a native Linux loop. Its state and callbacks stay on that owner.
// The connection table, connection counts, and aggregate budgets are shared by
// all connection queues and guarded by a lock inside the server. Delegate and
// application callbacks run on the concurrent handler queue and re-enter a
// connection only by dispatching onto its queue with a single-use token, so a
// late or duplicate completion can never act on a later request.

#import <Foundation/Foundation.h>

#import "SKHTTPServer.h"
#import "SKHTTPServerConfiguration.h"

#ifdef __linux__
#import "Linux/SKHTTPEventLoop.h"
void SKHTTPConnectionReady(void * _Nonnull context, unsigned ready);
#endif

@class SKHTTPTransportConnection;

NS_ASSUME_NONNULL_BEGIN

@interface SKHTTPTransportServer : NSObject <SKHTTPServer>

- (instancetype)initWithConfiguration:(SKHTTPServerConfiguration *)configuration
                              delegate:(id<SKHTTPServerDelegate>)delegate NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, copy, readonly) SKHTTPServerConfiguration *configuration;
@property (nonatomic, weak, readonly, nullable) id<SKHTTPServerDelegate> delegate;
@property (nonatomic, SK_DISPATCH_PROPERTY, readonly) dispatch_queue_t transportQueue;
@property (nonatomic, SK_DISPATCH_PROPERTY, readonly) dispatch_queue_t handlerQueue;

// Safe from any queue.
@property (atomic, assign, readonly) BOOL shuttingDown;
/// Fixed when the server starts: the delegate's request callbacks run directly
/// on the connection queue (see SKHTTPServerDelegate).
@property (nonatomic, assign, readonly) BOOL inlineRequestCallbacks;
/// Fixed when the server starts: the delegate implements
/// -HTTPServer:shouldAdmitRequestHeaders:.
@property (nonatomic, assign, readonly) BOOL delegateFiltersAdmission;
- (uint64_t)nextToken;
#ifdef __linux__
- (nullable SKHTTPEventLoop *)loopForQueue:(dispatch_queue_t)queue;
#endif

- (BOOL)reserveRequestBodyBytes:(NSUInteger)bytes;
- (void)releaseRequestBodyBytes:(NSUInteger)bytes;
- (BOOL)reserveResponseBytes:(NSUInteger)bytes;
- (void)releaseResponseBytes:(NSUInteger)bytes;
- (NSUInteger)availableUploadBufferedBytes;
- (BOOL)reserveUploadBufferedBytes:(NSUInteger)bytes;
- (void)releaseUploadBufferedBytes:(NSUInteger)bytes;
- (BOOL)acquireStreamingUploadSlot;
- (void)releaseStreamingUploadSlot;
- (BOOL)reserveWebSocketIncomingBytes:(NSUInteger)bytes;
- (void)releaseWebSocketIncomingBytes:(NSUInteger)bytes;
- (BOOL)reserveWebSocketOutgoingBytes:(NSUInteger)bytes;
- (void)releaseWebSocketOutgoingBytes:(NSUInteger)bytes;

/// Called when a connection finishes its work and enters lingering close. The
/// connection stops counting toward maxConcurrentConnections; lingering
/// connections are capped separately at the same number. Returns NO when that
/// cap is reached, in which case the connection closes immediately instead.
- (BOOL)connectionWillLinger:(SKHTTPTransportConnection *)connection;
- (void)connectionDidClose:(SKHTTPTransportConnection *)connection;
- (void)logEvent:(NSString *)event fields:(NSDictionary<NSString *, NSString *> *)fields;

@end

@interface SKHTTPTransportConnection : NSObject

- (instancetype)initWithServer:(SKHTTPTransportServer *)server
                         queue:(dispatch_queue_t)queue
                    descriptor:(int)descriptor
                 remoteAddress:(NSString *)remoteAddress
                    identifier:(uint64_t)identifier NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, assign, readonly) uint64_t identifier;
/// The serial queue that owns this connection.
@property (nonatomic, SK_DISPATCH_PROPERTY, readonly) dispatch_queue_t queue;
@property (atomic, assign, readonly, getter=isWebSocket) BOOL webSocket;
/// Server lock only: whether the connection has moved to the lingering count.
@property (nonatomic, assign) BOOL countedAsLingering;

// Submit to the connection's serial owner from any thread.
- (void)enqueue:(dispatch_block_t)work;

// Connection queue only.
- (void)start;
/// Stops new work on this connection: idle connections close, in-flight HTTP
/// responses finish without keep-alive, uploads are cancelled with 503, and
/// WebSockets receive close code 1012.
- (void)beginShutdown;
/// Closes immediately and releases every reservation exactly once.
- (void)forceClose;

@end

NS_ASSUME_NONNULL_END
