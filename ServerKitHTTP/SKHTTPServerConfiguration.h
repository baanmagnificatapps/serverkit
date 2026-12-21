#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Resource and exposure limits enforced before a request reaches application code.
@interface SKHTTPServerConfiguration : NSObject <NSCopying>

/// Default transport selection for new configurations in this process.
@property (class, nonatomic, readonly) BOOL defaultUseEpoll;

/// Numeric IPv4 or IPv6 address to bind. Defaults to loopback (`127.0.0.1`).
@property (nonatomic, copy) NSString *bindAddress;

/// Maximum concurrent accepted connections. Defaults to 8; accepted range is 1...1024.
/// Connections in lingering close (response sent, waiting for the peer to
/// close) do not count; they are capped separately at the same number.
@property (nonatomic, assign) NSUInteger maxConcurrentConnections;

/// Linux uses epoll for accepted sockets by default. Set this to NO or set
/// SERVERKIT_HTTP_TRANSPORT=dispatch to use libdispatch. macOS requires NO.
@property (nonatomic, assign) BOOL useEpoll;

/// Whether HTTP/1.1 keep-alive is allowed. Defaults to YES.
@property (nonatomic, assign) BOOL enableKeepAlive;

/// Maximum requests served on one keep-alive connection. Defaults to 100;
/// accepted range is 1...10000.
@property (nonatomic, assign) NSUInteger maxKeepAliveRequests;

/// Maximum idle time waiting for the next keep-alive request. Defaults to 5;
/// accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval keepAliveIdleTimeout;

/// Time to wait for active accepted connections to finish during -stop.
/// Defaults to 5; accepted range is 0...3600. Zero means immediate close.
@property (nonatomic, assign) NSTimeInterval gracefulShutdownTimeout;

/// Whether transport lifecycle, timeout, and back-pressure events are logged.
/// Defaults to YES.
@property (nonatomic, assign) BOOL logOperationalEvents;

/// Kernel listen backlog. Defaults to 128; must be positive and is capped at INT_MAX.
@property (nonatomic, assign) NSUInteger listenBacklog;

/// Number of serial connection queues (connections are spread across them
/// and run in parallel). 0, the default, means one per active processor, at
/// most 16. Several worker processes on one machine should share the cores
/// instead of each using all of them; SKApplication sets this per worker.
@property (nonatomic, assign) NSUInteger connectionQueueCount;

/// Maximum request-target size. Defaults to 8 KiB; maximum is 64 KiB.
@property (nonatomic, assign) NSUInteger maxRequestTargetBytes;

/// Maximum request-line size, including method, target, version, and CRLF.
/// Defaults to 8 KiB plus framing room; maximum is 64 KiB.
@property (nonatomic, assign) NSUInteger maxRequestLineBytes;

/// Maximum request head size, including request line and headers. Defaults to 32 KiB;
/// maximum is 1 MiB.
@property (nonatomic, assign) NSUInteger maxRequestHeaderBytes;

/// Maximum number of request headers. Defaults to 100; maximum is 1000.
@property (nonatomic, assign) NSUInteger maxRequestHeaderCount;

/// Maximum header name size. Defaults to 128 bytes; maximum is 1 KiB.
@property (nonatomic, assign) NSUInteger maxRequestHeaderNameBytes;

/// Maximum header value size. Defaults to 8 KiB; maximum is 64 KiB.
@property (nonatomic, assign) NSUInteger maxRequestHeaderValueBytes;

/// HTTP methods allowed through the transport. Defaults to GET, HEAD, POST,
/// PUT, PATCH, DELETE, and OPTIONS.
@property (nonatomic, copy) NSSet<NSString *> *allowedHTTPMethods;

/// Maximum decoded request body size. Defaults to 10 MiB; accepted range is 0...1 GiB.
@property (nonatomic, assign) NSUInteger maxRequestBodyBytes;

/// Maximum request-body bytes retained by the transport across all active
/// requests. Defaults to 32 MiB and must be at least maxRequestBodyBytes.
@property (nonatomic, assign) NSUInteger maxAggregateRequestBodyBytes;

/// Streaming request limits. Bytes are delivered in chunks no larger than
/// maxUploadChunkBytes and remain charged until their acknowledgement.
@property (nonatomic, assign) NSUInteger maxUploadChunkBytes;
@property (nonatomic, assign) NSUInteger maxUploadBufferedBytesPerRequest;
@property (nonatomic, assign) NSUInteger maxAggregateUploadBufferedBytes;
@property (nonatomic, assign) NSUInteger maxConcurrentStreamingUploads;
/// Independent ceiling for a streaming request. Defaults to 1 GiB.
@property (nonatomic, assign) unsigned long long maxStreamingRequestBodyBytes;

/// Separate streaming lifecycle deadlines.
@property (nonatomic, assign) NSTimeInterval uploadAdmissionTimeout;
@property (nonatomic, assign) NSTimeInterval uploadReceiveIdleTimeout;
@property (nonatomic, assign) NSTimeInterval uploadReceiveTotalTimeout;
@property (nonatomic, assign) NSTimeInterval uploadFinalizationTimeout;

/// Maximum serialized response bytes retained by the transport across all
/// active writes. Defaults to 32 MiB. Capacity is reserved before copying body
/// bytes; this does not bound application-owned response bodies.
@property (nonatomic, assign) NSUInteger maxAggregateResponseBytes;

/// Maximum total time to read one request from an accepted connection.
/// Defaults to 30; accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval connectionTimeout;

/// Maximum time to receive a complete request line and headers. Defaults to 10;
/// accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval requestHeaderTimeout;

/// Maximum time to receive a complete request body after headers are parsed.
/// Defaults to 30; accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval requestBodyTimeout;

/// Per-read socket timeout in seconds. Defaults to 30; accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval readTimeout;

/// Socket write timeout in seconds. Defaults to 30; accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval writeTimeout;

/// Time allowed for the application delegate to produce a response. Defaults to 30;
/// accepted range is 0.001...3600.
@property (nonatomic, assign) NSTimeInterval handlerTimeout;

/// Maximum size of one reassembled WebSocket message. Defaults to 64 KiB.
@property (nonatomic, assign) NSUInteger maxWebSocketMessageBytes;

/// Maximum fragments accepted while assembling one message. Defaults to 128;
/// accepted range is 1...1,048,576.
@property (nonatomic, assign) NSUInteger maxWebSocketFragmentsPerMessage;

/// Maximum queued outbound messages per WebSocket. Defaults to 32.
@property (nonatomic, assign) NSUInteger maxWebSocketQueuedMessagesPerConnection;

/// Maximum queued outbound bytes per WebSocket. Defaults to 256 KiB.
@property (nonatomic, assign) NSUInteger maxWebSocketQueuedBytesPerConnection;

/// Process-wide bounds for reassembly and queued outbound WebSocket data.
/// Each defaults to 8 MiB.
@property (nonatomic, assign) NSUInteger maxAggregateWebSocketIncomingBytes;
@property (nonatomic, assign) NSUInteger maxAggregateWebSocketOutgoingBytes;

/// Deadlines for the application to decide an upgrade and consume a message.
/// Defaults to 5 and 10 seconds respectively.
@property (nonatomic, assign) NSTimeInterval webSocketUpgradeTimeout;
@property (nonatomic, assign) NSTimeInterval webSocketMessageTimeout;

+ (instancetype)defaultConfiguration;

@end

NS_ASSUME_NONNULL_END
