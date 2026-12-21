#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runtime configuration read when the server starts.
@interface SKConfiguration : NSObject <NSCopying>

/// Maximum number of route handlers that run concurrently; a request that
/// arrives while this many are running is answered 503. Defaults to 16 (64 with
/// production defaults).
@property (nonatomic, assign) NSInteger maxConcurrentRequests;

/// Maximum number of client HTTP connections served at once, up to 1024.
/// Connections that have finished and are only completing a graceful close do
/// not count. Defaults to 64 (256 with production defaults).
@property (nonatomic, assign) NSUInteger maxConcurrentConnections;

/// Linux uses epoll for accepted sockets by default. Set this to NO or set
/// SERVERKIT_HTTP_TRANSPORT=dispatch to use libdispatch. macOS requires NO.
@property (nonatomic, assign) BOOL useEpoll;

/// Maximum number of background jobs that run concurrently. Defaults to 2.
@property (nonatomic, assign) NSInteger maxConcurrentJobs;

/// Maximum number of accepted background jobs, including running and waiting
/// jobs. Defaults to 100.
@property (nonatomic, assign) NSUInteger maxPendingJobs;

/// Number of in-memory retries after a background job raises an exception.
/// Defaults to 0.
@property (nonatomic, assign) NSUInteger maxJobRetryAttempts;

/// Request handler timeout in seconds. Defaults to 30 seconds. This bounds how
/// long the HTTP layer waits and sets `SKRequest.deadline`; handlers and
/// blocking clients must cooperate with the deadline.
@property (nonatomic, assign) NSTimeInterval requestTimeout;

/// Maximum total time to read one HTTP request from an accepted connection.
/// Defaults to 30 seconds.
@property (nonatomic, assign) NSTimeInterval connectionTimeout;

/// Maximum time to receive a complete request line and headers. Defaults to 10
/// seconds.
@property (nonatomic, assign) NSTimeInterval requestHeaderTimeout;

/// Maximum time to receive the request body after headers are parsed. Defaults
/// to 30 seconds.
@property (nonatomic, assign) NSTimeInterval requestBodyTimeout;

/// Maximum accepted request body size in bytes. Defaults to 10 MiB. Set to 0
/// to allow empty bodies only.
@property (nonatomic, assign) NSUInteger maxRequestBodyBytes;

/// Maximum request-body bytes retained across all active requests. Defaults to
/// 32 MiB and must be at least maxRequestBodyBytes.
@property (nonatomic, assign) NSUInteger maxAggregateRequestBodyBytes;

/// Bounded raw-body streaming upload limits. The framework ceiling is
/// intentionally separate from the ordinary buffered request-body limit.
@property (nonatomic, assign) NSUInteger maxUploadChunkBytes;
@property (nonatomic, assign) NSUInteger maxUploadBufferedBytesPerRequest;
@property (nonatomic, assign) NSUInteger maxAggregateUploadBufferedBytes;
@property (nonatomic, assign) NSUInteger maxConcurrentStreamingUploads;
@property (nonatomic, assign) unsigned long long maxStreamingRequestBodyBytes;
@property (nonatomic, assign) NSTimeInterval uploadAdmissionTimeout;
@property (nonatomic, assign) NSTimeInterval uploadReceiveIdleTimeout;
@property (nonatomic, assign) NSTimeInterval uploadReceiveTotalTimeout;
@property (nonatomic, assign) NSTimeInterval uploadFinalizationTimeout;

/// Maximum serialized response bytes retained across all active socket writes.
/// Defaults to 32 MiB.
/// Also caps each built-in static-file read before allocation (oversize: 503).
/// Application-owned response bodies are separate from the transport budget.
@property (nonatomic, assign) NSUInteger maxAggregateResponseBytes;

/// WebSocket message, fragmentation, and outbound queue limits. Defaults are
/// 64 KiB per message, 128 fragments, 32 queued messages, and 256 KiB queued
/// per connection. Aggregate incoming and outgoing limits default to 8 MiB.
@property (nonatomic, assign) NSUInteger maxWebSocketMessageBytes;
@property (nonatomic, assign) NSUInteger maxWebSocketFragmentsPerMessage;
@property (nonatomic, assign) NSUInteger maxWebSocketQueuedMessagesPerConnection;
@property (nonatomic, assign) NSUInteger maxWebSocketQueuedBytesPerConnection;
@property (nonatomic, assign) NSUInteger maxAggregateWebSocketIncomingBytes;
@property (nonatomic, assign) NSUInteger maxAggregateWebSocketOutgoingBytes;

/// Time allowed for upgrade authorization and application consumption of a
/// received message. Defaults to 5 and 10 seconds.
@property (nonatomic, assign) NSTimeInterval webSocketUpgradeTimeout;
@property (nonatomic, assign) NSTimeInterval webSocketMessageTimeout;

/// Numeric address used by the HTTP transport. Defaults to loopback
/// (`127.0.0.1`) so a new app is not exposed to the network accidentally.
@property (nonatomic, copy) NSString *bindAddress;

/// Maximum request-target size. Defaults to 8 KiB.
@property (nonatomic, assign) NSUInteger maxRequestTargetBytes;

/// Maximum request-line size, including method, target, version, and CRLF.
/// Defaults to 8 KiB plus framing room.
@property (nonatomic, assign) NSUInteger maxRequestLineBytes;

/// Maximum request head size, including request line and headers. Defaults to
/// 32 KiB.
@property (nonatomic, assign) NSUInteger maxRequestHeaderBytes;

/// Maximum number of request headers. Defaults to 100.
@property (nonatomic, assign) NSUInteger maxRequestHeaderCount;

/// Maximum request header name size. Defaults to 128 bytes.
@property (nonatomic, assign) NSUInteger maxRequestHeaderNameBytes;

/// Maximum request header value size. Defaults to 8 KiB.
@property (nonatomic, assign) NSUInteger maxRequestHeaderValueBytes;

/// HTTP methods allowed through the transport. Defaults to GET, HEAD, POST,
/// PUT, PATCH, DELETE, and OPTIONS.
@property (nonatomic, copy) NSSet<NSString *> *allowedHTTPMethods;

/// Allowed Host values before a request reaches routing. Empty means host
/// authorization is disabled. Values are case-insensitive; entries beginning
/// with "*." match subdomains only.
@property (nonatomic, copy) NSSet<NSString *> *allowedHosts;

/// Immediate proxy remote addresses whose X-Forwarded-For, X-Forwarded-Host,
/// and X-Forwarded-Proto headers may be trusted. Empty means forwarded headers
/// are ignored.
@property (nonatomic, copy) NSSet<NSString *> *trustedProxyAddresses;

/// Kernel listen backlog. Defaults to 128.
@property (nonatomic, assign) NSUInteger listenBacklog;

/// Whether completed requests are logged. Defaults to YES.
@property (nonatomic, assign) BOOL logRequests;

/// Whether background job lifecycle events are logged. Defaults to YES.
@property (nonatomic, assign) BOOL logJobs;

/// Whether request headers are included in request logs. Defaults to NO.
@property (nonatomic, assign) BOOL logRequestHeaders;

/// Whether request bodies are included in request logs. Defaults to NO.
@property (nonatomic, assign) BOOL logRequestBody;

/// Maximum number of request body bytes to include in logs. Defaults to 4096.
@property (nonatomic, assign) NSUInteger maxLoggedRequestBodyBytes;

/// Case-insensitive request header names whose values are redacted in logs.
@property (nonatomic, copy) NSSet<NSString *> *redactedRequestHeaderNames;

/// When YES, malformed JSON requests are rejected with 400 before reaching
/// route handlers. Defaults to NO.
@property (nonatomic, assign) BOOL rejectMalformedJSONRequests;

/// Whether HTTP/1.1 keep-alive is allowed. Defaults to YES.
@property (nonatomic, assign) BOOL enableKeepAlive;

/// Maximum requests served on one keep-alive connection. Defaults to 100.
@property (nonatomic, assign) NSUInteger maxKeepAliveRequests;

/// Maximum idle time waiting for the next keep-alive request. Defaults to 5
/// seconds.
@property (nonatomic, assign) NSTimeInterval keepAliveIdleTimeout;

/// Time to wait for in-flight HTTP requests and jobs during shutdown. Defaults
/// to 5 seconds. Zero means immediate shutdown.
@property (nonatomic, assign) NSTimeInterval gracefulShutdownTimeout;

/// Whether startup, shutdown, timeout, and back-pressure events are logged.
/// Defaults to YES.
@property (nonatomic, assign) BOOL logOperationalEvents;

/// Number of worker processes, 1...64. Defaults to 1: one process, exactly as
/// before. With more than one, -listenOnPort: turns the process into a
/// supervisor that opens the listening socket once and starts this many copies
/// of the executable that share it; see "Multiple worker processes" in the
/// developer documentation for what changes for in-memory state. The
/// SERVERKIT_WORKERS environment variable, when set, overrides this value.
@property (nonatomic, assign) NSUInteger workerCount;

+ (instancetype)defaultConfiguration;

/// Returns a configuration with conservative production defaults for apps
/// running behind a reverse proxy.
+ (instancetype)productionConfiguration;

/// Applies conservative production defaults in place. Call this before
/// overriding app-specific limits.
- (void)applyProductionDefaults;

@end

NS_ASSUME_NONNULL_END
