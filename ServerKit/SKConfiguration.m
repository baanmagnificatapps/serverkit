#import "SKConfiguration.h"
#import <ServerKitHTTP/SKHTTPServerConfiguration.h>

@implementation SKConfiguration

+ (instancetype)defaultConfiguration {
    return [[self alloc] init];
}

+ (instancetype)productionConfiguration {
    SKConfiguration *configuration = [[self alloc] init];
    [configuration applyProductionDefaults];
    return configuration;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _maxConcurrentRequests = 16;
        _maxConcurrentConnections = 64;
        _maxConcurrentJobs = 2;
        _maxPendingJobs = 100;
        _maxJobRetryAttempts = 0;
        _requestTimeout = 30.0;
        _connectionTimeout = 30.0;
        _requestHeaderTimeout = 10.0;
        _requestBodyTimeout = 30.0;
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
        _maxWebSocketMessageBytes = 64 * 1024;
        _maxWebSocketFragmentsPerMessage = 128;
        _maxWebSocketQueuedMessagesPerConnection = 32;
        _maxWebSocketQueuedBytesPerConnection = 256 * 1024;
        _maxAggregateWebSocketIncomingBytes = 8 * 1024 * 1024;
        _maxAggregateWebSocketOutgoingBytes = 8 * 1024 * 1024;
        _webSocketUpgradeTimeout = 5.0;
        _webSocketMessageTimeout = 10.0;
        _bindAddress = @"127.0.0.1";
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
        _allowedHosts = [NSSet set];
        _trustedProxyAddresses = [NSSet set];
        _listenBacklog = 128;
        _logRequests = YES;
        _logJobs = YES;
        _logRequestHeaders = NO;
        _logRequestBody = NO;
        _maxLoggedRequestBodyBytes = 4096;
        _redactedRequestHeaderNames = [NSSet setWithArray:@[
            @"authorization",
            @"cookie",
            @"proxy-authorization",
            @"set-cookie",
            @"x-api-key"
        ]];
        _rejectMalformedJSONRequests = NO;
        _useEpoll = SKHTTPServerConfiguration.defaultUseEpoll;
        _enableKeepAlive = YES;
        _maxKeepAliveRequests = 100;
        _keepAliveIdleTimeout = 5.0;
        _gracefulShutdownTimeout = 5.0;
        _logOperationalEvents = YES;
        _workerCount = 1;
    }
    return self;
}

- (void)applyProductionDefaults {
    self.maxConcurrentRequests = 64;
    self.maxConcurrentConnections = 256;
    self.maxConcurrentJobs = 2;
    self.maxPendingJobs = 128;
    self.maxJobRetryAttempts = 1;
    self.requestTimeout = 10.0;
    self.connectionTimeout = 10.0;
    self.requestHeaderTimeout = 5.0;
    self.requestBodyTimeout = 10.0;
    self.maxRequestBodyBytes = 1024 * 1024;
    self.maxAggregateRequestBodyBytes = 16 * 1024 * 1024;
    self.maxUploadChunkBytes = 64 * 1024;
    self.maxUploadBufferedBytesPerRequest = 256 * 1024;
    self.maxAggregateUploadBufferedBytes = 8 * 1024 * 1024;
    self.maxConcurrentStreamingUploads = 4;
    self.maxStreamingRequestBodyBytes = 1024ULL * 1024ULL * 1024ULL;
    self.uploadAdmissionTimeout = 5.0;
    self.uploadReceiveIdleTimeout = 30.0;
    self.uploadReceiveTotalTimeout = 3600.0;
    self.uploadFinalizationTimeout = 30.0;
    self.maxAggregateResponseBytes = 32 * 1024 * 1024;
    self.maxWebSocketMessageBytes = 64 * 1024;
    self.maxWebSocketFragmentsPerMessage = 128;
    self.maxWebSocketQueuedMessagesPerConnection = 32;
    self.maxWebSocketQueuedBytesPerConnection = 256 * 1024;
    self.maxAggregateWebSocketIncomingBytes = 8 * 1024 * 1024;
    self.maxAggregateWebSocketOutgoingBytes = 8 * 1024 * 1024;
    self.webSocketUpgradeTimeout = 5.0;
    self.webSocketMessageTimeout = 10.0;
    self.bindAddress = @"127.0.0.1";
    self.maxRequestTargetBytes = 4 * 1024;
    self.maxRequestLineBytes = (4 * 1024) + 64;
    self.maxRequestHeaderBytes = 16 * 1024;
    self.maxRequestHeaderCount = 64;
    self.maxRequestHeaderNameBytes = 96;
    self.maxRequestHeaderValueBytes = 4 * 1024;
    self.allowedHTTPMethods = [NSSet setWithArray:@[
        @"GET",
        @"HEAD",
        @"POST",
        @"PUT",
        @"PATCH",
        @"DELETE",
        @"OPTIONS"
    ]];
    self.allowedHosts = [NSSet set];
    self.trustedProxyAddresses = [NSSet set];
    self.listenBacklog = 128;
    self.logRequests = YES;
    self.logJobs = YES;
    self.logRequestHeaders = NO;
    self.logRequestBody = NO;
    self.maxLoggedRequestBodyBytes = 0;
    self.redactedRequestHeaderNames = [NSSet setWithArray:@[
        @"authorization",
        @"cookie",
        @"proxy-authorization",
        @"set-cookie",
        @"x-access-token",
        @"x-api-key",
        @"x-auth-token",
        @"x-csrf-token",
        @"x-xsrf-token"
    ]];
    self.rejectMalformedJSONRequests = YES;
    self.enableKeepAlive = YES;
    self.maxKeepAliveRequests = 100;
    self.keepAliveIdleTimeout = 5.0;
    self.gracefulShutdownTimeout = 10.0;
    self.logOperationalEvents = YES;
}

- (id)copyWithZone:(NSZone *)zone {
    SKConfiguration *copy = [[[self class] allocWithZone:zone] init];
    copy.maxConcurrentRequests = self.maxConcurrentRequests;
    copy.maxConcurrentConnections = self.maxConcurrentConnections;
    copy.maxConcurrentJobs = self.maxConcurrentJobs;
    copy.maxPendingJobs = self.maxPendingJobs;
    copy.maxJobRetryAttempts = self.maxJobRetryAttempts;
    copy.requestTimeout = self.requestTimeout;
    copy.connectionTimeout = self.connectionTimeout;
    copy.requestHeaderTimeout = self.requestHeaderTimeout;
    copy.requestBodyTimeout = self.requestBodyTimeout;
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
    copy.maxWebSocketMessageBytes = self.maxWebSocketMessageBytes;
    copy.maxWebSocketFragmentsPerMessage = self.maxWebSocketFragmentsPerMessage;
    copy.maxWebSocketQueuedMessagesPerConnection = self.maxWebSocketQueuedMessagesPerConnection;
    copy.maxWebSocketQueuedBytesPerConnection = self.maxWebSocketQueuedBytesPerConnection;
    copy.maxAggregateWebSocketIncomingBytes = self.maxAggregateWebSocketIncomingBytes;
    copy.maxAggregateWebSocketOutgoingBytes = self.maxAggregateWebSocketOutgoingBytes;
    copy.webSocketUpgradeTimeout = self.webSocketUpgradeTimeout;
    copy.webSocketMessageTimeout = self.webSocketMessageTimeout;
    copy.bindAddress = self.bindAddress;
    copy.maxRequestTargetBytes = self.maxRequestTargetBytes;
    copy.maxRequestLineBytes = self.maxRequestLineBytes;
    copy.maxRequestHeaderBytes = self.maxRequestHeaderBytes;
    copy.maxRequestHeaderCount = self.maxRequestHeaderCount;
    copy.maxRequestHeaderNameBytes = self.maxRequestHeaderNameBytes;
    copy.maxRequestHeaderValueBytes = self.maxRequestHeaderValueBytes;
    copy.allowedHTTPMethods = self.allowedHTTPMethods;
    copy.allowedHosts = self.allowedHosts;
    copy.trustedProxyAddresses = self.trustedProxyAddresses;
    copy.listenBacklog = self.listenBacklog;
    copy.logRequests = self.logRequests;
    copy.logJobs = self.logJobs;
    copy.logRequestHeaders = self.logRequestHeaders;
    copy.logRequestBody = self.logRequestBody;
    copy.maxLoggedRequestBodyBytes = self.maxLoggedRequestBodyBytes;
    copy.redactedRequestHeaderNames = self.redactedRequestHeaderNames;
    copy.rejectMalformedJSONRequests = self.rejectMalformedJSONRequests;
    copy.useEpoll = self.useEpoll;
    copy.enableKeepAlive = self.enableKeepAlive;
    copy.maxKeepAliveRequests = self.maxKeepAliveRequests;
    copy.keepAliveIdleTimeout = self.keepAliveIdleTimeout;
    copy.gracefulShutdownTimeout = self.gracefulShutdownTimeout;
    copy.logOperationalEvents = self.logOperationalEvents;
    copy.workerCount = self.workerCount;
    return copy;
}

- (void)setRedactedRequestHeaderNames:(NSSet<NSString *> *)redactedRequestHeaderNames {
    NSMutableSet<NSString *> *normalizedNames = [NSMutableSet set];
    for (NSString *name in redactedRequestHeaderNames) {
        if (name.length > 0) {
            [normalizedNames addObject:name.lowercaseString];
        }
    }
    _redactedRequestHeaderNames = [normalizedNames copy];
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

- (void)setAllowedHosts:(NSSet<NSString *> *)allowedHosts {
    NSMutableSet<NSString *> *normalizedHosts = [NSMutableSet set];
    for (NSString *host in allowedHosts) {
        NSString *normalized = [self normalizedHostPattern:host];
        if (normalized.length > 0) {
            [normalizedHosts addObject:normalized];
        }
    }
    _allowedHosts = [normalizedHosts copy];
}

- (void)setTrustedProxyAddresses:(NSSet<NSString *> *)trustedProxyAddresses {
    NSMutableSet<NSString *> *normalizedAddresses = [NSMutableSet set];
    for (NSString *address in trustedProxyAddresses) {
        NSString *normalized = [address stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (normalized.length > 0) {
            [normalizedAddresses addObject:normalized.lowercaseString];
        }
    }
    _trustedProxyAddresses = [normalizedAddresses copy];
}

- (NSString *)normalizedHostPattern:(NSString *)host {
    NSString *trimmed = [[host stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    while (trimmed.length > 1 && [trimmed hasSuffix:@"."]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    return trimmed;
}

@end
