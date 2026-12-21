#import "../../Platform/SKPlatform.h"
#import <XCTest/XCTest.h>
#import "SKPathSecurityTestCases.h"
#import <ServerKitHTTP/ServerKitHTTP.h>

#include <arpa/inet.h>
#include <limits.h>
#include <math.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <fcntl.h>
#include <sys/stat.h>
#ifdef __APPLE__
#include <mach/mach.h>
#endif
#include <unistd.h>

// Test body whose size is available but whose contents must never be touched.
// No large allocation is needed to exercise budget/overflow/body-suppression paths.
@interface SKUnreadableResponseBody : NSData
@property (nonatomic, assign) NSUInteger reportedLength;
@property (atomic, assign) NSUInteger readAttempts;
@end

@implementation SKUnreadableResponseBody
- (instancetype)initWithBytesNoCopy:(void *)bytes
                             length:(NSUInteger)length
                       freeWhenDone:(BOOL)freeWhenDone {
    (void)bytes;
    (void)length;
    (void)freeWhenDone;
    return self;
}
- (NSUInteger)length { return self.reportedLength; }
- (const void *)bytes {
    self.readAttempts++;
    [NSException raise:NSInternalInconsistencyException format:@"Rejected or suppressed body was read"];
    return NULL;
}
- (void)getBytes:(void *)buffer range:(NSRange)range { (void)self.bytes; }
- (id)copyWithZone:(NSZone *)zone { return self; }
@end

@interface SKDiscardHTTPRequestBodyReceiver : NSObject <SKHTTPRequestBodyReceiver>
@property (atomic, assign) unsigned long long receivedBytes;
@property (atomic, assign) NSUInteger maximumChunkBytes;
@property (atomic, assign) NSUInteger cancellations;
@property (atomic, assign) BOOL acknowledgeTwice;
@end

@implementation SKDiscardHTTPRequestBodyReceiver
- (void)receiveData:(NSData *)data completion:(SKHTTPRequestBodyChunkCompletion)completion {
    self.receivedBytes += data.length;
    self.maximumChunkBytes = MAX(self.maximumChunkBytes, data.length);
    completion(nil);
    if (self.acknowledgeTwice) completion(nil);
}
- (void)finishWithCompletion:(SKHTTPRequestBodyFinishCompletion)completion {
    completion([SKHTTPResponse text:@"uploaded" statusCode:200]);
}
- (void)cancelWithError:(NSError *)error { (void)error; self.cancellations += 1; }
@end

@interface SKFileHTTPRequestBodyReceiver : NSObject <SKHTTPRequestBodyReceiver>
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) int descriptor;
@property (atomic, assign) unsigned long long receivedBytes;
@property (atomic, assign) NSUInteger cancellations;
- (instancetype)initWithDirectory:(NSString *)directory;
@end

@implementation SKFileHTTPRequestBodyReceiver
- (instancetype)initWithDirectory:(NSString *)directory {
    self = [super init];
    if (self) {
        NSString *template = [directory stringByAppendingPathComponent:@"upload.XXXXXX"];
        char buffer[PATH_MAX];
        strlcpy(buffer, template.fileSystemRepresentation, sizeof(buffer));
        _descriptor = mkstemp(buffer);
        if (_descriptor < 0) return nil;
        fchmod(_descriptor, S_IRUSR | S_IWUSR);
        _path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:buffer
                                                                            length:strlen(buffer)];
    }
    return self;
}
- (void)receiveData:(NSData *)data completion:(SKHTTPRequestBodyChunkCompletion)completion {
    const uint8_t *bytes = data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t count = write(self.descriptor, bytes + offset, data.length - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            completion([NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
            return;
        }
        offset += (NSUInteger)count;
    }
    self.receivedBytes += data.length;
    completion(nil);
}
- (void)finishWithCompletion:(SKHTTPRequestBodyFinishCompletion)completion {
    if (self.descriptor >= 0) {
        fsync(self.descriptor);
        close(self.descriptor);
        self.descriptor = -1;
    }
    completion([SKHTTPResponse text:@"stored" statusCode:201]);
}
- (void)cancelWithError:(NSError *)error {
    (void)error;
    self.cancellations += 1;
    if (self.descriptor >= 0) { close(self.descriptor); self.descriptor = -1; }
    if (self.path.length > 0) unlink(self.path.fileSystemRepresentation);
}
- (void)dealloc {
    if (self.descriptor >= 0) close(self.descriptor);
}
@end

static uint64_t SKTestPhysicalFootprint(void) {
#ifdef __linux__
    FILE *status = fopen("/proc/self/statm", "r");
    if (!status) return 0;
    unsigned long resident = 0;
    int fields = fscanf(status, "%*lu %lu", &resident);
    fclose(status);
    return fields == 1 ? resident * (uint64_t)sysconf(_SC_PAGESIZE) : 0;
#else
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO,
                                     (task_info_t)&info, &count);
    return result == KERN_SUCCESS ? info.phys_footprint : 0;
#endif
}

@interface SKHTTPServerSecurityTests : XCTestCase <SKHTTPServerDelegate, SKHTTPRequestBodyReceiver>
@property (nonatomic, strong) id<SKHTTPServer> server;
@property (atomic, assign) NSUInteger receivedRequestCount;
@property (atomic, assign) BOOL shouldBlockResponse;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_semaphore_t handlerStarted;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_semaphore_t releaseHandler;
@property (atomic, assign) NSInteger responseStatusCode;
@property (atomic, copy) NSData *responseBody;
@property (atomic, copy) NSArray<NSString *> *responseSetCookies;
@property (atomic, copy) NSString *lastRequestTarget;
@property (atomic, assign) BOOL retainCallbacks;
@property (atomic, strong) SKHTTPRequest *retainedRequest;
@property (atomic, copy) SKHTTPResponseCompletion retainedCompletion;
@property (atomic, assign) BOOL streamRequests;
@property (atomic, assign) unsigned long long streamLimit;
// Publish complete snapshots to the test thread while it waits for a chunk.
@property (atomic, copy) NSData *streamData;
@property (atomic, assign) NSUInteger streamCancellations;
@property (atomic, assign) BOOL holdStreamAcknowledgement;
@property (atomic, assign) BOOL failStreamAcknowledgement;
@property (atomic, copy) SKHTTPRequestBodyChunkCompletion heldStreamAcknowledgement;
@property (nonatomic, strong) id<SKHTTPRequestBodyReceiver> customStreamReceiver;
@property (atomic, assign) BOOL useDiscardStreamReceivers;
@property (atomic, assign) BOOL duplicateStreamAcknowledgements;
@property (nonatomic, strong) NSMutableArray<SKDiscardHTTPRequestBodyReceiver *> *discardStreamReceivers;
@property (atomic, assign) BOOL holdStreamAdmission;
@property (atomic, copy) SKHTTPRequestBodyAdmissionCompletion heldStreamAdmission;
@property (atomic, assign) BOOL holdStreamFinish;
@property (atomic, copy) SKHTTPRequestBodyFinishCompletion heldStreamFinish;
@property (atomic, assign) BOOL inlineCallbacks;
@property (atomic, assign) BOOL stopInHandler;
@property (atomic, assign) BOOL skipAdmission;
@property (atomic, assign) NSUInteger admissionFilterCount;
@property (atomic, assign) NSUInteger headerCallbackCount;
@property (atomic, copy) NSString *lastCallbackQueueLabel;
@end

@implementation SKHTTPServerSecurityTests

- (void)testConnectionTransportSelection {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
#ifdef __linux__
    const char *transport = getenv("SERVERKIT_HTTP_TRANSPORT");
    BOOL expected = YES;
    if (transport && strcmp(transport, "dispatch") == 0) expected = NO;
    XCTAssertEqual(configuration.useEpoll, expected);
    [self startServerWithConfiguration:configuration];
    XCTAssertEqualObjects([self synchronousStatistics][@"epoll"], @(expected));
    [self.server stop];

    // An explicit application setting takes precedence over the environment.
    configuration.useEpoll = !expected;
    configuration.connectionQueueCount = 1;
    [self startServerWithConfiguration:configuration];
    XCTAssertEqualObjects([self synchronousStatistics][@"epoll"], @(!expected));
    NSString *response = [self sendRawRequest:@"GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                                shutdownWrite:NO];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
#else
    XCTAssertFalse(configuration.useEpoll);
    configuration.useEpoll = YES;
    self.server = [[SKDefaultHTTPServerFactory new] serverWithConfiguration:configuration delegate:self];
    NSError *error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);
#endif
}

- (void)testInheritedUnixListenerRequiresKernelPeerUIDAndPreservesCallerDescriptor {
    NSString *path=[@"/tmp" stringByAppendingPathComponent:[@"skhttp-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    struct sockaddr_un address={0}; address.sun_family=AF_UNIX;
#ifdef __APPLE__
    address.sun_len=sizeof(address);
#endif

    strlcpy(address.sun_path,path.fileSystemRepresentation,sizeof(address.sun_path));
    int listener=socket(AF_UNIX,SOCK_STREAM,0);
    XCTAssertEqual(bind(listener,(struct sockaddr *)&address,sizeof(address)),0);
    XCTAssertEqual(listen(listener,4),0);
    SKHTTPServerConfiguration *configuration=[SKHTTPServerConfiguration defaultConfiguration]; configuration.logOperationalEvents=NO;
    self.server=[[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    NSError *error=nil;
    XCTAssertTrue([self.server startWithListeningSocket:listener allowedPeerUID:geteuid() error:&error],@"%@",error);
    int client=socket(AF_UNIX,SOCK_STREAM,0); struct timeval timeout={2,0}; setsockopt(client,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout));
    XCTAssertEqual(connect(client,(struct sockaddr *)&address,sizeof(address)),0);
    const char *request="GET / HTTP/1.1\r\nHost: example.invalid\r\nConnection: close\r\n\r\n";
    XCTAssertEqual(write(client,request,strlen(request)),(ssize_t)strlen(request));
    char buffer[4096]; ssize_t n=read(client,buffer,sizeof(buffer)); XCTAssertGreaterThan(n,0); XCTAssertEqual(self.receivedRequestCount,1u); close(client);
    [self.server stop]; XCTAssertNotEqual(fcntl(listener,F_GETFD),-1);
    XCTAssertFalse([self.server startWithListeningSocket:listener allowedPeerUID:geteuid() error:NULL]);
    close(listener); unlink(path.fileSystemRepresentation);
}

- (void)testInheritedUnixListenerRejectsUnapprovedPeerAndUnboundSocket {
    NSString *path=[@"/tmp" stringByAppendingPathComponent:[@"skhttp-" stringByAppendingString:NSUUID.UUID.UUIDString]];
    struct sockaddr_un address={0}; address.sun_family=AF_UNIX;
#ifdef __APPLE__
    address.sun_len=sizeof(address);
#endif
    strlcpy(address.sun_path,path.fileSystemRepresentation,sizeof(address.sun_path));
    int listener=socket(AF_UNIX,SOCK_STREAM,0);
    SKHTTPServerConfiguration *configuration=[SKHTTPServerConfiguration defaultConfiguration]; configuration.logOperationalEvents=NO;
    self.server=[[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    XCTAssertFalse([self.server startWithListeningSocket:listener allowedPeerUID:geteuid() error:NULL]);
    XCTAssertEqual(bind(listener,(struct sockaddr *)&address,sizeof(address)),0);
    XCTAssertEqual(listen(listener,4),0);
    XCTAssertTrue([self.server startWithListeningSocket:listener allowedPeerUID:geteuid()+1 error:NULL]);
    int client=socket(AF_UNIX,SOCK_STREAM,0); struct timeval timeout={2,0}; setsockopt(client,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout));
    XCTAssertEqual(connect(client,(struct sockaddr *)&address,sizeof(address)),0); char byte; XCTAssertEqual(read(client,&byte,1),0); XCTAssertEqual(self.receivedRequestCount,0u);
    close(client); [self.server stop]; close(listener); unlink(path.fileSystemRepresentation);
}

- (void)tearDown {
    [self.server stop];
    self.server = nil;
    self.shouldBlockResponse = NO;
    self.handlerStarted = nil;
    self.releaseHandler = nil;
    self.responseStatusCode = 0;
    self.responseBody = nil;
    self.responseSetCookies = nil;
    self.lastRequestTarget = nil;
    self.retainCallbacks = NO;
    self.retainedRequest = nil;
    self.retainedCompletion = nil;
    self.streamRequests = NO;
    self.streamLimit = 0;
    self.streamData = nil;
    self.streamCancellations = 0;
    self.holdStreamAcknowledgement = NO;
    self.failStreamAcknowledgement = NO;
    self.heldStreamAcknowledgement = nil;
    self.customStreamReceiver = nil;
    self.useDiscardStreamReceivers = NO;
    self.duplicateStreamAcknowledgements = NO;
    self.discardStreamReceivers = nil;
    self.holdStreamAdmission = NO;
    self.heldStreamAdmission = nil;
    self.holdStreamFinish = NO;
    self.heldStreamFinish = nil;
    self.inlineCallbacks = NO;
    self.skipAdmission = NO;
    self.admissionFilterCount = 0;
    self.headerCallbackCount = 0;
    self.lastCallbackQueueLabel = nil;
    self.stopInHandler = NO;
    [super tearDown];
}

- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveRequestHeaders:(SKHTTPRequest *)request
        completion:(SKHTTPRequestBodyAdmissionCompletion)completion {
    (void)server;
    self.headerCallbackCount += 1;
    if (!self.streamRequests) {
        completion(SKHTTPRequestBodyAdmissionBuffer, nil, 0, nil);
        return;
    }
    if (request.headers[@"Content-Length"] == nil) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Length Required" statusCode:411]);
        return;
    }
    id<SKHTTPRequestBodyReceiver> receiver = self.customStreamReceiver;
    if (self.useDiscardStreamReceivers) {
        SKDiscardHTTPRequestBodyReceiver *discard = [[SKDiscardHTTPRequestBodyReceiver alloc] init];
        discard.acknowledgeTwice = self.duplicateStreamAcknowledgements;
        @synchronized (self) {
            if (self.discardStreamReceivers == nil) self.discardStreamReceivers = [NSMutableArray array];
            [self.discardStreamReceivers addObject:discard];
        }
        receiver = discard;
    }
    if (receiver == nil) {
        self.streamData = [NSMutableData data];
        receiver = self;
    }
    if (self.holdStreamAdmission) self.heldStreamAdmission = completion;
    else completion(SKHTTPRequestBodyAdmissionStream, receiver, self.streamLimit, nil);
}

- (void)receiveData:(NSData *)data completion:(SKHTTPRequestBodyChunkCompletion)completion {
    NSMutableData *snapshot = [self.streamData mutableCopy];
    [snapshot appendData:data];
    self.streamData = snapshot;
    if (self.holdStreamAcknowledgement) {
        self.heldStreamAcknowledgement = completion;
    } else if (self.failStreamAcknowledgement) {
        completion([NSError errorWithDomain:@"SKStreamingTest" code:1
                                    userInfo:@{NSLocalizedDescriptionKey: @"disk full"}]);
    } else completion(nil);
}

- (void)testStreamingDisconnectCancelsOnceIgnoresLateAckAndReleasesCapacity {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.uploadReceiveIdleTimeout = 0.1;
    configuration.uploadReceiveTotalTimeout = 2.0;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.holdStreamAcknowledgement = YES;
    int socketFD = [self openConnectedSocketWithReceiveTimeout:1.0];
    [self sendString:@"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 6\r\n\r\nabcdef"
             toSocket:socketFD];
    NSDate *ackDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (self.heldStreamAcknowledgement == nil && ackDeadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
    XCTAssertNotNil(self.heldStreamAcknowledgement);
    close(socketFD);
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
    SKHTTPRequestBodyChunkCompletion late = self.heldStreamAcknowledgement;
    self.heldStreamAcknowledgement = nil;
    late(nil);
    [NSThread sleepForTimeInterval:0.02];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);

    self.holdStreamAcknowledgement = NO;
    NSString *retry = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 2\r\n\r\nok"
                                    shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:retry], 200);
    dispatch_semaphore_t statsReady = dispatch_semaphore_create(0);
    __block NSDictionary *stats = nil;
    [self.server statisticsWithCompletion:^(NSDictionary<NSString *,NSNumber *> *value) {
        stats = value; dispatch_semaphore_signal(statsReady);
    }];
    XCTAssertEqual(dispatch_semaphore_wait(statsReady,
        dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0L);
    XCTAssertEqual([(NSNumber *)stats[@"upload_buffered_bytes"] unsignedIntegerValue], (NSUInteger)0);
    XCTAssertEqual([(NSNumber *)stats[@"streaming_uploads"] unsignedIntegerValue], (NSUInteger)0);
}

// Receiver cancellation and writing the error response run on separate queues.
- (void)waitForStreamCancellation {
    NSDate *cancelDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (self.streamCancellations == 0 && cancelDeadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
}

- (void)testStreamingSinkFailureCancelsAndReturnsServerError {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.failStreamAcknowledgement = YES;
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\ndata"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 500);
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
}

- (void)testStreamingMissingAcknowledgementTimesOutAndLateAcknowledgementIsIgnored {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.uploadReceiveIdleTimeout = 0.05;
    configuration.uploadReceiveTotalTimeout = 1.0;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.holdStreamAcknowledgement = YES;
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\ndata"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 408);
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
    SKHTTPRequestBodyChunkCompletion late = self.heldStreamAcknowledgement;
    XCTAssertNotNil(late);
    if (late) late(nil);
    [NSThread sleepForTimeInterval:0.02];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
}

- (void)testStreamingAdmissionTimeoutReleasesBuffersAndCancelsLateReceiver {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.uploadAdmissionTimeout = 0.05;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.holdStreamAdmission = YES;
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\ndata"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 504);
    XCTAssertNotNil(self.heldStreamAdmission);
    SKDiscardHTTPRequestBodyReceiver *lateReceiver = [[SKDiscardHTTPRequestBodyReceiver alloc] init];
    self.heldStreamAdmission(SKHTTPRequestBodyAdmissionStream, lateReceiver, 1024, nil);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (lateReceiver.cancellations == 0 && deadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
    XCTAssertEqual(lateReceiver.cancellations, (NSUInteger)1);
    NSDictionary *statistics = [self synchronousStatistics];
    XCTAssertEqual([(NSNumber *)statistics[@"upload_buffered_bytes"] unsignedIntegerValue],
                   (NSUInteger)0);
}

- (void)testReceiverReturnedAfterShutdownStillGetsCancelled {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.uploadAdmissionTimeout = 0.05;
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.holdStreamAdmission = YES;
    [self startServerWithConfiguration:configuration];
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\ndata"
                                shutdownWrite:NO];
    XCTAssertEqual([self statusCodeFromResponse:response], 504);
    [self.server stop];
    self.server = nil;
    SKDiscardHTTPRequestBodyReceiver *receiver = [SKDiscardHTTPRequestBodyReceiver new];
    XCTAssertNotNil(self.heldStreamAdmission);
    if (self.heldStreamAdmission) self.heldStreamAdmission(SKHTTPRequestBodyAdmissionStream, receiver, 1024, nil);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (!receiver.cancellations && deadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
    XCTAssertEqual(receiver.cancellations, (NSUInteger)1);
}

- (void)testStreamingFinalizationTimeoutCancelsAndIgnoresLateResponse {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.uploadFinalizationTimeout = 0.05;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.holdStreamFinish = YES;
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\ndata"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 504);
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
    XCTAssertNotNil(self.heldStreamFinish);
    self.heldStreamFinish([SKHTTPResponse text:@"late" statusCode:200]);
    [NSThread sleepForTimeInterval:0.02];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
}

- (void)testStreamingDuplicateAcknowledgementIsIgnored {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.useDiscardStreamReceivers = YES;
    self.duplicateStreamAcknowledgements = YES;
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 8\r\n\r\nduplicate"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqual(self.discardStreamReceivers.count, (NSUInteger)1);
    SKDiscardHTTPRequestBodyReceiver *receiver = self.discardStreamReceivers.firstObject;
    XCTAssertEqual(receiver.receivedBytes, 8ULL);
    XCTAssertEqual(receiver.cancellations, (NSUInteger)0);
}

- (void)testStreamingTruncatedBodyCancelsWithoutPublishing {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    int socketFD = [self openConnectedSocketWithReceiveTimeout:1.0];
    [self sendString:@"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 6\r\n\r\n"
             toSocket:socketFD];
    NSDate *admissionDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (self.streamData == nil && admissionDeadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
    XCTAssertNotNil(self.streamData);
    [self sendString:@"abc" toSocket:socketFD];
    NSDate *deliveryDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (self.streamData.length < 3 && deliveryDeadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
    XCTAssertEqual(self.streamData.length, (NSUInteger)3);
    shutdown(socketFD, SHUT_WR);
    NSString *response = [self responseForSocketAndClose:socketFD];
    NSInteger status = [self statusCodeFromPossiblyEmptyResponse:response];
    XCTAssertTrue(status == 0 || status == 400, @"%@", response);
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
}

- (void)testStreamingShutdownDuringWriteCancelsOnceAndIgnoresLateAck {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.gracefulShutdownTimeout = 0.05;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    self.holdStreamAcknowledgement = YES;
    int socketFD = [self openConnectedSocketWithReceiveTimeout:1.0];
    [self sendString:@"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\ndata"
             toSocket:socketFD];
    NSDate *ackDeadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    while (self.heldStreamAcknowledgement == nil && ackDeadline.timeIntervalSinceNow > 0)
        [NSThread sleepForTimeInterval:0.005];
    XCTAssertNotNil(self.heldStreamAcknowledgement);
    [self.server stop];
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
    SKHTTPRequestBodyChunkCompletion late = self.heldStreamAcknowledgement;
    if (late) late(nil);
    [NSThread sleepForTimeInterval:0.02];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
    close(socketFD);
}

- (void)testStreamingRepresentativeFileReceiverWritesExactBytes {
    char directoryTemplate[] = "/tmp/serverkit-upload-test.XXXXXX";
    char *directoryBytes = mkdtemp(directoryTemplate);
    XCTAssertNotEqual(directoryBytes, NULL);
    chmod(directoryBytes, S_IRWXU);
    NSString *directory = [[NSFileManager defaultManager]
        stringWithFileSystemRepresentation:directoryBytes length:strlen(directoryBytes)];
    SKFileHTTPRequestBodyReceiver *receiver = [[SKFileHTTPRequestBodyReceiver alloc]
                                                initWithDirectory:directory];
    XCTAssertNotNil(receiver);
    NSString *path = receiver.path;

    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxUploadChunkBytes = 16 * 1024;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 2 * 1024 * 1024;
    self.customStreamReceiver = receiver;
    NSMutableData *body = [NSMutableData dataWithLength:2 * 1024 * 1024];
    memset(body.mutableBytes, 0xa7, body.length);
    NSMutableData *request = [[NSString stringWithFormat:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: %lu\r\n\r\n",
        (unsigned long)body.length] dataUsingEncoding:NSASCIIStringEncoding].mutableCopy;
    [request appendData:body];
    NSString *response = [self sendRawRequestData:request shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 201);
    XCTAssertEqual(receiver.receivedBytes, (unsigned long long)body.length);
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    XCTAssertEqual([attributes[NSFileSize] unsignedLongLongValue], (unsigned long long)body.length);
    XCTAssertEqual(([attributes[NSFilePosixPermissions] unsignedShortValue] & 0777), 0600);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], body);
    XCTAssertEqual(receiver.cancellations, (NSUInteger)0);
    unlink(path.fileSystemRepresentation);
    rmdir(directory.fileSystemRepresentation);
}

- (void)testConcurrentTwoHundredMegabyteStreamsHaveBoundedMeasuredMemory {
    const NSUInteger bodyLength = 200000000;
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxUploadChunkBytes = 64 * 1024;
    configuration.maxUploadBufferedBytesPerRequest = 256 * 1024;
    configuration.maxAggregateUploadBufferedBytes = 512 * 1024;
    configuration.maxConcurrentStreamingUploads = 2;
    configuration.maxStreamingRequestBodyBytes = 210000000;
    configuration.uploadReceiveTotalTimeout = 120.0;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = bodyLength;
    self.useDiscardStreamReceivers = YES;

    uint64_t baseline = SKTestPhysicalFootprint();
    __block NSInteger firstStatus = 0;
    __block NSInteger secondStatus = 0;
    dispatch_group_t uploads = dispatch_group_create();
    dispatch_group_async(uploads, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { firstStatus = [self sendGeneratedStreamingBodyOfLength:bodyLength fillByte:0x31]; }
    });
    dispatch_group_async(uploads, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool { secondStatus = [self sendGeneratedStreamingBodyOfLength:bodyLength fillByte:0x62]; }
    });

    uint64_t peak = baseline;
    NSUInteger maximumLogicalBufferedBytes = 0;
    while (dispatch_group_wait(uploads, DISPATCH_TIME_NOW) != 0) {
        peak = MAX(peak, SKTestPhysicalFootprint());
        NSDictionary *statistics = [self synchronousStatistics];
        maximumLogicalBufferedBytes = MAX(maximumLogicalBufferedBytes,
            [(NSNumber *)statistics[@"upload_buffered_bytes"] unsignedIntegerValue]);
        [NSThread sleepForTimeInterval:0.002];
    }
    peak = MAX(peak, SKTestPhysicalFootprint());

    XCTAssertEqual(firstStatus, 200);
    XCTAssertEqual(secondStatus, 200);
    XCTAssertEqual(self.discardStreamReceivers.count, (NSUInteger)2);
    for (SKDiscardHTTPRequestBodyReceiver *receiver in self.discardStreamReceivers) {
        XCTAssertEqual(receiver.receivedBytes, (unsigned long long)bodyLength);
        XCTAssertLessThanOrEqual(receiver.maximumChunkBytes, configuration.maxUploadChunkBytes);
        XCTAssertEqual(receiver.cancellations, (NSUInteger)0);
    }
    XCTAssertLessThanOrEqual(maximumLogicalBufferedBytes,
                             configuration.maxAggregateUploadBufferedBytes);
    NSDictionary *finalStatistics = [self synchronousStatistics];
    XCTAssertEqual([(NSNumber *)finalStatistics[@"upload_buffered_bytes"] unsignedIntegerValue],
                   (NSUInteger)0);
    XCTAssertEqual([(NSNumber *)finalStatistics[@"streaming_uploads"] unsignedIntegerValue],
                   (NSUInteger)0);
    uint64_t delta = peak > baseline ? peak - baseline : 0;
    NSLog(@"ServerKit streaming memory measurement: two concurrent 200,000,000-byte uploads; baseline=%llu peak=%llu delta=%llu logical_peak=%lu",
          baseline, peak, delta, (unsigned long)maximumLogicalBufferedBytes);
    XCTAssertLessThanOrEqual(delta, 64ULL * 1024ULL * 1024ULL);
}

- (void)finishWithCompletion:(SKHTTPRequestBodyFinishCompletion)completion {
    if (self.holdStreamFinish) self.heldStreamFinish = completion;
    else completion([SKHTTPResponse text:@"uploaded" statusCode:200]);
}

- (void)cancelWithError:(NSError *)error { (void)error; self.streamCancellations += 1; }

- (void)testStreamingReceiverGetsExactBodyAndLimitFailureCancels {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxUploadChunkBytes = 3;
    configuration.maxUploadBufferedBytesPerRequest = 64 * 1024;
    [self startServerWithConfiguration:configuration];
    self.streamRequests = YES;
    self.streamLimit = 6;
    NSString *response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 6\r\n\r\nabcdef"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqualObjects(self.streamData, [@"abcdef" dataUsingEncoding:NSUTF8StringEncoding]);

    self.streamLimit = 3;
    response = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\n\r\nfour"
                              shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 413);
    [self waitForStreamCancellation];
    XCTAssertEqual(self.streamCancellations, (NSUInteger)1);
}

- (void)testStreamingFramingAndExpectContract {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    self.streamRequests = YES;
    self.streamLimit = 1024;
    NSString *missing = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\n\r\n"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:missing], 411);
    NSString *conflicting = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
                                          shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:conflicting], 400);
    NSString *expect = [self sendRawRequest:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nExpect: 100-continue\r\n\r\n"
                                     shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:expect], 417);
}

- (void)HTTPServer:(id<SKHTTPServer>)server
 didReceiveRequest:(SKHTTPRequest *)request
        completion:(SKHTTPResponseCompletion)completion {
    self.receivedRequestCount += 1;
    self.lastRequestTarget = request.target;
    if (self.stopInHandler) [server stop];
    if (self.retainCallbacks) {
        self.retainedRequest = request;
        self.retainedCompletion = completion;
    }
    self.lastCallbackQueueLabel = @(dispatch_queue_get_label(DISPATCH_CURRENT_QUEUE_LABEL));
    if (self.shouldBlockResponse) {
        dispatch_semaphore_signal(self.handlerStarted);
        dispatch_semaphore_wait(self.releaseHandler, DISPATCH_TIME_FOREVER);
    }
    completion([[SKHTTPResponse alloc]
        initWithStatusCode:self.responseStatusCode == 0 ? 200 : self.responseStatusCode
        headers:@{
            @"Content-Type": @"text/plain; charset=utf-8",
            @"X-Test": @"strict"
        }
        setCookieHeaderValues:self.responseSetCookies ?: @[]
        body:self.responseBody ?: [@"ok" dataUsingEncoding:NSUTF8StringEncoding]]);
}

// Capabilities are captured when the server starts. The defaults (NO inline,
// admit every request) keep the transport's original behavior for the other tests.
- (BOOL)HTTPServerShouldInvokeRequestCallbacksInline:(id<SKHTTPServer>)server {
    (void)server;
    return self.inlineCallbacks;
}

- (BOOL)HTTPServer:(id<SKHTTPServer>)server shouldAdmitRequestHeaders:(SKHTTPRequest *)request {
    (void)server;
    (void)request;
    self.admissionFilterCount += 1;
    return !self.skipAdmission;
}

- (void)testRequestCallbacksRunOnHandlerQueueByDefault {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSString *response = [self sendRawRequest:@"GET /queued HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqualObjects(self.lastCallbackQueueLabel, @"com.serverkit.http.handlers");
}

- (void)testStopFromInlineCallbackDoesNotWaitForItsOwnConnection {
    self.inlineCallbacks = YES;
    self.stopInHandler = YES;
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    [self sendRawRequest:@"GET /stop HTTP/1.1\r\nHost: localhost\r\n\r\n" shutdownWrite:NO];
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
    XCTAssertFalse(self.server.isRunning);
}

- (void)testInlineRequestCallbacksSkipTheHandlerQueue {
    self.inlineCallbacks = YES;
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSString *response = [self sendRawRequest:@"GET /inline HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
    XCTAssertNotNil(self.lastCallbackQueueLabel);
    XCTAssertNotEqualObjects(self.lastCallbackQueueLabel, @"com.serverkit.http.handlers");
}

- (void)testInlineCallbacksStillApplyRequestLimitsBeforeDelegate {
    self.inlineCallbacks = YES;
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestBodyBytes = 4;
    [self startServerWithConfiguration:configuration];
    NSString *response = [self sendRawRequest:
        @"POST /big HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\n\r\n0123456789"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 413);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testAdmissionFilterSkipsHeaderCallbackAndBuffersBody {
    self.skipAdmission = YES;
    self.inlineCallbacks = YES;
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSString *response = [self sendRawRequest:
        @"POST /buffered HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqual(self.admissionFilterCount, (NSUInteger)1);
    XCTAssertEqual(self.headerCallbackCount, (NSUInteger)0);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testAdmissionFilterYesStillAsksForAdmission {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSString *response = [self sendRawRequest:
        @"POST /admitted HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nhello"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqual(self.admissionFilterCount, (NSUInteger)1);
    XCTAssertEqual(self.headerCallbackCount, (NSUInteger)1);
}

- (void)testSingleConnectionQueueStillServesConcurrentConnections {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.connectionQueueCount = 1;
    SKHTTPServerConfiguration *copied = [configuration copy];
    XCTAssertEqual(copied.connectionQueueCount, (NSUInteger)1);
    [self startServerWithConfiguration:configuration];
    int first = [self openConnectedSocketWithReceiveTimeout:2.0];
    int second = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"GET /one HTTP/1.1\r\nHost: localhost\r\n\r\n" toSocket:second];
    [self sendString:@"GET /two HTTP/1.1\r\nHost: localhost\r\n\r\n" toSocket:first];
    XCTAssertEqual([self statusCodeFromResponse:[self readSingleHTTPResponseFromSocket:second]], 200);
    XCTAssertEqual([self statusCodeFromResponse:[self readSingleHTTPResponseFromSocket:first]], 200);
    close(first);
    close(second);
}

- (void)testInheritedTCPListenerServesAndLeavesCallerDescriptorOpen {
    NSError *error = nil;
    int listener = SKHTTPCreateTCPListeningSocket(@"127.0.0.1", 0, 16, &error);
    XCTAssertGreaterThanOrEqual(listener, 0, @"%@", error);
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.logOperationalEvents = NO;
    self.server = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    XCTAssertTrue([self.server respondsToSelector:@selector(startWithInheritedTCPListeningSocket:error:)]);
    XCTAssertTrue([self.server startWithInheritedTCPListeningSocket:listener error:&error], @"%@", error);
    XCTAssertGreaterThan(self.server.port, (NSUInteger)0);
    NSString *response = [self sendRawRequest:@"GET /inherited HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    [self.server stop];
    XCTAssertNotEqual(fcntl(listener, F_GETFD), -1);
    close(listener);
}

- (void)testInheritedTCPListenerRejectsUnboundConnectedAndDatagramSockets {
    int unbound = socket(AF_INET, SOCK_STREAM, 0);
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.logOperationalEvents = NO;
    self.server = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    NSError *error = nil;
    XCTAssertFalse([self.server startWithInheritedTCPListeningSocket:unbound error:&error]);
    XCTAssertNotNil(error);
    close(unbound);
    int datagram = socket(AF_INET, SOCK_DGRAM, 0);
    self.server = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    XCTAssertFalse([self.server startWithInheritedTCPListeningSocket:datagram error:NULL]);
    close(datagram);

    // A connected client socket is bound too, but must not be accepted.
    int listener = SKHTTPCreateTCPListeningSocket(@"127.0.0.1", 0, 4, NULL);
    XCTAssertGreaterThanOrEqual(listener, 0);
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    XCTAssertEqual(getsockname(listener, (struct sockaddr *)&address, &length), 0);
    int client = socket(AF_INET, SOCK_STREAM, 0);
    XCTAssertEqual(connect(client, (struct sockaddr *)&address, length), 0);
    self.server = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    XCTAssertFalse([self.server startWithInheritedTCPListeningSocket:client error:NULL]);
    close(client);
    close(listener);
}

- (void)testInheritedTCPListenerAcceptsSocketFromAnotherServerInstance {
    // Workers each start a server on the same inherited socket.
    int listener = SKHTTPCreateTCPListeningSocket(@"127.0.0.1", 0, 16, NULL);
    XCTAssertGreaterThanOrEqual(listener, 0);
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.logOperationalEvents = NO;
    id<SKHTTPServer> first = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration
                                                                                        delegate:self];
    self.server = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    NSError *error = nil;
    XCTAssertTrue([first startWithInheritedTCPListeningSocket:listener error:&error], @"%@", error);
    XCTAssertTrue([self.server startWithInheritedTCPListeningSocket:listener error:&error], @"%@", error);
    XCTAssertEqual(first.port, self.server.port);
    for (int i = 0; i < 4; i++) {
        NSString *response = [self sendRawRequest:@"GET /shared HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                    shutdownWrite:YES];
        XCTAssertEqual([self statusCodeFromResponse:response], 200);
    }
    [first stop];
    NSString *response = [self sendRawRequest:@"GET /after HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    close(listener);
}

- (void)testAcceptsAValidStrictHTTP11Request {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *response = [self sendRawRequest:
        @"GET /secure?q=1 HTTP/1.1\r\nHost: localhost\r\nUser-Agent: ServerKitTests\r\n\r\n"
                                      shutdownWrite:YES];

    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertTrue([response.lowercaseString containsString:@"connection: keep-alive\r\n"]);
    XCTAssertTrue([response.lowercaseString containsString:@"content-length: 2\r\n"]);
    XCTAssertTrue([response containsString:@"X-Test: strict\r\n"]);
    XCTAssertTrue([response hasSuffix:@"\r\n\r\nok"]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testResponseBudgetRejectsBeforeReadingBodyIncludingLengthOverflow {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxAggregateResponseBytes = 1024;
    [self startServerWithConfiguration:configuration];
    for (NSNumber *length in @[ @1025, @2048, @(NSUIntegerMax) ]) {
        SKUnreadableResponseBody *probe = [[SKUnreadableResponseBody alloc] init];
        probe.reportedLength = length.unsignedIntegerValue;
        self.responseBody = probe;
        NSString *response = [self sendRawRequest:@"GET /large HTTP/1.1\r\nHost: localhost\r\n\r\n" shutdownWrite:YES];
        XCTAssertEqual([self statusCodeFromResponse:response], 503);
        XCTAssertEqual(probe.readAttempts, (NSUInteger)0);
        // Rejected responses must not leak reservations or poison later writes.
        self.responseBody = [@"ok" dataUsingEncoding:NSUTF8StringEncoding];
        NSString *small = [self sendRawRequest:@"GET /small HTTP/1.1\r\nHost: localhost\r\n\r\n" shutdownWrite:YES];
        XCTAssertEqual([self statusCodeFromResponse:small], 200);
        XCTAssertTrue([small hasSuffix:@"\r\n\r\nok"]);
    }
}

- (void)testSuppressedBodiesDoNotConsumeResponseBudgetOrReadBody {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxAggregateResponseBytes = 1024;
    [self startServerWithConfiguration:configuration];
    SKUnreadableResponseBody *probe = [[SKUnreadableResponseBody alloc] init];
    probe.reportedLength = NSUIntegerMax;
    self.responseBody = probe;
    for (NSNumber *status in @[ @200, @204, @205, @304 ]) {
        self.responseStatusCode = status.integerValue;
        NSString *method = status.integerValue == 200 ? @"HEAD" : @"GET";
        NSString *raw = [NSString stringWithFormat:@"%@ /large HTTP/1.1\r\nHost: localhost\r\n\r\n", method];
        NSString *response = [self sendRawRequest:raw shutdownWrite:YES];
        XCTAssertEqual([self statusCodeFromResponse:response], status.integerValue);
        XCTAssertTrue([response hasSuffix:@"\r\n\r\n"]);
        XCTAssertEqual(probe.readAttempts, (NSUInteger)0);
    }
}

- (void)testFailedBodyCopyReleasesReservedResponseCapacity {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxAggregateResponseBytes = 1024;
    [self startServerWithConfiguration:configuration];
    SKUnreadableResponseBody *probe = [[SKUnreadableResponseBody alloc] init];
    probe.reportedLength = 800; // Fits the budget, but throws on body access.
    self.responseBody = probe;
    NSString *failed = [self sendRawRequest:@"GET /throw HTTP/1.1\r\nHost: localhost\r\n\r\n" shutdownWrite:YES];
    XCTAssertEqual(failed.length, (NSUInteger)0);
    XCTAssertGreaterThan(probe.readAttempts, (NSUInteger)0);
    self.responseBody = [NSMutableData dataWithLength:800];
    NSString *recovered = [self sendRawRequest:@"GET /recovered HTTP/1.1\r\nHost: localhost\r\n\r\n" shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:recovered], 200);
}

- (void)testRoutingTargetSyntaxAttackCorpusIsRejectedBeforeDelegate {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    // Raw sockets are intentional: NSURLSession can remove dot segments before sending.
    for (NSString *target in @[
        @"http://localhost/admin", @"https://localhost/admin", @"//localhost/admin",
        @"///admin", @"admin", @"*", @"/admin#fragment", @"/admin\\..\\private",
        @"/bad%", @"/bad%2", @"/bad%GG", @"/bad%0g", @"/bad%u002e",
        @"/bad%00", @"/bad%01", @"/bad%09", @"/bad%0a", @"/bad%0D", @"/bad%1f", @"/bad%7F",
        @"/safe?query=%00", @"/safe?query=%zz", @"/safe?query=#fragment"
    ]) {
        NSString *raw = [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: localhost\r\n\r\n", target];
        XCTAssertTrue([self isRejectedResponse:[self sendRawRequest:raw shutdownWrite:YES]], @"%@", target);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testTransportStrictPathCorpus {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    for (NSString *target in SKRejectedPathCases()) {
        // A literal ? delimits valid query data in a request target, not in a path.
        if ([target isEqualToString:@"/a?query"]) continue;
        NSString *raw = [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: localhost\r\n\r\n", target];
        XCTAssertTrue([self isRejectedResponse:[self sendRawRequest:raw shutdownWrite:YES]], @"%@", target);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
    for (NSString *target in [SKAcceptedPathCases() arrayByAddingObjectsFromArray:@[
        @"/safe?next=../../admin", @"/safe?next=%252e%252e", @"/safe?next=a%2fb", @"/a?query"
    ]]) {
        NSString *raw = [NSString stringWithFormat:@"GET %@ HTTP/1.1\r\nHost: localhost\r\n\r\n", target];
        XCTAssertEqual([self statusCodeFromResponse:[self sendRawRequest:raw shutdownWrite:YES]], 200, @"%@", target);
        XCTAssertEqualObjects(self.lastRequestTarget, target);
    }
}

- (void)testAsteriskFormIsRejectedBeforeRouting {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSString *options = [self sendRawRequest:@"OPTIONS * HTTP/1.1\r\nHost: localhost\r\n\r\n" shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:options]);
    for (NSString *method in @[ @"GET", @"POST", @"PUT", @"DELETE", @"PATCH", @"HEAD" ]) {
        NSString *raw = [NSString stringWithFormat:@"%@ * HTTP/1.1\r\nHost: localhost\r\n\r\n", method];
        XCTAssertTrue([self isRejectedResponse:[self sendRawRequest:raw shutdownWrite:YES]], @"%@", method);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testRoutingTargetValidationSurvivesFragmentedPercentTriplets {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    for (NSString *suffix in @[ @"2e%2e", @"0a", @"zz", @"63af%C3%A9" ]) {
        int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];
        [self sendString:@"GET /%" toSocket:socketFD];
        NSString *rest = [NSString stringWithFormat:@"%@/ HTTP/1.1\r\nHost: localhost\r\n\r\n", suffix];
        [self sendString:rest toSocket:socketFD];
        NSString *response = [self responseForSocketAndClose:socketFD];
        if ([suffix isEqualToString:@"63af%C3%A9"])
            XCTAssertEqual([self statusCodeFromResponse:response], 200);
        else
            XCTAssertTrue([self isRejectedResponse:response]);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
    XCTAssertEqualObjects(self.lastRequestTarget, @"/%63af%C3%A9/");
}

- (void)testRejectsMissingHostDuplicateHeadersAndPipelining {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *missingHost = [self sendRawRequest:@"GET / HTTP/1.1\r\n\r\n"
                                    shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:missingHost], 400);

    NSString *duplicate = [self sendRawRequest:
        @"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx"
                                         shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:duplicate], 400);

    NSString *pipelined = [self sendRawRequest:
        @"GET /first HTTP/1.1\r\nHost: localhost\r\n\r\nGET /second HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                          shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:pipelined], 200);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testRejectsAmbiguousAndUnsupportedMessageFraming {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *ambiguous = [self sendRawRequest:
        @"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
                                         shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:ambiguous], 400);

    NSString *chunked = [self sendRawRequest:
        @"POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
                                       shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:chunked], 501);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testEnforcesTargetHeaderCountHeaderBytesAndBodyLimitsBeforeDelegate {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestTargetBytes = 16;
    configuration.maxRequestHeaderBytes = 128;
    configuration.maxRequestHeaderCount = 2;
    configuration.maxRequestBodyBytes = 4;
    [self startServerWithConfiguration:configuration];

    NSString *longTarget = [self sendRawRequest:
        @"GET /this-target-is-too-long HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                          shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:longTarget], 414);

    NSString *tooManyHeaders = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\nX-One: 1\r\nX-Two: 2\r\n\r\n"
                                              shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:tooManyHeaders], 431);

    NSString *largeHeaderValue = [@"a" stringByPaddingToLength:160
                                                     withString:@"a"
                                                startingAtIndex:0];
    NSString *largeHeaderRequest = [NSString stringWithFormat:
        @"GET / HTTP/1.1\r\nHost: localhost\r\nX-Large: %@\r\n\r\n", largeHeaderValue];
    NSString *largeHeader = [self sendRawRequest:largeHeaderRequest shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:largeHeader]);

    NSString *largeBody = [self sendRawRequest:
        @"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\n12345"
                                        shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:largeBody], 413);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testEnforcesAggregateRequestBodyBudgetAcrossConnections {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestBodyBytes = 8;
    configuration.maxAggregateRequestBodyBytes = 8;
    [self startServerWithConfiguration:configuration];

    int firstSocket = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"POST /first HTTP/1.1\r\nHost: localhost\r\nContent-Length: 8\r\n\r\n12345"
              toSocket:firstSocket];

    // Different connection queues may run in either order. Wait for the
    // first reservation before testing the second connection's rejection.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.0];
    NSUInteger reserved = 0;
    do {
        reserved = [[self synchronousStatistics][@"request_body_bytes"] unsignedIntegerValue];
        if (reserved == 8) break;
        [NSThread sleepForTimeInterval:0.001];
    } while (deadline.timeIntervalSinceNow > 0);
    XCTAssertEqual(reserved, (NSUInteger)8);

    int secondSocket = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"POST /second HTTP/1.1\r\nHost: localhost\r\nContent-Length: 8\r\n\r\n6789"
              toSocket:secondSocket];
    NSString *rejected = [self responseForSocketAndClose:secondSocket];
    XCTAssertEqual([self statusCodeFromResponse:rejected], 503);

    [self sendString:@"678" toSocket:firstSocket];
    NSString *accepted = [self responseForSocketAndClose:firstSocket];
    XCTAssertEqual([self statusCodeFromResponse:accepted], 200);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testEnforcesRequestLineHeaderFieldAndMethodSecurityDefaultsBeforeDelegate {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestTargetBytes = 32;
    configuration.maxRequestLineBytes = 40;
    configuration.maxRequestHeaderBytes = 512;
    configuration.maxRequestHeaderNameBytes = 8;
    configuration.maxRequestHeaderValueBytes = 12;
    [self startServerWithConfiguration:configuration];

    NSString *longRequestLine = [self sendRawRequest:
        @"GET /this-request-line-is-too-long HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                          shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:longRequestLine], 414);

    NSString *longHeaderName = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\nX-Header-Name-Is-Too-Long: 1\r\n\r\n"
                                           shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:longHeaderName], 431);

    NSString *longHeaderValue = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\nX-Test: value-is-too-long\r\n\r\n"
                                            shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:longHeaderValue], 431);

    NSString *disallowedMethod = [self sendRawRequest:
        @"TRACE / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                             shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:disallowedMethod]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testAllowedMethodsCanBeNarrowed {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.allowedHTTPMethods = [NSSet setWithArray:@[ @"GET" ]];
    [self startServerWithConfiguration:configuration];

    NSString *allowed = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                 shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:allowed], 200);

    NSString *disallowed = [self sendRawRequest:
        @"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n"
                                    shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:disallowed]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testStrictParsingRejectsBareLineFeedsAndWhitespaceBeforeHeaderColon {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *bareLF = [self sendRawRequest:@"GET / HTTP/1.1\nHost: localhost\n\n"
                                      shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:bareLF]);

    NSString *badHeader = [self sendRawRequest:@"GET / HTTP/1.1\r\nHost : localhost\r\n\r\n"
                                          shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:badHeader]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testRejectsAmbiguousTargetsEncodedControlsAndInvalidHosts {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *authorityLike = [self sendRawRequest:
        @"GET //example.com/path HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                            shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:authorityLike], 400);

    NSString *badEscape = [self sendRawRequest:
        @"GET /bad%zz HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                         shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:badEscape]);

    NSString *encodedControl = [self sendRawRequest:
        @"GET /bad%0a HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                              shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:encodedControl]);

    NSString *invalidHost = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: good.example,bad.example\r\n\r\n"
                                           shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:invalidHost], 400);

    NSArray<NSString *> *invalidAuthorities = @[
        @"[app.example]attacker.invalid",
        @"[app.example]",
        @"[::1",
        @"[]",
        @"localhost:65536",
        @"localhost:not-a-port",
        @"one:two:three",
        @".example.com",
        @"example..com"
    ];
    for (NSString *host in invalidAuthorities) {
        NSString *raw = [NSString stringWithFormat:
            @"GET / HTTP/1.1\r\nHost: %@\r\n\r\n", host];
        NSString *response = [self sendRawRequest:raw shutdownWrite:YES];
        XCTAssertEqual([self statusCodeFromResponse:response], 400, @"Host: %@", host);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testAcceptsStrictBracketedIPv6Authority {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *response = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n"
                                      shutdownWrite:YES];

    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testRejectsMalformedRequestCorpusWithoutCallingDelegate {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    uint8_t nulTarget[] = {
        'G', 'E', 'T', ' ', '/', 'b', 'a', 'd', 0x00, 'p', 'a', 't', 'h', ' ',
        'H', 'T', 'T', 'P', '/', '1', '.', '1', '\r', '\n', 'H', 'o', 's', 't',
        ':', ' ', 'l', 'o', 'c', 'a', 'l', 'h', 'o', 's', 't', '\r', '\n',
        '\r', '\n'
    };
    uint8_t binaryHeaderValue[] = {
        'G', 'E', 'T', ' ', '/', ' ', 'H', 'T', 'T', 'P', '/', '1', '.', '1',
        '\r', '\n', 'H', 'o', 's', 't', ':', ' ', 'l', 'o', 'c', 'a', 'l', 'h',
        'o', 's', 't', '\r', '\n', 'X', '-', 'B', 'i', 'n', 'a', 'r', 'y', ':',
        ' ', 0xff, '\r', '\n', '\r', '\n'
    };

    NSArray<NSDictionary<NSString *, id> *> *malformedRequests = @[
        @{ @"name": @"method with embedded space",
           @"data": [@"G ET / HTTP/1.1\r\nHost: localhost\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"unsupported HTTP minor version",
           @"data": [@"GET / HTTP/1.2\r\nHost: localhost\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"obsolete folded header",
           @"data": [@"GET / HTTP/1.1\r\nHost: localhost\r\nX-Test: one\r\n two\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"negative content length",
           @"data": [@"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: -1\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"overflow content length",
           @"data": [@"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 999999999999999999999\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"expect header",
           @"data": [@"GET / HTTP/1.1\r\nHost: localhost\r\nExpect: 100-continue\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"upgrade header",
           @"data": [@"GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"connect method",
           @"data": [@"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding] },
        @{ @"name": @"embedded nul target",
           @"data": [NSData dataWithBytes:nulTarget length:sizeof(nulTarget)] },
        @{ @"name": @"non-ascii header value",
           @"data": [NSData dataWithBytes:binaryHeaderValue length:sizeof(binaryHeaderValue)] }
    ];

    for (NSDictionary<NSString *, id> *requestCase in malformedRequests) {
        NSString *name = requestCase[@"name"];
        NSData *request = requestCase[@"data"];
        NSString *response = [self sendRawRequestData:request shutdownWrite:YES];
        NSInteger statusCode = [self statusCodeFromPossiblyEmptyResponse:response];
        XCTAssertTrue(statusCode == 0 ||
                      statusCode == 400 || statusCode == 403 ||
                      statusCode == 413 ||
                      statusCode == 405 ||
                      statusCode == 417 ||
                      statusCode == 431 ||
                      statusCode == 505,
                      @"Expected rejection response for %@, got %ld for %@",
                      name,
                      (long)statusCode,
                      response);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testRejectsDeterministicBinaryFuzzCorpusWithoutCallingDelegate {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    uint8_t nulBytes[] = { 0x00, 0x00, 0x00, 0x00 };
    uint8_t partialRequestWithControl[] = {
        'G', 'E', 'T', ' ', '/', 0x1f, ' ', 'H', 'T', 'T', 'P', '/', '1', '.', '1',
        '\r', '\n', 'H', 'o', 's', 't', ':', ' ', 'l', 'o', 'c', 'a', 'l', 'h',
        'o', 's', 't', '\r', '\n', '\r', '\n'
    };
    uint8_t invalidHeaderName[] = {
        'G', 'E', 'T', ' ', '/', ' ', 'H', 'T', 'T', 'P', '/', '1', '.', '1',
        '\r', '\n', 'H', 'o', 's', 't', ':', ' ', 'l', 'o', 'c', 'a', 'l', 'h',
        'o', 's', 't', '\r', '\n', 'B', 'a', 'd', 0x7f, 'N', 'a', 'm', 'e',
        ':', ' ', '1', '\r', '\n', '\r', '\n'
    };
    uint8_t nonAsciiTarget[] = {
        'G', 'E', 'T', ' ', '/', 0xc3, 0xa9, ' ', 'H', 'T', 'T', 'P', '/', '1',
        '.', '1', '\r', '\n', 'H', 'o', 's', 't', ':', ' ', 'l', 'o', 'c', 'a',
        'l', 'h', 'o', 's', 't', '\r', '\n', '\r', '\n'
    };

    NSArray<NSData *> *fuzzCorpus = @[
        [NSData dataWithBytes:nulBytes length:sizeof(nulBytes)],
        [NSData dataWithBytes:partialRequestWithControl length:sizeof(partialRequestWithControl)],
        [NSData dataWithBytes:invalidHeaderName length:sizeof(invalidHeaderName)],
        [NSData dataWithBytes:nonAsciiTarget length:sizeof(nonAsciiTarget)]
    ];

    for (NSData *request in fuzzCorpus) {
        NSString *response = [self sendRawRequestData:request shutdownWrite:YES];
        NSInteger statusCode = [self statusCodeFromPossiblyEmptyResponse:response];
        XCTAssertTrue(statusCode == 0 || statusCode == 400 ||
                      statusCode == 403 || statusCode == 431,
                      @"Expected malformed binary input to be rejected or closed, got %ld for %@",
                      (long)statusCode,
                      response);
    }
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testPartialRequestTimesOut {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.readTimeout = 0.1;
    [self startServerWithConfiguration:configuration];

    NSString *response = [self sendRawRequest:@"GET / HTTP/1.1\r\nHost: localhost"
                                      shutdownWrite:NO];
    XCTAssertTrue([self isRejectedResponse:response]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testBlockedHandlerDoesNotBlockOtherConnections {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.handlerTimeout = 2.0;
    self.shouldBlockResponse = YES;
    self.handlerStarted = dispatch_semaphore_create(0);
    self.releaseHandler = dispatch_semaphore_create(0);
    [self startServerWithConfiguration:configuration];

    dispatch_semaphore_t clientFinished = dispatch_semaphore_create(0);
    __block NSString *validResponse = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        validResponse = [self sendRawRequest:@"GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n"
                               shutdownWrite:YES];
        dispatch_semaphore_signal(clientFinished);
    });
    XCTAssertEqual(dispatch_semaphore_wait(self.handlerStarted,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);

    NSDate *startedAt = [NSDate date];
    NSString *badResponse = [self sendRawRequest:@"GET / HTTP/1.1\r\n\r\n"
                                   shutdownWrite:YES];
    NSTimeInterval elapsed = -startedAt.timeIntervalSinceNow;
    XCTAssertEqual([self statusCodeFromResponse:badResponse], 400);
    XCTAssertLessThan(elapsed, 0.5);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);

    dispatch_semaphore_signal(self.releaseHandler);
    XCTAssertEqual(dispatch_semaphore_wait(clientFinished,
                                           dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                   0L);
    XCTAssertEqual([self statusCodeFromResponse:validResponse], 200);
}

- (void)testPipelinedBytesArrivingWhileHandlerRunsCloseConnectionAfterCurrentResponse {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.enableKeepAlive = YES;
    configuration.handlerTimeout = 2.0;
    self.shouldBlockResponse = YES;
    self.handlerStarted = dispatch_semaphore_create(0);
    self.releaseHandler = dispatch_semaphore_create(0);
    [self startServerWithConfiguration:configuration];

    int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n"
            toSocket:socketFD];
    XCTAssertEqual(dispatch_semaphore_wait(self.handlerStarted,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);

    [self sendString:@"GET /second HTTP/1.1\r\nHost: localhost\r\n\r\n"
            toSocket:socketFD];
    [NSThread sleepForTimeInterval:0.1];
    dispatch_semaphore_signal(self.releaseHandler);

    NSString *response = [self readSingleHTTPResponseFromSocket:socketFD];
    XCTAssertTrue(response.length == 0 || [self statusCodeFromResponse:response] == 200);
    XCTAssertTrue(response.length == 0 || [response.lowercaseString containsString:@"connection: close\r\n"]);

    uint8_t byte = 0;
    ssize_t count = recv(socketFD, &byte, sizeof(byte), 0);
    XCTAssertLessThanOrEqual(count, 0);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
    close(socketFD);
}

- (void)testHeaderDeadlineRejectsSlowHeaderDripBeforeSocketReadTimeout {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.readTimeout = 1.0;
    configuration.requestHeaderTimeout = 0.15;
    configuration.connectionTimeout = 2.0;
    [self startServerWithConfiguration:configuration];

    int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];
    NSData *partialHeader = [@"GET / HTTP/1.1\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    XCTAssertGreaterThan(send(socketFD, partialHeader.bytes, partialHeader.length, 0), 0);

    NSDate *started = [NSDate date];
    NSString *response = [self responseForSocketAndClose:socketFD];
    NSTimeInterval elapsed = -started.timeIntervalSinceNow;

    XCTAssertTrue([self isRejectedResponse:response]);
    XCTAssertLessThan(elapsed, 0.75);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testBodyDeadlineRejectsSlowBodyDripBeforeSocketReadTimeout {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.readTimeout = 1.0;
    configuration.requestHeaderTimeout = 1.0;
    configuration.requestBodyTimeout = 0.15;
    configuration.connectionTimeout = 2.0;
    [self startServerWithConfiguration:configuration];

    int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];
    NSData *partialBody =
        [@"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\na"
         dataUsingEncoding:NSASCIIStringEncoding];
    XCTAssertGreaterThan(send(socketFD, partialBody.bytes, partialBody.length, 0), 0);

    NSDate *started = [NSDate date];
    NSString *response = [self responseForSocketAndClose:socketFD];
    NSTimeInterval elapsed = -started.timeIntervalSinceNow;

    XCTAssertTrue([self isRejectedResponse:response]);
    XCTAssertLessThan(elapsed, 0.75);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);
}

- (void)testRejectsConnectionsAboveConfiguredCap {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxConcurrentConnections = 1;
    configuration.requestHeaderTimeout = 2.0;
    [self startServerWithConfiguration:configuration];

    int occupiedSocket = [self openConnectedSocketWithReceiveTimeout:2.0];
    NSData *partialRequest =
        [@"GET / HTTP/1.1\r\nHost: localhost"
         dataUsingEncoding:NSASCIIStringEncoding];
    XCTAssertGreaterThan(send(occupiedSocket, partialRequest.bytes, partialRequest.length, 0), 0);
    [NSThread sleepForTimeInterval:0.1];

    NSString *overflowResponse = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                               shutdownWrite:YES];
    XCTAssertTrue([self isRejectedResponse:overflowResponse]);
    XCTAssertTrue(overflowResponse.length == 0 || [overflowResponse.lowercaseString containsString:@"connection: close\r\n"]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)0);

    close(occupiedSocket);
}

- (void)testLingeringCloseDoesNotHoldConnectionSlot {
    // After a Connection: close response the server lingers (FIN sent, input
    // discarded) until the peer closes. That connection has finished its work
    // and must not keep a new client out at the connection cap.
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxConcurrentConnections = 1;
    configuration.enableKeepAlive = NO;
    [self startServerWithConfiguration:configuration];

    int lingering = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n" toSocket:lingering];
    NSString *firstResponse = [self readSingleHTTPResponseFromSocket:lingering];
    XCTAssertEqual([self statusCodeFromResponse:firstResponse], 200);

    // The client can read the last byte before the server has entered
    // lingering close. Observe that transition while the first socket is open.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1];
    NSDictionary *state = [self synchronousStatistics];
    while (![state[@"lingering_connections"] unsignedIntegerValue] && deadline.timeIntervalSinceNow > 0) {
        [NSThread sleepForTimeInterval:0.001];
        state = [self synchronousStatistics];
    }
    XCTAssertEqualObjects(state[@"lingering_connections"], @1);
    XCTAssertEqualObjects(state[@"active_connections"], @0);
    NSString *secondResponse = [self sendRawRequest:@"GET /second HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:secondResponse], 200);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)2);
    close(lingering);
}

- (void)testKeepAliveSwitchesBetweenStreamingAndBufferedBodies {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxKeepAliveRequests = 3;
    self.streamRequests = YES;
    self.streamLimit = 16;
    self.retainCallbacks = YES;
    [self startServerWithConfiguration:configuration];
    int fd = [self openConnectedSocketWithReceiveTimeout:3.0];
    [self sendString:@"POST /upload HTTP/1.1\r\nHost: a.test\r\nX-Secret: first\r\nContent-Length: 4\r\n\r\ndata"
            toSocket:fd];
    XCTAssertEqual([self statusCodeFromResponse:[self readSingleHTTPResponseFromSocket:fd]], 200);
    NSData *first = self.streamData;
    self.streamRequests = NO;
    [self sendString:@"POST /next HTTP/1.1\r\nHost: b.test\r\nContent-Length: 1\r\n\r\nb" toSocket:fd];
    XCTAssertEqual([self statusCodeFromResponse:[self readSingleHTTPResponseFromSocket:fd]], 200);
    SKHTTPRequest *buffered = self.retainedRequest;
    self.streamRequests = YES;
    [self sendString:@"POST /last HTTP/1.1\r\nHost: c.test\r\nContent-Length: 2\r\n\r\ncc" toSocket:fd];
    XCTAssertEqual([self statusCodeFromResponse:[self responseForSocketAndClose:fd]], 200);
    XCTAssertEqualObjects(first, [@"data" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqualObjects(buffered.body, [@"b" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqualObjects(buffered.target, @"/next");
    XCTAssertNil(buffered.headers[@"X-Secret"]);
    XCTAssertEqualObjects(self.streamData, [@"cc" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqual(self.headerCallbackCount, 3u);
    XCTAssertEqual(self.receivedRequestCount, 1u);
    XCTAssertEqual(self.streamCancellations, 0u);
}

- (void)testKeepAliveSeparatesRequestsAndIgnoresLateCompletion {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxKeepAliveRequests = 3;
    self.handlerStarted = dispatch_semaphore_create(0);
    self.releaseHandler = dispatch_semaphore_create(0);
    self.retainCallbacks = YES;
    [self startServerWithConfiguration:configuration];
    int fd = [self openConnectedSocketWithReceiveTimeout:3.0];
    [self sendString:@"POST /a?token=first HTTP/1.1\r\nHost: a.test\r\nAuthorization: Bearer one\r\n"
                      "Cookie: id=one\r\nX-Only-First: 1\r\nContent-Length: 6\r\n\r\nsecret" toSocket:fd];
    XCTAssertEqual([self statusCodeFromResponse:[self readSingleHTTPResponseFromSocket:fd]], 200);
    SKHTTPRequest *first = self.retainedRequest;
    SKHTTPResponseCompletion late = self.retainedCompletion;
    XCTAssertNotNil(late);

    self.shouldBlockResponse = YES;
    [self sendString:@"GET /b HTTP/1.1\r\nHost: b.test\r\n\r\n" toSocket:fd];
    XCTAssertEqual(dispatch_semaphore_wait(self.handlerStarted, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)), 0);
    SKHTTPRequest *second = self.retainedRequest;
    if (late) late([SKHTTPResponse text:@"secret" statusCode:409]);
    self.shouldBlockResponse = NO;
    dispatch_semaphore_signal(self.releaseHandler);
    NSString *response = [self readSingleHTTPResponseFromSocket:fd];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertFalse([response containsString:@"secret"]);
    [self sendString:@"POST /c HTTP/1.1\r\nHost: c.test\r\nCookie: id=three\r\nContent-Length: 1\r\n\r\nx" toSocket:fd];
    XCTAssertEqual([self statusCodeFromResponse:[self responseForSocketAndClose:fd]], 200);
    SKHTTPRequest *third = self.retainedRequest;
    XCTAssertEqual(self.headerCallbackCount, 3u);
    XCTAssertEqual(self.receivedRequestCount, 3u);
    XCTAssertEqualObjects(first.target, @"/a?token=first");
    XCTAssertEqualObjects(first.headers[@"Authorization"], @"Bearer one");
    XCTAssertEqualObjects(first.headers[@"Cookie"], @"id=one");
    XCTAssertEqualObjects(first.body, [@"secret" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqualObjects(second.method, @"GET");
    XCTAssertEqualObjects(second.target, @"/b");
    XCTAssertEqual(second.headers.count, 1u);
    XCTAssertEqualObjects(second.headers[@"Host"], @"b.test");
    XCTAssertNil(second.headers[@"Authorization"]);
    XCTAssertNil(second.headers[@"Cookie"]);
    XCTAssertEqual(second.body.length, 0u);
    XCTAssertEqualObjects(third.headers[@"Cookie"], @"id=three");
    XCTAssertNil(third.headers[@"X-Only-First"]);
    XCTAssertNil(third.headers[@"Authorization"]);
    XCTAssertEqualObjects(third.body, [@"x" dataUsingEncoding:NSUTF8StringEncoding]);
    self.retainedCompletion = nil;
}

- (void)testKeepAliveAllowsSequentialRequestsUntilRequestLimit {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    XCTAssertTrue(configuration.enableKeepAlive);
    configuration.maxKeepAliveRequests = 2;
    configuration.keepAliveIdleTimeout = 1.0;
    [self startServerWithConfiguration:configuration];

    int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n"
            toSocket:socketFD];
    NSString *firstResponse = [self readSingleHTTPResponseFromSocket:socketFD];
    XCTAssertEqual([self statusCodeFromResponse:firstResponse], 200);
    XCTAssertTrue([firstResponse.lowercaseString containsString:@"connection: keep-alive\r\n"]);
    XCTAssertTrue([firstResponse.lowercaseString containsString:@"keep-alive: timeout=1, max=1\r\n"]);

    [self sendString:@"GET /second HTTP/1.1\r\nHost: localhost\r\n\r\n"
            toSocket:socketFD];
    NSString *secondResponse = [self responseForSocketAndClose:socketFD];
    XCTAssertEqual([self statusCodeFromResponse:secondResponse], 200);
    XCTAssertTrue([secondResponse.lowercaseString containsString:@"connection: close\r\n"]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)2);
}

- (void)testKeepAliveIdleTimeoutClosesWithoutCallingDelegateAgain {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.enableKeepAlive = YES;
    configuration.keepAliveIdleTimeout = 0.1;
    configuration.requestHeaderTimeout = 1.0;
    configuration.readTimeout = 1.0;
    [self startServerWithConfiguration:configuration];

    int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];
    [self sendString:@"GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n"
            toSocket:socketFD];
    NSString *firstResponse = [self readSingleHTTPResponseFromSocket:socketFD];
    XCTAssertEqual([self statusCodeFromResponse:firstResponse], 200);
    XCTAssertTrue([firstResponse.lowercaseString containsString:@"connection: keep-alive\r\n"]);

    char byte = 0;
    NSDate *started = [NSDate date];
    ssize_t count = recv(socketFD, &byte, 1, 0);
    NSTimeInterval elapsed = -started.timeIntervalSinceNow;
    XCTAssertEqual(count, 0);
    XCTAssertLessThan(elapsed, 1.0);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
    close(socketFD);
}

- (void)testKeepAliveHonorsClientConnectionClose {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.enableKeepAlive = YES;
    [self startServerWithConfiguration:configuration];

    NSString *response = [self sendRawRequest:
        @"GET /close HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
                                      shutdownWrite:YES];
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertTrue([response.lowercaseString containsString:@"connection: close\r\n"]);
    XCTAssertFalse([response.lowercaseString containsString:@"keep-alive:"]);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testStopWaitsForActiveRequestDuringGracefulShutdown {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.gracefulShutdownTimeout = 1.0;
    configuration.handlerTimeout = 2.0;
    self.shouldBlockResponse = YES;
    self.handlerStarted = dispatch_semaphore_create(0);
    self.releaseHandler = dispatch_semaphore_create(0);
    [self startServerWithConfiguration:configuration];

    dispatch_semaphore_t clientFinished = dispatch_semaphore_create(0);
    dispatch_semaphore_t stopFinished = dispatch_semaphore_create(0);
    __block NSString *response = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        response = [self sendRawRequest:@"GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n"
                           shutdownWrite:YES];
        dispatch_semaphore_signal(clientFinished);
    });
    XCTAssertEqual(dispatch_semaphore_wait(self.handlerStarted,
                                           dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)),
                   0L);

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self.server stop];
        dispatch_semaphore_signal(stopFinished);
    });
    XCTAssertNotEqual(dispatch_semaphore_wait(stopFinished,
                                             dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)),
                      0L);

    dispatch_semaphore_signal(self.releaseHandler);
    XCTAssertEqual(dispatch_semaphore_wait(stopFinished,
                                           dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                   0L);
    XCTAssertEqual(dispatch_semaphore_wait(clientFinished,
                                           dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)),
                   0L);
    XCTAssertEqual([self statusCodeFromResponse:response], 200);
    XCTAssertEqual(self.receivedRequestCount, (NSUInteger)1);
}

- (void)testResponseRejectsHeaderInjectionAndReservedFramingHeaders {
    XCTAssertThrowsSpecificNamed([[SKHTTPResponse alloc]
        initWithStatusCode:200
                   headers:@{ @"X-Test": @"safe\r\nInjected: true" }
                      body:[NSData data]], NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed([[SKHTTPResponse alloc]
        initWithStatusCode:200
                   headers:@{ @"Transfer-Encoding": @"chunked" }
                      body:[NSData data]], NSException, NSInvalidArgumentException);
    XCTAssertThrowsSpecificNamed(([[SKHTTPResponse alloc]
        initWithStatusCode:200
                   headers:@{ @"X-Test": @"one", @"x-test": @"two" }
                      body:[NSData data]]), NSException, NSInvalidArgumentException);
}

- (void)testResponseDeepCopiesMutableHeaderValues {
    NSMutableString *value = [NSMutableString stringWithString:@"safe"];
    SKHTTPResponse *response = [[SKHTTPResponse alloc]
        initWithStatusCode:200
                   headers:@{ @"X-Test": value }
                      body:[NSData data]];

    [value appendString:@"\r\nInjected: true"];

    XCTAssertEqualObjects(response.headers[@"X-Test"], @"safe");
}

- (void)testSerializesEachSetCookieAsASeparateHeaderField {
    self.responseSetCookies = @[ @"first=one; Secure", @"second=two; Secure" ];
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];

    NSString *response = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                      shutdownWrite:YES];

    XCTAssertTrue([response.lowercaseString containsString:@"set-cookie: first=one; secure\r\n"]);
    XCTAssertTrue([response.lowercaseString containsString:@"set-cookie: second=two; secure\r\n"]);
}

- (void)testBodylessStatusesAndHeadHaveUnambiguousFraming {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    self.responseBody = [@"payload" dataUsingEncoding:NSUTF8StringEncoding];

    NSString *head = [self sendRawRequest:
        @"HEAD / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                  shutdownWrite:YES];
    XCTAssertTrue([head.lowercaseString containsString:@"content-length: 7\r\n"]);
    XCTAssertTrue([head hasSuffix:@"\r\n\r\n"]);

    self.responseStatusCode = 204;
    NSString *noContent = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                       shutdownWrite:YES];
    XCTAssertFalse([noContent.lowercaseString containsString:@"content-length:"]);
    XCTAssertTrue([noContent hasSuffix:@"\r\n\r\n"]);

    self.responseStatusCode = 205;
    NSString *resetContent = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                          shutdownWrite:YES];
    XCTAssertTrue([resetContent.lowercaseString containsString:@"content-length: 0\r\n"]);
    XCTAssertTrue([resetContent hasSuffix:@"\r\n\r\n"]);

    self.responseStatusCode = 304;
    NSString *notModified = [self sendRawRequest:
        @"GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
                                        shutdownWrite:YES];
    XCTAssertFalse([notModified.lowercaseString containsString:@"content-length:"]);
    XCTAssertTrue([notModified hasSuffix:@"\r\n\r\n"]);
}

- (void)testRejectsUnsafeResourceConfiguration {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxConcurrentConnections = 0;
    id<SKHTTPServerFactory> factory = [[SKDefaultHTTPServerFactory alloc] init];
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    NSError *error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxAggregateRequestBodyBytes = configuration.maxRequestBodyBytes - 1;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.requestBodyTimeout = 0.0;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestLineBytes = 1;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestHeaderNameBytes = 0;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxRequestHeaderValueBytes = 0;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.allowedHTTPMethods = [NSSet setWithArray:@[]];
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.allowedHTTPMethods = [NSSet setWithArray:@[ @"BAD METHOD" ]];
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.enableKeepAlive = YES;
    configuration.maxKeepAliveRequests = 0;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.gracefulShutdownTimeout = -0.1;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.enableKeepAlive = YES;
    configuration.keepAliveIdleTimeout = 0.0;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqualObjects(error.domain, SKHTTPServerErrorDomain);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxUploadChunkBytes = 0;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.maxAggregateUploadBufferedBytes =
        configuration.maxUploadBufferedBytesPerRequest - 1;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);

    configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.uploadReceiveTotalTimeout = configuration.uploadReceiveIdleTimeout - 1;
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    error = nil;
    XCTAssertFalse([self.server startOnPort:0 error:&error]);
    XCTAssertEqual(error.code, SKHTTPServerErrorInvalidConfiguration);
}

- (void)startServerWithConfiguration:(SKHTTPServerConfiguration *)configuration {
    id<SKHTTPServerFactory> factory = [[SKDefaultHTTPServerFactory alloc] init];
    self.server = [factory serverWithConfiguration:configuration delegate:self];
    NSError *error = nil;
    XCTAssertTrue([self.server startOnPort:0 error:&error]);
    XCTAssertNil(error);
    XCTAssertGreaterThan(self.server.port, (NSUInteger)0);
}

- (NSInteger)sendGeneratedStreamingBodyOfLength:(NSUInteger)length fillByte:(uint8_t)fillByte {
    int socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (socketFD < 0) return -101;
    struct timeval timeout = { .tv_sec = 120, .tv_usec = 0 };
    setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)self.server.port);
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    if (connect(socketFD, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(socketFD);
        return -102;
    }
    NSData *header = [[NSString stringWithFormat:
        @"POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/octet-stream\r\nContent-Length: %lu\r\n\r\n",
        (unsigned long)length] dataUsingEncoding:NSASCIIStringEncoding];
    const uint8_t *headerBytes = header.bytes;
    NSUInteger headerOffset = 0;
    while (headerOffset < header.length) {
        ssize_t count = send(socketFD, headerBytes + headerOffset, header.length - headerOffset, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            NSString *response = [self responseForSocketAndClose:socketFD];
            NSInteger status = [self statusCodeFromPossiblyEmptyResponse:response];
            return status != 0 ? status : -1000 - errno;
        }
        headerOffset += (NSUInteger)count;
    }
    uint8_t body[64 * 1024];
    memset(body, fillByte, sizeof(body));
    NSUInteger remaining = length;
    while (remaining > 0) {
        NSUInteger amount = MIN(remaining, sizeof(body));
        ssize_t count = send(socketFD, body, amount, 0);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            NSString *response = [self responseForSocketAndClose:socketFD];
            NSInteger status = [self statusCodeFromPossiblyEmptyResponse:response];
            return status != 0 ? status : -2000 - errno;
        }
        remaining -= (NSUInteger)count;
    }
    NSString *response = [self responseForSocketAndClose:socketFD];
    return [self statusCodeFromPossiblyEmptyResponse:response];
}

- (NSDictionary<NSString *, NSNumber *> *)synchronousStatistics {
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    __block NSDictionary<NSString *, NSNumber *> *statistics = @{};
    [self.server statisticsWithCompletion:^(NSDictionary<NSString *,NSNumber *> *value) {
        statistics = value ?: @{};
        dispatch_semaphore_signal(ready);
    }];
    dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
    return statistics;
}

- (NSString *)sendRawRequest:(NSString *)request shutdownWrite:(BOOL)shutdownWrite {
    NSData *requestData = [request dataUsingEncoding:NSUTF8StringEncoding];
    return [self sendRawRequestData:requestData shutdownWrite:shutdownWrite];
}

- (NSString *)sendRawRequestData:(NSData *)requestData shutdownWrite:(BOOL)shutdownWrite {
    // A complete HTTP message is self-delimiting.  Keep the TCP write side
    // open while reading the response; a peer close during a streaming upload
    // is deliberately treated as a truncated request.
    (void)shutdownWrite;
    int socketFD = [self openConnectedSocketWithReceiveTimeout:2.0];

    const uint8_t *bytes = requestData.bytes;
    NSUInteger offset = 0;
    while (offset < requestData.length) {
        ssize_t written = send(socketFD, bytes + offset, requestData.length - offset, 0);
        XCTAssertGreaterThan(written, 0);
        if (written <= 0) {
            break;
        }
        offset += (NSUInteger)written;
    }
    NSString *response = [self readSingleHTTPResponseFromSocket:socketFD];
    close(socketFD);
    return response;
}

- (void)sendString:(NSString *)string toSocket:(int)socketFD {
    NSData *data = [string dataUsingEncoding:NSASCIIStringEncoding];
    const uint8_t *bytes = data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t written = send(socketFD, bytes + offset, data.length - offset, 0);
        XCTAssertGreaterThan(written, 0);
        if (written <= 0) {
            break;
        }
        offset += (NSUInteger)written;
    }
}

- (int)openConnectedSocketWithReceiveTimeout:(NSTimeInterval)timeoutInterval {
    int socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    XCTAssertGreaterThanOrEqual(socketFD, 0);

    struct timeval timeout = {
        .tv_sec = (time_t)timeoutInterval,
        .tv_usec = (suseconds_t)((timeoutInterval - floor(timeoutInterval)) * 1000000.0)
    };
    setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)self.server.port);
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    XCTAssertEqual(connect(socketFD, (struct sockaddr *)&address, sizeof(address)), 0);
    return socketFD;
}

- (NSString *)readSingleHTTPResponseFromSocket:(int)socketFD {
    NSMutableData *responseData = [NSMutableData data];
    NSData *headerTerminator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    uint8_t buffer[4096];
    NSInteger contentLength = -1;
    NSUInteger bodyOffset = 0;

    while (YES) {
        ssize_t count = recv(socketFD, buffer, sizeof(buffer), 0);
        if (count <= 0) {
            break;
        }
        [responseData appendBytes:buffer length:(NSUInteger)count];

        NSRange headerEnd = [responseData rangeOfData:headerTerminator
                                              options:0
                                                range:NSMakeRange(0, responseData.length)];
        if (headerEnd.location == NSNotFound) {
            continue;
        }

        bodyOffset = NSMaxRange(headerEnd);
        NSString *response = [[NSString alloc] initWithData:responseData
                                                   encoding:NSASCIIStringEncoding] ?: @"";
        contentLength = [self contentLengthFromResponse:response];
        if (contentLength >= 0 &&
            responseData.length >= bodyOffset + (NSUInteger)contentLength) {
            break;
        }
    }

    return [[NSString alloc] initWithData:responseData encoding:NSASCIIStringEncoding] ?: @"";
}

- (NSString *)responseForSocketAndClose:(int)socketFD {
    NSMutableData *responseData = [NSMutableData data];
    uint8_t buffer[4096];
    while (YES) {
        ssize_t count = recv(socketFD, buffer, sizeof(buffer), 0);
        if (count <= 0) {
            break;
        }
        [responseData appendBytes:buffer length:(NSUInteger)count];
    }
    close(socketFD);
    return [[NSString alloc] initWithData:responseData encoding:NSASCIIStringEncoding] ?: @"";
}

- (NSInteger)contentLengthFromResponse:(NSString *)response {
    NSArray<NSString *> *lines = [response componentsSeparatedByString:@"\r\n"];
    for (NSString *line in lines) {
        NSRange separator = [line rangeOfString:@":"];
        if (separator.location == NSNotFound) {
            continue;
        }
        NSString *name = [line substringToIndex:separator.location];
        if ([name caseInsensitiveCompare:@"Content-Length"] != NSOrderedSame) {
            continue;
        }
        NSString *value = [[line substringFromIndex:NSMaxRange(separator)]
                           stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceCharacterSet]];
        return value.integerValue;
    }
    return -1;
}

- (NSInteger)statusCodeFromPossiblyEmptyResponse:(NSString *)response {
    if (response.length == 0) {
        return 0;
    }
    return [self statusCodeFromResponse:response];
}

- (BOOL)isRejectedResponse:(NSString *)response {
    NSInteger status = [self statusCodeFromPossiblyEmptyResponse:response];
    switch (status) {
        case 0:   // The transport may close without a response for unparseable input.
        case 400:
        case 403:
        case 405:
        case 408:
        case 413:
        case 414:
        case 417:
        case 431:
        case 501:
        case 503:
        case 505:
            return YES;
        default:
            return NO;
    }
}

- (NSInteger)statusCodeFromResponse:(NSString *)response {
    NSArray<NSString *> *parts = [response componentsSeparatedByString:@" "];
    XCTAssertGreaterThanOrEqual(parts.count, (NSUInteger)2, @"Response was: %@", response);
    return parts.count >= 2 ? parts[1].integerValue : 0;
}

@end
