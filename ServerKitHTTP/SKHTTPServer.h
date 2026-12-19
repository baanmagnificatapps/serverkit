#import <Foundation/Foundation.h>
#include <sys/types.h>

@class SKHTTPRequest;
@class SKHTTPResponse;
@class SKHTTPServerConfiguration;
@class SKWebSocket;
@class SKWebSocketMessage;
@protocol SKHTTPServer;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const SKHTTPServerErrorDomain;

typedef NS_ENUM(NSInteger, SKHTTPServerErrorCode) {
    SKHTTPServerErrorInvalidConfiguration = 1,
    SKHTTPServerErrorSocketCreation = 2,
    SKHTTPServerErrorBind = 3,
    SKHTTPServerErrorListen = 4
};

typedef void (^SKHTTPResponseCompletion)(SKHTTPResponse *response);
typedef void (^SKHTTPRequestBodyChunkCompletion)(NSError * _Nullable error);
typedef void (^SKHTTPRequestBodyFinishCompletion)(SKHTTPResponse *response);

/// Transport-facing streaming sink. Implementations may call completions from
/// any queue. A chunk completion releases ownership of that immutable chunk.
@protocol SKHTTPRequestBodyReceiver <NSObject>
- (void)receiveData:(NSData *)data completion:(SKHTTPRequestBodyChunkCompletion)completion;
- (void)finishWithCompletion:(SKHTTPRequestBodyFinishCompletion)completion;
- (void)cancelWithError:(NSError *)error;
@end

typedef NS_ENUM(NSUInteger, SKHTTPRequestBodyAdmissionDisposition) {
    SKHTTPRequestBodyAdmissionBuffer = 0,
    SKHTTPRequestBodyAdmissionStream = 1,
    SKHTTPRequestBodyAdmissionReject = 2
};

/// For streaming, receiver and maximumBodyBytes are required. For rejection,
/// rejectionResponse is used. Buffered requests continue through the ordinary
/// complete-request delegate method.
typedef void (^SKHTTPRequestBodyAdmissionCompletion)(
    SKHTTPRequestBodyAdmissionDisposition disposition,
    id<SKHTTPRequestBodyReceiver> _Nullable receiver,
    unsigned long long maximumBodyBytes,
    SKHTTPResponse * _Nullable rejectionResponse);
typedef void (^SKWebSocketUpgradeCompletion)(BOOL accepted,
                                              NSString * _Nullable subprotocol,
                                              SKHTTPResponse * _Nullable rejectionResponse);
typedef void (^SKWebSocketMessageCompletion)(void);

@protocol SKHTTPServerDelegate <NSObject>

/// The completion block is thread-safe and must be called exactly once.
- (void)HTTPServer:(id<SKHTTPServer>)server
 didReceiveRequest:(SKHTTPRequest *)request
        completion:(SKHTTPResponseCompletion)completion;

@optional
/// Return YES when -HTTPServer:didReceiveRequestHeaders:completion: and
/// -HTTPServer:didReceiveRequest:completion: never block: they only inspect the
/// request and hand application work to their own executor. The default
/// transport then calls them directly on the connection's serial queue instead
/// of on the shared handler queue, which removes two thread hops per request.
/// A blocking implementation would stall every connection on that queue.
/// Read once when the server starts. Other callbacks are unaffected.
- (BOOL)HTTPServerShouldInvokeRequestCallbacksInline:(id<SKHTTPServer>)server;

/// Return NO to have the transport buffer this request's body (within the
/// configured limits) without calling -HTTPServer:didReceiveRequestHeaders:
/// completion:. Called for every request on the connection's queue; must be
/// fast and must not block.
- (BOOL)HTTPServer:(id<SKHTTPServer>)server shouldAdmitRequestHeaders:(SKHTTPRequest *)request;

/// Called after validated headers and before request-body buffering. The
/// request is explicitly headers-only. Completion is thread-safe and must be
/// called exactly once.
- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveRequestHeaders:(SKHTTPRequest *)request
        completion:(SKHTTPRequestBodyAdmissionCompletion)completion;

/// Called before a WebSocket handshake is accepted. The completion is
/// thread-safe and must be called exactly once. A rejected upgrade may include
/// an HTTP response; otherwise the transport sends 403.
- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveWebSocketUpgrade:(SKHTTPRequest *)request
        completion:(SKWebSocketUpgradeCompletion)completion;

- (void)HTTPServer:(id<SKHTTPServer>)server
  webSocketDidOpen:(SKWebSocket *)webSocket
            request:(SKHTTPRequest *)request;

/// Called if an accepted, deferred upgrade disconnects before opening.
- (void)HTTPServer:(id<SKHTTPServer>)server
 webSocketUpgradeDidCancelForRequest:(SKHTTPRequest *)request;

/// The transport pauses reads until completion is called, providing explicit
/// inbound backpressure. Completion is thread-safe and must be called once.
- (void)HTTPServer:(id<SKHTTPServer>)server
         webSocket:(SKWebSocket *)webSocket
 didReceiveMessage:(SKWebSocketMessage *)message
        completion:(SKWebSocketMessageCompletion)completion;

- (void)HTTPServer:(id<SKHTTPServer>)server
 webSocketDidClose:(SKWebSocket *)webSocket
              code:(NSUInteger)code
            reason:(nullable NSString *)reason;

@end

/// Mockable lifecycle boundary implemented by a transport framework.
@protocol SKHTTPServer <NSObject>

@property (nonatomic, assign, readonly, getter=isRunning) BOOL running;
@property (nonatomic, assign, readonly) NSUInteger port;

@optional
/// Custom transports must return YES before an application containing a
/// streaming route can start.
@property (nonatomic, assign, readonly) BOOL supportsStreamingRequestBodies;

@required
- (BOOL)startOnPort:(NSUInteger)port error:(NSError **)error;
/// Stops the server. Server instances are single-use and cannot be restarted.
- (void)stop;

@optional
/// Duplicates a prebound AF_UNIX stream socket and starts/reapplies listening.
/// The caller retains its descriptor, but status flags and shutdown affect the
/// shared socket. Only peers with this kernel-reported effective UID are admitted.
/// A server instance is single-use, including across the two start methods.
- (BOOL)startWithListeningSocket:(int)descriptor allowedPeerUID:(uid_t)uid error:(NSError **)error;
/// Starts on an inherited, already listening TCP socket, for example one a
/// supervisor process opened and shared with several worker processes. The
/// descriptor is duplicated; the caller keeps its own. Server instances are
/// single-use across all start methods.
- (BOOL)startWithInheritedTCPListeningSocket:(int)descriptor error:(NSError **)error;
/// Asynchronous, bounded-size statistics from the transport queue. A managed
/// monitor treats a missing completion as an unresponsive transport.
- (void)statisticsWithCompletion:(void (^)(NSDictionary<NSString *, NSNumber *> *statistics))completion;

@end

@protocol SKHTTPServerFactory <NSObject>

- (id<SKHTTPServer>)serverWithConfiguration:(SKHTTPServerConfiguration *)configuration
                                    delegate:(id<SKHTTPServerDelegate>)delegate;

@end

/// Creates a nonblocking, close-on-exec TCP socket bound to a numeric
/// `bindAddress` and `port` and listening with `backlog`. Returns the
/// descriptor, or -1 and sets `error`. Used by supervisors that share one
/// listener among worker processes.
FOUNDATION_EXPORT int SKHTTPCreateTCPListeningSocket(NSString *bindAddress,
                                                     NSUInteger port,
                                                     NSUInteger backlog,
                                                     NSError * _Nullable * _Nullable error);

/// The production HTTP/1.1 and RFC 6455 WebSocket transport. It parses HTTP
/// with a private, strict llhttp build and implements WebSockets with a private
/// codec; neither llhttp nor codec types are exposed through this API.
@interface SKDefaultHTTPServerFactory : NSObject <SKHTTPServerFactory>
@end

NS_ASSUME_NONNULL_END
