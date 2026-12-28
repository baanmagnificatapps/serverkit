// Synthetic data only. Never bind the diagnostic routes to a public interface.
#import <ServerKit/ServerKit.h>
#import <ServerKitMCP/ServerKitMCP.h>
#import <MCPKit/MCPKit.h>

@interface TestIdentity : NSObject <SKMiddleware>
@end

@implementation TestIdentity
- (void)interceptRequest:(SKRequest *)request nextAsync:(SKAsyncNext)next completion:(SKRouteCompletion)done {
    if (![request.bearerToken isEqual:request.pathParameters[@"id"]]) {
        done(SKResponse.unauthorized);
        return;
    }
    next(request, done);
}
@end

@interface TestUpload : NSObject <SKUploadReceiver>
@property(nonatomic, strong) NSMutableData *bytes;
@end

@implementation TestUpload
- (void)receiveData:(NSData *)data completion:(SKUploadChunkCompletion)done {
    [self.bytes appendData:data];
    done(nil);
}
- (void)finishWithCompletion:(SKUploadFinishCompletion)done {
    done([SKResponse responseWithStatus:201 body:self.bytes contentType:@"application/octet-stream"]);
}
- (void)cancelWithError:(NSError *)error { self.bytes = nil; }
@end

static SKResponse *snapshot(SKRequest *r) {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    for (NSString *key in r.headers) headers[key.lowercaseString] = r.headers[key];
    NSDictionary *fields = @{@"method": r.method, @"id": r.pathParameters[@"id"],
        @"query": r.queryParameters, @"headers": headers, @"cookies": r.cookies,
        @"token": r.bearerToken ?: @"", @"json": r.json ?: @{}, @"bytes": @(r.body.length),
        @"host": r.host, @"scheme": r.scheme, @"client": r.clientAddress};
    SKResponse *json = [SKResponse json:fields];
    if (!r.bearerToken) return json;
    SKResponse *response = [SKResponse responseWithStatus:200 body:json.body contentType:json.contentType
                                                headers:@{@"X-Owner": r.bearerToken}];
    return [response responseBySettingCookie:[SKCookie cookieWithName:@"owner" value:r.bearerToken]];
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        SKApplication *app = [SKApplication application];
        SKConfiguration *c = app.configuration;
        [c applyProductionDefaults];
        c.bindAddress = @"127.0.0.1";
        c.allowedHosts = [NSSet setWithArray:@[@"localhost", @"127.0.0.1", @"first.test", @"next.test"]];
        c.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
        c.logRequests = NO;
        c.logJobs = NO;
        c.maxRequestBodyBytes = 65536;
        c.maxConcurrentRequests = 256;
        c.maxConcurrentStreamingUploads = 256;
        c.maxPendingJobs = 256;
        c.maxConcurrentConnections = 320;
        c.maxKeepAliveRequests = 100;
        if (argc > 1 && !strcmp(argv[1], "limits")) {
            c.maxConcurrentConnections = 8;
            c.maxConcurrentRequests = 2;
            c.requestHeaderTimeout = 1;
            c.requestBodyTimeout = 1;
            c.requestTimeout = 2;
        }
        // Hold the second event until another request confirms the first arrived.
        NSObject *gate = [NSObject new];
        __block SKHTTPChunkCompletion pending = nil;
        __block NSString *outcome = @"pending";
        [app get:@"/events/:mode" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            NSString *mode = r.params[@"mode"];
            @synchronized (gate) { outcome = @"pending"; }
            __block NSUInteger index = 0;
            SKResponse *stream = [SKResponse eventStreamWithNextChunk:^(SKHTTPChunkCompletion send) {
                if ([mode isEqual:@"stall"]) return;
                if ([mode isEqual:@"large"]) {
                    send([NSMutableData dataWithLength:1024 * 1024 + 1], nil);
                    return;
                }
                if (index++ == 0) {
                    send([SKResponse eventWithData:@"a\r\nb\rc" name:@"step" identifier:@"1"], nil);
                    send(nil, nil); // Duplicate completion must not end the response.
                } else if (index == 2) {
                    @synchronized (gate) { pending = [send copy]; }
                } else send(nil, nil);
            } onClose:^(BOOL finished) {
                @synchronized (gate) { outcome = finished ? @"finished" : @"aborted"; }
            }];
            done([stream responseBySettingCookie:[SKCookie cookieWithName:@"events" value:@"yes"]]);
        }];
        [app get:@"/advance" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            @synchronized (gate) {
                if (pending) {
                    pending([SKResponse eventWithData:@"end" name:nil identifier:nil], nil);
                    pending = nil;
                    done([SKResponse text:@"sent"]);
                } else done([SKResponse text:outcome]);
            }
        }];
        [app get:@"/" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            done([SKResponse text:@"Hello, World!"]);
        }];
        [app post:@"/private/:id" middleware:@[[TestIdentity new]] asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool { done(snapshot(r)); }
            });
        }];
        [app get:@"/guest/:id" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            done(snapshot(r));
        }];
        [app post:@"/upload" streamHandler:^(SKRequest *r, SKStreamingRouteAdmissionCompletion admit) {
            TestUpload *receiver = [TestUpload new];
            receiver.bytes = [NSMutableData data];
            admit(nil, receiver, 65536);
        }];
        NSMutableData *key = [NSMutableData dataWithLength:32];
        arc4random_buf(key.mutableBytes, key.length);
        SKCookieSessionMiddleware *sessions = [[SKCookieSessionMiddleware alloc] initWithSecret:key];
        [app post:@"/login/:id" middleware:@[[TestIdentity new], sessions] asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            r.session[@"owner"] = r.bearerToken;
            done([SKResponse text:r.bearerToken]);
        }];
        [app get:@"/me" middleware:@[sessions] asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            done([SKResponse text:r.session[@"owner"] ?: @"anonymous"]);
        }];
        [app get:@"/twice/:id" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            done([SKResponse text:r.pathParameters[@"id"]]);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool { done([SKResponse text:@"stale-completion" status:409]); }
            });
        }];
        [app get:@"/wait/:id" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            int ms = [r.pathParameters[@"id"] isEqual:@"timeout"] ? 2400 : 250;
            fprintf(stderr, "admitted\n");
            fflush(stderr);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool { done([SKResponse text:r.pathParameters[@"id"]]); }
            });
        }];
        [app get:@"/error" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            [NSException raise:@"FixtureError" format:@"private-error"];
        }];
        [app get:@"/large" asyncHandler:^(SKRequest *r, SKRouteCompletion done) {
            done([SKResponse responseWithStatus:200 body:[NSMutableData dataWithLength:4194304]
                                   contentType:@"application/octet-stream"]);
        }];
        __weak SKApplication *weakApp = app;
        SKAsyncRouteHandler job = ^(SKRequest *r, SKRouteCompletion done) {
            if (![weakApp.jobs enqueue:^{ done([SKResponse text:r.pathParameters[@"id"]]); }])
                done([SKResponse text:@"busy" status:503]);
        };
        [app get:@"/job/:id" asyncHandler:job];
        MCPServer *server = [[MCPServer alloc] initWithName:@"reliability" version:@"1"];
        MCPTool *tool = [[MCPTool alloc] initWithName:@"principal" description:@"Returns a synthetic identity."
            inputSchema:@{@"type": @"object", @"additionalProperties": @NO}
            handler:^(NSDictionary *arguments, MCPRequestContext *context, MCPToolCompletion done) {
                done([MCPToolResult text:context.userInfo[@"principal"] ?: @"anonymous"], nil);
            }];
        if (![server registerTool:tool error:NULL]) return 1;
        SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc] initWithServer:server];
        adapter.contextProvider = ^NSDictionary *(SKRequest *request) {
            return request.bearerToken ? @{@"principal": request.bearerToken} : @{};
        };
        [app registerRoutesFromBuilder:adapter];
        NSString *fixture = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (![NSFileManager.defaultManager createDirectoryAtPath:fixture withIntermediateDirectories:NO
                                                    attributes:@{NSFilePosixPermissions: @0700} error:NULL]) return 1;
        NSString *file = [fixture stringByAppendingPathComponent:@"hello.txt"];
        if (![@"fixture" writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return 1;
        [app serveStaticFilesFromDirectory:fixture atPathPrefix:@"/static"];
        [app listenOnPort:0];
        [NSFileManager.defaultManager removeItemAtPath:fixture error:NULL];
    }
    return 0;
}
