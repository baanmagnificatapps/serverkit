#import <XCTest/XCTest.h>
#import <ServerKitHTTP/ServerKitHTTP.h>
#ifdef __APPLE__
#import <CommonCrypto/CommonDigest.h>
#else
#include <openssl/sha.h>
#endif

#include <arpa/inet.h>
#include <math.h>
#include <sys/socket.h>
#include <unistd.h>

// Black-box RFC 6455 tests for the default transport, driven over raw sockets
// so that every byte on the wire is under test control.

@interface SKWebSocketTransportTests : XCTestCase <SKHTTPServerDelegate>
@property (nonatomic, strong) id<SKHTTPServer> server;
@property (atomic, assign) BOOL acceptUpgrades;
@property (atomic, copy) NSString *chosenSubprotocol;
@property (atomic, assign) NSTimeInterval upgradeDecisionDelay;
@property (atomic, assign) NSUInteger openCount;
@property (atomic, assign) NSUInteger upgradeCancelCount;
@property (atomic, assign) NSUInteger closeCount;
@property (atomic, assign) NSUInteger lastCloseCode;
@property (atomic, assign) NSUInteger messageCount;
@property (atomic, assign) NSUInteger plainRequestCount;
@end

@implementation SKWebSocketTransportTests

- (void)setUp {
    [super setUp];
    self.acceptUpgrades = YES;
    self.chosenSubprotocol = nil;
    self.upgradeDecisionDelay = 0;
}

- (void)tearDown {
    [self.server stop];
    self.server = nil;
    [super tearDown];
}

#pragma mark - Delegate

- (void)HTTPServer:(id<SKHTTPServer>)server
 didReceiveRequest:(SKHTTPRequest *)request
        completion:(SKHTTPResponseCompletion)completion {
    self.plainRequestCount += 1;
    completion([SKHTTPResponse text:@"plain" statusCode:200]);
}

- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveWebSocketUpgrade:(SKHTTPRequest *)request
        completion:(SKWebSocketUpgradeCompletion)completion {
    BOOL accept = self.acceptUpgrades && [request.target hasPrefix:@"/socket"];
    NSString *subprotocol = self.chosenSubprotocol;
    NSTimeInterval delay = self.upgradeDecisionDelay;
    void (^decide)(void) = ^{
        completion(accept, accept ? subprotocol : nil, nil);
    };
    if (delay > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), decide);
    } else {
        decide();
    }
}

- (void)HTTPServer:(id<SKHTTPServer>)server webSocketDidOpen:(SKWebSocket *)webSocket request:(SKHTTPRequest *)request {
    self.openCount += 1;
}

- (void)HTTPServer:(id<SKHTTPServer>)server webSocketUpgradeDidCancelForRequest:(SKHTTPRequest *)request {
    self.upgradeCancelCount += 1;
}

- (void)HTTPServer:(id<SKHTTPServer>)server
         webSocket:(SKWebSocket *)webSocket
 didReceiveMessage:(SKWebSocketMessage *)message
        completion:(SKWebSocketMessageCompletion)completion {
    self.messageCount += 1;
    SKWebSocketSendCompletion sent = ^(__unused SKWebSocketSendResult result) { completion(); };
    if (message.type == SKWebSocketMessageTypeText && [message.text isEqualToString:@"close-please"]) {
        [webSocket closeWithCode:4001 reason:@"requested"];
        completion();
    } else if (message.type == SKWebSocketMessageTypeText) {
        [webSocket sendText:message.text ?: @"" completion:sent];
    } else {
        [webSocket sendData:message.data completion:sent];
    }
}

- (void)HTTPServer:(id<SKHTTPServer>)server
 webSocketDidClose:(SKWebSocket *)webSocket
              code:(NSUInteger)code
            reason:(NSString *)reason {
    self.lastCloseCode = code;
    self.closeCount += 1;
}

#pragma mark - Helpers

- (void)startServerWithConfiguration:(SKHTTPServerConfiguration *)configuration {
    configuration.logOperationalEvents = NO;
    self.server = [[[SKDefaultHTTPServerFactory alloc] init] serverWithConfiguration:configuration delegate:self];
    NSError *error = nil;
    XCTAssertTrue([self.server startOnPort:0 error:&error], @"%@", error);
}

- (int)connectedSocket {
    int socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    struct timeval timeout = { .tv_sec = 2, .tv_usec = 0 };
    setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)self.server.port);
    inet_pton(AF_INET, "127.0.0.1", &address.sin_addr);
    XCTAssertEqual(connect(socketFD, (struct sockaddr *)&address, sizeof(address)), 0);
    return socketFD;
}

- (void)send:(NSData *)data to:(int)socketFD {
    const uint8_t *bytes = data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t written = send(socketFD, bytes + offset, data.length - offset, 0);
        if (written <= 0) break;
        offset += (NSUInteger)written;
    }
}

- (NSString *)expectedAcceptForKey:(NSString *)key {
    NSString *input = [key stringByAppendingString:@"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"];
    NSData *data = [input dataUsingEncoding:NSASCIIStringEncoding];
#ifdef __APPLE__
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
#else
    uint8_t digest[SHA_DIGEST_LENGTH];
    SHA1(data.bytes, data.length, digest);
#endif
    return [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
}

/// Sends an opening handshake and returns the response head (through CRLFCRLF).
- (NSString *)handshakeOnSocket:(int)socketFD
                           path:(NSString *)path
                    extraHeader:(NSString *)extraHeader
                       trailing:(NSData *)trailing
                            key:(NSString **)keyOut {
    uint8_t nonce[16];
    arc4random_buf(nonce, sizeof(nonce));
    NSString *key = [[NSData dataWithBytes:nonce length:sizeof(nonce)] base64EncodedStringWithOptions:0];
    if (keyOut) *keyOut = key;
    NSMutableData *request = [[[NSString stringWithFormat:
        @"GET %@ HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        @"Sec-WebSocket-Key: %@\r\nSec-WebSocket-Version: 13\r\n%@\r\n",
        path, key, extraHeader ?: @""] dataUsingEncoding:NSASCIIStringEncoding] mutableCopy];
    if (trailing) [request appendData:trailing];
    [self send:request to:socketFD];
    NSMutableData *head = [NSMutableData data];
    NSData *terminator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    while ([head rangeOfData:terminator options:0 range:NSMakeRange(0, head.length)].location == NSNotFound) {
        uint8_t byte;
        ssize_t count = recv(socketFD, &byte, 1, 0);
        if (count <= 0) break;
        [head appendBytes:&byte length:1];
    }
    return [[NSString alloc] initWithData:head encoding:NSASCIIStringEncoding] ?: @"";
}

- (int)openWebSocket {
    int socketFD = [self connectedSocket];
    NSString *key = nil;
    NSString *head = [self handshakeOnSocket:socketFD path:@"/socket" extraHeader:nil trailing:nil key:&key];
    XCTAssertTrue([head hasPrefix:@"HTTP/1.1 101 "], @"%@", head);
    NSString *acceptLine = [NSString stringWithFormat:@"Sec-WebSocket-Accept: %@\r\n", [self expectedAcceptForKey:key]];
    XCTAssertTrue([head containsString:acceptLine], @"%@", head);
    return socketFD;
}

- (NSData *)frameWithOpcode:(uint8_t)opcode payload:(NSData *)payload fin:(BOOL)fin masked:(BOOL)masked {
    NSMutableData *frame = [NSMutableData data];
    uint8_t first = (uint8_t)((fin ? 0x80 : 0) | opcode);
    [frame appendBytes:&first length:1];
    uint8_t maskBit = masked ? 0x80 : 0;
    if (payload.length < 126) {
        uint8_t second = (uint8_t)(maskBit | payload.length);
        [frame appendBytes:&second length:1];
    } else if (payload.length <= 0xFFFF) {
        uint8_t extended[3] = { (uint8_t)(maskBit | 126), (uint8_t)(payload.length >> 8), (uint8_t)payload.length };
        [frame appendBytes:extended length:3];
    } else {
        uint8_t second = maskBit | 127;
        [frame appendBytes:&second length:1];
        for (int shift = 56; shift >= 0; shift -= 8) {
            uint8_t byte = (uint8_t)((uint64_t)payload.length >> shift);
            [frame appendBytes:&byte length:1];
        }
    }
    uint8_t mask[4];
    arc4random_buf(mask, sizeof(mask));
    if (masked) [frame appendBytes:mask length:4];
    const uint8_t *bytes = payload.bytes;
    for (NSUInteger index = 0; index < payload.length; index++) {
        uint8_t byte = masked ? (uint8_t)(bytes[index] ^ mask[index % 4]) : bytes[index];
        [frame appendBytes:&byte length:1];
    }
    return frame;
}

- (BOOL)receiveExactly:(NSUInteger)length into:(NSMutableData *)buffer socket:(int)socketFD {
    while (buffer.length < length) {
        uint8_t chunk[4096];
        ssize_t count = recv(socketFD, chunk, MIN(sizeof(chunk), length - buffer.length), 0);
        if (count <= 0) return NO;
        [buffer appendBytes:chunk length:(NSUInteger)count];
    }
    return YES;
}

/// Reads one unmasked server frame; returns NO on EOF.
- (BOOL)readFrameFromSocket:(int)socketFD opcode:(uint8_t *)opcode fin:(BOOL *)fin payload:(NSData **)payload {
    NSMutableData *header = [NSMutableData data];
    if (![self receiveExactly:2 into:header socket:socketFD]) return NO;
    const uint8_t *bytes = header.bytes;
    *opcode = bytes[0] & 0x0F;
    if (fin) *fin = (bytes[0] & 0x80) != 0;
    XCTAssertEqual(bytes[1] & 0x80, 0, @"Server frames must not be masked");
    uint64_t length = bytes[1] & 0x7F;
    if (length == 126 || length == 127) {
        NSUInteger extra = length == 126 ? 2 : 8;
        NSMutableData *extended = [NSMutableData data];
        if (![self receiveExactly:extra into:extended socket:socketFD]) return NO;
        length = 0;
        for (NSUInteger index = 0; index < extra; index++)
            length = (length << 8) | ((const uint8_t *)extended.bytes)[index];
    }
    NSMutableData *body = [NSMutableData data];
    if (![self receiveExactly:(NSUInteger)length into:body socket:socketFD]) return NO;
    *payload = body;
    return YES;
}

- (NSUInteger)closeCodeFromPayload:(NSData *)payload {
    if (payload.length < 2) return 1005;
    const uint8_t *bytes = payload.bytes;
    return ((NSUInteger)bytes[0] << 8) | bytes[1];
}

- (void)waitUntil:(BOOL (^)(void))condition {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!condition() && deadline.timeIntervalSinceNow > 0) [NSThread sleepForTimeInterval:0.005];
}

- (NSData *)utf8:(NSString *)string {
    return [string dataUsingEncoding:NSUTF8StringEncoding];
}

#pragma mark - Tests

- (void)testHandshakeEchoesFragmentedTextAndReportsPeerClose {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    int socketFD = [self openWebSocket];
    [self waitUntil:^BOOL { return self.openCount == 1; }];
    XCTAssertEqual(self.openCount, (NSUInteger)1);

    [self send:[self frameWithOpcode:0x1 payload:[self utf8:@"hel"] fin:NO masked:YES] to:socketFD];
    [self send:[self frameWithOpcode:0x9 payload:[self utf8:@"mid"] fin:YES masked:YES] to:socketFD];
    [self send:[self frameWithOpcode:0x0 payload:[self utf8:@"lo"] fin:YES masked:YES] to:socketFD];

    NSMutableDictionary<NSNumber *, NSData *> *frames = [NSMutableDictionary dictionary];
    for (NSUInteger index = 0; index < 2; index++) {
        uint8_t opcode = 0;
        NSData *payload = nil;
        XCTAssertTrue([self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload]);
        frames[@((NSInteger)opcode)] = payload;
    }
    XCTAssertEqualObjects(frames[@0xA], [self utf8:@"mid"]);
    XCTAssertEqualObjects(frames[@0x1], [self utf8:@"hello"]);

    uint8_t code[2] = { 0x03, 0xE8 };
    [self send:[self frameWithOpcode:0x8 payload:[NSData dataWithBytes:code length:2] fin:YES masked:YES] to:socketFD];
    uint8_t opcode = 0;
    NSData *payload = nil;
    XCTAssertTrue([self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload]);
    XCTAssertEqual(opcode, 0x8);
    XCTAssertEqual([self closeCodeFromPayload:payload], (NSUInteger)1000);
    uint8_t byte;
    XCTAssertLessThanOrEqual(recv(socketFD, &byte, 1, 0), 0);
    close(socketFD);
    [self waitUntil:^BOOL { return self.closeCount == 1; }];
    XCTAssertEqual(self.lastCloseCode, (NSUInteger)1000);
    XCTAssertEqual(self.plainRequestCount, (NSUInteger)0);
}

- (void)testRejectedUpgradeClosesAndNeverParsesSpeculativeFramesAsHTTP {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    int socketFD = [self connectedSocket];
    NSString *head = [self handshakeOnSocket:socketFD path:@"/denied" extraHeader:nil trailing:nil key:NULL];
    XCTAssertTrue([head hasPrefix:@"HTTP/1.1 403 "], @"%@", head);
    XCTAssertTrue([head.lowercaseString containsString:@"\r\nconnection: close\r\n"], @"%@", head);
    close(socketFD);

    NSData *smuggled = [@"GET /smuggled HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];
    NSMutableData *speculative = [[self frameWithOpcode:0x1 payload:[self utf8:@"early"] fin:YES masked:YES] mutableCopy];
    [speculative appendData:smuggled];
    socketFD = [self connectedSocket];
    head = [self handshakeOnSocket:socketFD path:@"/denied" extraHeader:nil trailing:speculative key:NULL];
    XCTAssertTrue(head.length == 0 || [head hasPrefix:@"HTTP/1.1 403 "], @"%@", head);
    NSMutableData *rest = [NSMutableData data];
    uint8_t buffer[1024];
    ssize_t count;
    while ((count = recv(socketFD, buffer, sizeof(buffer), 0)) > 0) [rest appendBytes:buffer length:(NSUInteger)count];
    close(socketFD);
    XCTAssertEqual(self.plainRequestCount, (NSUInteger)0);
    XCTAssertEqual(self.openCount, (NSUInteger)0);
}

- (void)testProtocolViolationsCloseWithStatus {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSArray<NSArray *> *cases = @[
        @[ [self frameWithOpcode:0x1 payload:[self utf8:@"unmasked"] fin:YES masked:NO], @1002 ],
        @[ [self frameWithOpcode:0x1 payload:[NSData dataWithBytes:"\xff" length:1] fin:YES masked:YES], @1007 ],
        @[ [self frameWithOpcode:0x3 payload:[NSData data] fin:YES masked:YES], @1002 ],
        @[ [self frameWithOpcode:0x0 payload:[self utf8:@"orphan"] fin:YES masked:YES], @1002 ],
        @[ [self frameWithOpcode:0x9 payload:[self utf8:@"x"] fin:NO masked:YES], @1002 ],
        @[ [self frameWithOpcode:0x2 payload:[NSMutableData dataWithLength:70 * 1024] fin:YES masked:YES], @1009 ],
    ];
    for (NSArray *testCase in cases) {
        int socketFD = [self openWebSocket];
        [self send:testCase[0] to:socketFD];
        uint8_t opcode = 0;
        NSData *payload = nil;
        BOOL received = [self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload];
        XCTAssertTrue(received);
        XCTAssertEqual(opcode, 0x8);
        XCTAssertEqual([self closeCodeFromPayload:payload], [testCase[1] unsignedIntegerValue]);
        close(socketFD);
    }
    XCTAssertEqual(self.messageCount, (NSUInteger)0);
}

- (void)testApplicationCloseSendsCodeAndCompletesHandshake {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    int socketFD = [self openWebSocket];
    [self send:[self frameWithOpcode:0x1 payload:[self utf8:@"close-please"] fin:YES masked:YES] to:socketFD];
    uint8_t opcode = 0;
    NSData *payload = nil;
    XCTAssertTrue([self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload]);
    XCTAssertEqual(opcode, 0x8);
    XCTAssertEqual([self closeCodeFromPayload:payload], (NSUInteger)4001);
    uint8_t reply[2] = { 0x0F, 0xA1 };
    [self send:[self frameWithOpcode:0x8 payload:[NSData dataWithBytes:reply length:2] fin:YES masked:YES] to:socketFD];
    uint8_t byte;
    XCTAssertLessThanOrEqual(recv(socketFD, &byte, 1, 0), 0);
    close(socketFD);
    [self waitUntil:^BOOL { return self.closeCount == 1; }];
    XCTAssertEqual(self.lastCloseCode, (NSUInteger)4001);
}

- (void)testSubprotocolMustBeOfferedByClient {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    self.chosenSubprotocol = @"superchat";
    int socketFD = [self connectedSocket];
    NSString *head = [self handshakeOnSocket:socketFD path:@"/socket"
                                 extraHeader:@"Sec-WebSocket-Protocol: chat, superchat\r\n"
                                    trailing:nil key:NULL];
    XCTAssertTrue([head hasPrefix:@"HTTP/1.1 101 "], @"%@", head);
    XCTAssertTrue([head containsString:@"Sec-WebSocket-Protocol: superchat\r\n"], @"%@", head);
    close(socketFD);

    self.chosenSubprotocol = @"unoffered";
    socketFD = [self connectedSocket];
    head = [self handshakeOnSocket:socketFD path:@"/socket"
                       extraHeader:@"Sec-WebSocket-Protocol: chat\r\n"
                          trailing:nil key:NULL];
    XCTAssertTrue([head hasPrefix:@"HTTP/1.1 403 "], @"%@", head);
    close(socketFD);
    [self waitUntil:^BOOL { return self.upgradeCancelCount == 1; }];
    XCTAssertEqual(self.upgradeCancelCount, (NSUInteger)1);
}

- (void)testLateUpgradeAcceptanceIsCancelled {
    SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
    configuration.webSocketUpgradeTimeout = 0.05;
    [self startServerWithConfiguration:configuration];
    self.upgradeDecisionDelay = 0.2;
    int socketFD = [self connectedSocket];
    NSString *head = [self handshakeOnSocket:socketFD path:@"/socket" extraHeader:nil trailing:nil key:NULL];
    XCTAssertTrue([head hasPrefix:@"HTTP/1.1 504 "], @"%@", head);
    close(socketFD);
    [self waitUntil:^BOOL { return self.upgradeCancelCount == 1; }];
    XCTAssertEqual(self.upgradeCancelCount, (NSUInteger)1);
    XCTAssertEqual(self.openCount, (NSUInteger)0);
}

- (void)testInvalidHandshakesAreRejectedBeforeTheApplication {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    NSArray<NSString *> *requests = @[
        @"GET /socket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n",
        @"GET /socket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: short\r\nSec-WebSocket-Version: 13\r\n\r\n",
        @"GET /socket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n",
        @"POST /socket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nContent-Length: 0\r\n\r\n",
        @"GET /socket HTTP/1.0\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n",
    ];
    for (NSString *raw in requests) {
        int socketFD = [self connectedSocket];
        [self send:[raw dataUsingEncoding:NSASCIIStringEncoding] to:socketFD];
        NSMutableData *response = [NSMutableData data];
        uint8_t buffer[1024];
        ssize_t count;
        while ((count = recv(socketFD, buffer, sizeof(buffer), 0)) > 0) [response appendBytes:buffer length:(NSUInteger)count];
        close(socketFD);
        NSString *text = [[NSString alloc] initWithData:response encoding:NSASCIIStringEncoding] ?: @"";
        XCTAssertTrue([text hasPrefix:@"HTTP/1.1 4"], @"%@ -> %@", raw, text);
    }
    int socketFD = [self connectedSocket];
    NSString *raw = @"GET /socket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    @"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n";
    [self send:[raw dataUsingEncoding:NSASCIIStringEncoding] to:socketFD];
    char buffer[1024] = {0};
    ssize_t count = recv(socketFD, buffer, sizeof(buffer) - 1, 0);
    close(socketFD);
    NSString *text = count > 0 ? @(buffer) : @"";
    XCTAssertTrue([text hasPrefix:@"HTTP/1.1 426 "], @"%@", text);
    XCTAssertTrue([text containsString:@"Sec-WebSocket-Version: 13\r\n"], @"%@", text);
    XCTAssertEqual(self.openCount, (NSUInteger)0);
    XCTAssertEqual(self.plainRequestCount, (NSUInteger)0);
}

- (void)testShutdownSendsServiceRestartClose {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    int socketFD = [self openWebSocket];
    [self waitUntil:^BOOL { return self.openCount == 1; }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ [self.server stop]; });
    uint8_t opcode = 0;
    NSData *payload = nil;
    XCTAssertTrue([self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload]);
    XCTAssertEqual(opcode, 0x8);
    XCTAssertEqual([self closeCodeFromPayload:payload], (NSUInteger)1012);
    close(socketFD);
    [self waitUntil:^BOOL { return self.closeCount == 1; }];
    XCTAssertEqual(self.lastCloseCode, (NSUInteger)1012);
}

- (void)testStatisticsCountUpgradedConnectionsAndReleaseBudgets {
    [self startServerWithConfiguration:[SKHTTPServerConfiguration defaultConfiguration]];
    int socketFD = [self openWebSocket];
    [self send:[self frameWithOpcode:0x2 payload:[NSMutableData dataWithLength:4096] fin:YES masked:YES] to:socketFD];
    uint8_t opcode = 0;
    NSData *payload = nil;
    XCTAssertTrue([self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload]);
    XCTAssertEqual(opcode, 0x2);
    XCTAssertEqual(payload.length, (NSUInteger)4096);

    // The client can read the echo before the server returns from send().
    // A later pong on the same serial connection fences that write and its
    // accounting, without giving the connection a chance to close first.
    [self send:[self frameWithOpcode:0x9 payload:NSData.data fin:YES masked:YES] to:socketFD];
    XCTAssertTrue([self readFrameFromSocket:socketFD opcode:&opcode fin:NULL payload:&payload]);
    XCTAssertEqual(opcode, 0xA);

    __block NSDictionary<NSString *, NSNumber *> *statistics = nil;
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    [self.server statisticsWithCompletion:^(NSDictionary<NSString *, NSNumber *> *value) {
        statistics = value;
        dispatch_semaphore_signal(ready);
    }];
    XCTAssertEqual(dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0L);
    XCTAssertEqual(statistics[@"upgraded_connections"].unsignedIntegerValue, (NSUInteger)1);
    XCTAssertEqual(statistics[@"websocket_incoming_bytes"].unsignedIntegerValue, (NSUInteger)0);
    XCTAssertEqual(statistics[@"websocket_outgoing_bytes"].unsignedIntegerValue, (NSUInteger)0);
    close(socketFD);
}

@end
