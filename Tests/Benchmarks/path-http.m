#import <ServerKit/ServerKit.h>

int main(void) {
    @autoreleasepool {
        SKApplication *app = [SKApplication application];
        SKConfiguration *configuration = app.configuration;
        [configuration applyProductionDefaults];
        // Match the earlier Hetzner runs at up to 200 clients.
        configuration.maxConcurrentRequests = 256;
        configuration.maxConcurrentConnections = 512;
        configuration.bindAddress = @"127.0.0.1";
        configuration.allowedHosts = [NSSet setWithArray:@[@"localhost", @"127.0.0.1"]];
        configuration.logRequests = NO;
        configuration.logJobs = NO;
        configuration.logOperationalEvents = NO;
        NSData *hello = [@"Hello, World!" dataUsingEncoding:NSUTF8StringEncoding];
        [app get:@"/" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse responseWithStatus:200 body:hello contentType:@"text/plain; charset=utf-8"]);
        }];
        [app get:@"/json" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse json:@{@"message": @"Hello, World!"}]);
        }];
        [app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse json:@{@"hello": request.pathParameters[@"name"] ?: @""}]);
        }];
        [app get:@"/fixed/bench" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse json:@{@"hello": @"bench"}]);
        }];
        [app listenOnPort:(NSUInteger)[NSProcessInfo.processInfo.environment[@"BENCH_PORT"] integerValue]];
    }
}
