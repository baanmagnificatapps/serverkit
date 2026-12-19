#import <Foundation/Foundation.h>
#import <ServerKitHTTP/ServerKitHTTP.h>
#include <signal.h>

static volatile sig_atomic_t SmokeStopping = 0;
static void SmokeStop(int signalNumber) {
    (void)signalNumber;
    SmokeStopping = 1;
}

@interface SmokeDelegate : NSObject <SKHTTPServerDelegate>
@end
@implementation SmokeDelegate
- (void)HTTPServer:(id<SKHTTPServer>)server didReceiveRequest:(SKHTTPRequest *)request completion:(SKHTTPResponseCompletion)completion {
    if ([request.target isEqualToString:@"/delayed"]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            completion([SKHTTPResponse text:@"delayed" statusCode:200]);
        });
        return;
    }
    if ([request.target isEqualToString:@"/bodyless"]) {
        completion([[SKHTTPResponse alloc] initWithStatusCode:204 headers:@{} body:[@"must-not-send" dataUsingEncoding:NSUTF8StringEncoding]]);
        return;
    }
    completion([[SKHTTPResponse alloc] initWithStatusCode:200
                                                  headers:@{@"Content-Type": @"text/plain", @"X-Raw-Target": request.target}
                                                     body:[request.target dataUsingEncoding:NSUTF8StringEncoding]]);
}
- (void)HTTPServer:(id<SKHTTPServer>)server didReceiveWebSocketUpgrade:(SKHTTPRequest *)request completion:(SKWebSocketUpgradeCompletion)completion {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        completion([request.target isEqualToString:@"/socket"], nil, nil);
    });
}
- (void)HTTPServer:(id<SKHTTPServer>)server webSocket:(SKWebSocket *)webSocket didReceiveMessage:(SKWebSocketMessage *)message completion:(SKWebSocketMessageCompletion)completion {
    SKWebSocketSendCompletion sent = ^(__unused SKWebSocketSendResult result) { completion(); };
    if (message.type == SKWebSocketMessageTypeText) [webSocket sendText:message.text ?: @"" completion:sent];
    else [webSocket sendData:message.data completion:sent];
}
@end

int main(void) {
    @autoreleasepool {
        signal(SIGTERM, SmokeStop);
        signal(SIGINT, SmokeStop);
        SmokeDelegate *delegate = [[SmokeDelegate alloc] init];
        SKHTTPServerConfiguration *configuration = [SKHTTPServerConfiguration defaultConfiguration];
        configuration.enableKeepAlive = YES;
        id<SKHTTPServer> server = [[[SKDefaultHTTPServerFactory alloc] init]
            serverWithConfiguration:configuration delegate:delegate];
        NSError *error = nil;
        if (![server startOnPort:0 error:&error]) {
            fprintf(stderr, "%s\n", error.localizedDescription.UTF8String);
            return 1;
        }
        printf("%lu\n", (unsigned long)server.port);
        fflush(stdout);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
        while (!SmokeStopping && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        [server stop];
    }
    return 0;
}
