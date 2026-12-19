#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

@interface SKHTTPClientTests : XCTestCase
@end

@implementation SKHTTPClientTests

static NSUInteger SKFreeLoopbackPort(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    bind(fd, (struct sockaddr *)&address, sizeof(address));
    socklen_t length = sizeof(address);
    getsockname(fd, (struct sockaddr *)&address, &length);
    close(fd);
    return ntohs(address.sin_port);
}

- (SKApplication *)startApplicationOnPort:(NSUInteger)port {
    SKApplication *app = [SKApplication application];
    app.logRequests = NO;
    [app post:@"/echo" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
        NSString *body = [[NSString alloc] initWithData:request.body encoding:NSUTF8StringEncoding];
        finish([SKResponse responseWithStatus:201
                                         body:[body dataUsingEncoding:NSUTF8StringEncoding]
                                  contentType:@"text/plain; charset=utf-8"
                                      headers:@{ @"X-Seen-Token": [request headerValueForName:@"X-Token"] }]);
    }];
    [app get:@"/missing" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
        (void)request;
        finish([SKResponse json:@{ @"error": @"nope" } status:404]);
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [app listenOnPort:port]; });
    for (int attempt = 0; attempt < 200 && !app.isRunning; ++attempt) usleep(10000);
    return app;
}

- (void)testPostsBodyAndHeadersAndReadsResponse {
    NSUInteger port = SKFreeLoopbackPort();
    SKApplication *app = [self startApplicationOnPort:port];
    SKHTTPClient *client = [[SKHTTPClient alloc] init];
    NSError *error = nil;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%lu/echo", (unsigned long)port]];
    SKHTTPClientResponse *response =
        [client sendRequestWithMethod:@"POST" URL:url
                              headers:@{ @"X-Token": @"abc", @"Content-Type": @"text/plain" }
                                 body:[@"hello" dataUsingEncoding:NSUTF8StringEncoding] error:&error];
    XCTAssertNil(error);
    XCTAssertEqual(response.statusCode, 201);
    XCTAssertEqualObjects(response.bodyString, @"hello");
    XCTAssertEqualObjects(response.headers[@"x-seen-token"], @"abc");
    XCTAssertEqualObjects(response.headers[@"content-type"], @"text/plain; charset=utf-8");

    response = [client sendRequestWithMethod:@"GET"
                                         URL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%lu/missing", (unsigned long)port]]
                                     headers:nil body:nil error:&error];
    XCTAssertEqual(response.statusCode, 404);
    XCTAssertTrue([response.bodyString containsString:@"nope"]);
    [app stop];
}

- (void)testRejectsUnsafeRequests {
    SKHTTPClient *client = [[SKHTTPClient alloc] init];
    NSError *error = nil;
    XCTAssertNil([client sendRequestWithMethod:@"GET" URL:[NSURL URLWithString:@"file:///etc/passwd"]
                                       headers:nil body:nil error:&error]);
    XCTAssertEqual(error.code, SKHTTPClientErrorInvalidRequest);
    error = nil;
    XCTAssertNil([client sendRequestWithMethod:@"GET" URL:[NSURL URLWithString:@"http://127.0.0.1:1/"]
                                       headers:@{ @"X-Bad": @"a\r\nInjected: 1" } body:nil error:&error]);
    XCTAssertEqual(error.code, SKHTTPClientErrorInvalidRequest);
}

- (void)testReportsConnectionFailure {
    SKHTTPClient *client = [[SKHTTPClient alloc] init];
    client.connectTimeout = 2;
    NSError *error = nil;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%lu/", (unsigned long)SKFreeLoopbackPort()]];
    XCTAssertNil([client sendRequestWithMethod:@"GET" URL:url headers:nil body:nil error:&error]);
    XCTAssertEqual(error.code, SKHTTPClientErrorTransferFailed);
}

- (void)testLimitsResponseSize {
    NSUInteger port = SKFreeLoopbackPort();
    SKApplication *app = [self startApplicationOnPort:port];
    SKHTTPClient *client = [[SKHTTPClient alloc] init];
    client.maximumResponseBytes = 3;
    NSError *error = nil;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%lu/echo", (unsigned long)port]];
    XCTAssertNil([client sendRequestWithMethod:@"POST" URL:url headers:nil
                                          body:[@"too long" dataUsingEncoding:NSUTF8StringEncoding] error:&error]);
    XCTAssertEqual(error.code, SKHTTPClientErrorResponseTooLarge);
    [app stop];
}

@end
