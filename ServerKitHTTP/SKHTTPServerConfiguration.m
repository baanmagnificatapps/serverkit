#import "SKHTTPServerConfiguration.h"

@implementation SKHTTPServerConfiguration

+ (BOOL)defaultUseEpoll {
#ifdef __linux__
    const char *value = getenv("SERVERKIT_HTTP_TRANSPORT");
    return !value || strcmp(value, "dispatch") != 0;
#else
    return NO;
#endif
}

+ (instancetype)defaultConfiguration {
    return [[self alloc] init];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _bindAddress = @"127.0.0.1";
        _maxConcurrentConnections = 8;
        _useEpoll = SKHTTPServerConfiguration.defaultUseEpoll;
        _enableKeepAlive = YES;
        _maxKeepAliveRequests = 100;
        _keepAliveIdleTimeout = 5.0;
        _gracefulShutdownTimeout = 5.0;
        _logOperationalEvents = YES;
        _listenBacklog = 128;
        _maxRequestTargetBytes = 8 * 1024;
        _maxRequestLineBytes = (8 * 1024) + 64;
        _maxRequestHeaderBytes = 32 * 1024;
        _maxRequestHeaderCount = 100;
        _maxRequestHeaderNameBytes = 128;
        _maxRequestHeaderValueBytes = 8 * 1024;
        _allowedHTTPMethods = [NSSet setWithArray:@[
            @"GET",
            @"HEAD",
            @"POST",
            @"PUT",
            @"PATCH",
            @"DELETE",
            @"OPTIONS"
        ]];
        _maxRequestBodyBytes = 10 * 1024 * 1024;
        _maxAggregateRequestBodyBytes = 32 * 1024 * 1024;
        _maxUploadChunkBytes = 64 * 1024;
        _maxUploadBufferedBytesPerRequest = 256 * 1024;
        _maxAggregateUploadBufferedBytes = 8 * 1024 * 1024;
        _maxConcurrentStreamingUploads = 4;
        _maxStreamingRequestBodyBytes = 1024ULL * 1024ULL * 1024ULL;
        _uploadAdmissionTimeout = 5.0;
        _uploadReceiveIdleTimeout = 30.0;
        _uploadReceiveTotalTimeout = 3600.0;
        _uploadFinalizationTimeout = 30.0;
        _maxAggregateResponseBytes = 32 * 1024 * 1024;
        _connectionTimeout = 30.0;
        _requestHeaderTimeout = 10.0;
        _requestBodyTimeout = 30.0;
        _readTimeout = 30.0;
        _writeTimeout = 30.0;
        _handlerTimeout = 30.0;
        _maxWebSocketMessageBytes = 64 * 1024;
        _maxWebSocketFragmentsPerMessage = 128;
        _maxWebSocketQueuedMessagesPerConnection = 32;
        _maxWebSocketQueuedBytesPerConnection = 256 * 1024;
        _maxAggregateWebSocketIncomingBytes = 8 * 1024 * 1024;
        _maxAggregateWebSocketOutgoingBytes = 8 * 1024 * 1024;
        _webSocketUpgradeTimeout = 5.0;
        _webSocketMessageTimeout = 10.0;
    }
    return self;
}

- (id)copyWithZone:(NSZone *)zone {
    SKHTTPServerConfiguration *copy = [[[self class] allocWithZone:zone] init];
    copy.bindAddress = self.bindAddress;
    copy.maxConcurrentConnections = self.maxConcurrentConnections;
    copy.useEpoll = self.useEpoll;
    copy.enableKeepAlive = self.enableKeepAlive;
    copy.maxKeepAliveRequests = self.maxKeepAliveRequests;
    copy.keepAliveIdleTimeout = self.keepAliveIdleTimeout;
    copy.gracefulShutdownTimeout = self.gracefulShutdownTimeout;
    copy.logOperationalEvents = self.logOperationalEvents;
    copy.listenBacklog = self.listenBacklog;
    copy.connectionQueueCount = self.connectionQueueCount;
    copy.maxRequestTargetBytes = self.maxRequestTargetBytes;
    copy.maxRequestLineBytes = self.maxRequestLineBytes;
    copy.maxRequestHeaderBytes = self.maxRequestHeaderBytes;
    copy.maxRequestHeaderCount = self.maxRequestHeaderCount;
    copy.maxRequestHeaderNameBytes = self.maxRequestHeaderNameBytes;
    copy.maxRequestHeaderValueBytes = self.maxRequestHeaderValueBytes;
    copy.allowedHTTPMethods = self.allowedHTTPMethods;
    copy.maxRequestBodyBytes = self.maxRequestBodyBytes;
    copy.maxAggregateRequestBodyBytes = self.maxAggregateRequestBodyBytes;
    copy.maxUploadChunkBytes = self.maxUploadChunkBytes;
    copy.maxUploadBufferedBytesPerRequest = self.maxUploadBufferedBytesPerRequest;
    copy.maxAggregateUploadBufferedBytes = self.maxAggregateUploadBufferedBytes;
    copy.maxConcurrentStreamingUploads = self.maxConcurrentStreamingUploads;
    copy.maxStreamingRequestBodyBytes = self.maxStreamingRequestBodyBytes;
    copy.uploadAdmissionTimeout = self.uploadAdmissionTimeout;
    copy.uploadReceiveIdleTimeout = self.uploadReceiveIdleTimeout;
    copy.uploadReceiveTotalTimeout = self.uploadReceiveTotalTimeout;
    copy.uploadFinalizationTimeout = self.uploadFinalizationTimeout;
    copy.maxAggregateResponseBytes = self.maxAggregateResponseBytes;
    copy.connectionTimeout = self.connectionTimeout;
    copy.requestHeaderTimeout = self.requestHeaderTimeout;
    copy.requestBodyTimeout = self.requestBodyTimeout;
    copy.readTimeout = self.readTimeout;
    copy.writeTimeout = self.writeTimeout;
    copy.handlerTimeout = self.handlerTimeout;
    copy.maxWebSocketMessageBytes = self.maxWebSocketMessageBytes;
    copy.maxWebSocketFragmentsPerMessage = self.maxWebSocketFragmentsPerMessage;
    copy.maxWebSocketQueuedMessagesPerConnection = self.maxWebSocketQueuedMessagesPerConnection;
    copy.maxWebSocketQueuedBytesPerConnection = self.maxWebSocketQueuedBytesPerConnection;
    copy.maxAggregateWebSocketIncomingBytes = self.maxAggregateWebSocketIncomingBytes;
    copy.maxAggregateWebSocketOutgoingBytes = self.maxAggregateWebSocketOutgoingBytes;
    copy.webSocketUpgradeTimeout = self.webSocketUpgradeTimeout;
    copy.webSocketMessageTimeout = self.webSocketMessageTimeout;
    return copy;
}

- (void)setAllowedHTTPMethods:(NSSet<NSString *> *)allowedHTTPMethods {
    NSMutableSet<NSString *> *normalizedMethods = [NSMutableSet set];
    for (NSString *method in allowedHTTPMethods) {
        if (method.length > 0) {
            [normalizedMethods addObject:method.uppercaseString];
        }
    }
    _allowedHTTPMethods = [normalizedMethods copy];
}

@end
