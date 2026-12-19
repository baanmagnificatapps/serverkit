// WebSocket echo server for conformance testing (Autobahn and
// Tests/Fixtures/websocket-conformance.py).
//
//   websocket-echo-server [PORT] [BIND_ADDRESS]
//
// Accepts every upgrade and echoes each message with its original type. Limits
// are raised to the sizes the Autobahn performance cases use (16 MiB messages;
// cases 9.3.1 and 9.4.1 send 65,537 frames). Prints the bound port, then runs until SIGTERM or SIGINT.

#import <Foundation/Foundation.h>
#import <ServerKitHTTP/ServerKitHTTP.h>

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>

// Test-only: send the received UTF-8 bytes unchanged instead of decoding to
// NSString and re-encoding, so conformance tools compare exact payloads.
@interface SKWebSocket (EchoServerPrivate)
- (void)enqueueType:(SKWebSocketMessageType)type
               data:(NSData *)data
         completion:(SKWebSocketSendCompletion)completion;
@end

static volatile sig_atomic_t EchoStopping = 0;
static void EchoStop(int signalNumber) {
    (void)signalNumber;
    EchoStopping = 1;
}

@interface EchoDelegate : NSObject <SKHTTPServerDelegate>
@end

@implementation EchoDelegate

- (void)HTTPServer:(id<SKHTTPServer>)server
 didReceiveRequest:(SKHTTPRequest *)request
        completion:(SKHTTPResponseCompletion)completion {
    completion([SKHTTPResponse text:@"ServerKitHTTP WebSocket echo server" statusCode:200]);
}

- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveWebSocketUpgrade:(SKHTTPRequest *)request
        completion:(SKWebSocketUpgradeCompletion)completion {
    completion(YES, nil, nil);
}

- (void)HTTPServer:(id<SKHTTPServer>)server
         webSocket:(SKWebSocket *)webSocket
 didReceiveMessage:(SKWebSocketMessage *)message
        completion:(SKWebSocketMessageCompletion)completion {
    [webSocket enqueueType:message.type data:message.data completion:^(SKWebSocketSendResult result) {
        if (result == SKWebSocketSendResultBackpressure) {
            fprintf(stderr, "echo: send backpressure (%lu bytes)\n", (unsigned long)message.data.length);
        }
        completion();
    }];
}

@end

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGTERM, EchoStop);
        signal(SIGINT, EchoStop);
        NSUInteger port = argc > 1 ? (NSUInteger)strtoul(argv[1], NULL, 10) : 9001;
        NSString *bind = argc > 2 ? @(argv[2]) : @"127.0.0.1";

        SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
        configuration.bindAddress = bind;
        configuration.logOperationalEvents = NO;
        configuration.maxConcurrentConnections = 64;
        configuration.maxWebSocketMessageBytes = 16 * 1024 * 1024 + 4096;
        configuration.maxWebSocketFragmentsPerMessage = 131072;
        configuration.maxWebSocketQueuedMessagesPerConnection = 1024;
        configuration.maxWebSocketQueuedBytesPerConnection = 64 * 1024 * 1024;
        configuration.maxAggregateWebSocketIncomingBytes = 64 * 1024 * 1024;
        configuration.maxAggregateWebSocketOutgoingBytes = 64 * 1024 * 1024;
        configuration.webSocketMessageTimeout = 60;
        configuration.writeTimeout = 60;

        EchoDelegate *delegate = [[EchoDelegate alloc] init];
        id<SKHTTPServer> server = [[[SKDefaultHTTPServerFactory alloc] init]
            serverWithConfiguration:configuration delegate:delegate];
        NSError *error = nil;
        if (![server startOnPort:port error:&error]) {
            fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        printf("%lu\n", (unsigned long)server.port);
        fflush(stdout);
        while (!EchoStopping) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        }
        [server stop];
    }
    return 0;
}
