#import "SKApplication+Testing.h"

#import "SKTestResponse.h"
#import <ServerKitHTTP/ServerKitHTTP.h>
#import "../Platform/SKJSON.h"

// Force this category's archive member into statically linked test executables.
void SKLoadTestingCategory(void) {}

@interface SKApplication (ServerKitTestingSPI)
- (void)sk_performInProcessRequest:(SKHTTPRequest *)request
                        completion:(SKHTTPResponseCompletion)completion;
@end

@interface SKTestResponse (ServerKitTestingPrivate)
- (instancetype)initWithHTTPResponse:(SKHTTPResponse *)response;
@end

@implementation SKApplication (Testing)

- (SKTestResponse *)GET:(NSString *)path {
    return [self GET:path headers:@{}];
}

- (SKTestResponse *)GET:(NSString *)path headers:(NSDictionary<NSString *,NSString *> *)headers {
    return [self requestWithMethod:@"GET" path:path headers:headers body:nil];
}

- (SKTestResponse *)DELETE:(NSString *)path {
    return [self DELETE:path headers:@{}];
}

- (SKTestResponse *)DELETE:(NSString *)path headers:(NSDictionary<NSString *,NSString *> *)headers {
    return [self requestWithMethod:@"DELETE" path:path headers:headers body:nil];
}

- (SKTestResponse *)POST:(NSString *)path JSON:(id)JSONObject {
    return [self requestWithMethod:@"POST" path:path headers:@{ @"Content-Type": @"application/json" }
                              body:[self sk_JSONData:JSONObject]];
}

- (SKTestResponse *)PUT:(NSString *)path JSON:(id)JSONObject {
    return [self requestWithMethod:@"PUT" path:path headers:@{ @"Content-Type": @"application/json" }
                              body:[self sk_JSONData:JSONObject]];
}

- (SKTestResponse *)PATCH:(NSString *)path JSON:(id)JSONObject {
    return [self requestWithMethod:@"PATCH" path:path headers:@{ @"Content-Type": @"application/json" }
                              body:[self sk_JSONData:JSONObject]];
}

- (NSData *)sk_JSONData:(id)JSONObject {
    if (!SKJSONObjectIsValid(JSONObject)) {
        [NSException raise:NSInvalidArgumentException format:@"The test request body is not valid JSON."];
    }
    NSError *error = nil;
    NSData *data = SKJSONDataWithObject(JSONObject, 0, &error);
    if (data == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Could not serialize the test request JSON: %@", error.localizedDescription];
    }
    return data;
}

- (SKTestResponse *)requestWithMethod:(NSString *)method
                                 path:(NSString *)path
                              headers:(NSDictionary<NSString *,NSString *> *)headers
                                 body:(NSData *)body {
    if (method.length == 0 || path.length == 0) {
        [NSException raise:NSInvalidArgumentException format:@"A method and path are required."];
    }
    NSMutableDictionary<NSString *, NSString *> *requestHeaders = [headers mutableCopy] ?: [NSMutableDictionary dictionary];
    BOOL hasHost = NO;
    for (NSString *name in requestHeaders) {
        if ([name caseInsensitiveCompare:@"Host"] == NSOrderedSame) { hasHost = YES; break; }
    }
    if (!hasHost) requestHeaders[@"Host"] = @"localhost";

    SKHTTPRequest *request = [[SKHTTPRequest alloc] initWithMethod:method.uppercaseString
                                                               target:path
                                                              headers:requestHeaders
                                                                 body:body ?: [NSData data]
                                                     HTTPMajorVersion:1
                                                     HTTPMinorVersion:1
                                                        remoteAddress:@"127.0.0.1"];
    NSCondition *condition = [[NSCondition alloc] init];
    __block SKHTTPResponse *HTTPResponse = nil;
    [self sk_performInProcessRequest:request completion:^(SKHTTPResponse *response) {
        [condition lock];
        HTTPResponse = response;
        [condition signal];
        [condition unlock];
    }];

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(1.0, self.configuration.requestTimeout + 1.0)];
    [condition lock];
    while (HTTPResponse == nil && [deadline timeIntervalSinceNow] > 0) {
        if (NSThread.isMainThread) {
            [condition unlock];
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            [condition lock];
        } else {
            [condition waitUntilDate:deadline];
        }
    }
    [condition unlock];
    if (HTTPResponse == nil) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"The in-process %@ %@ request did not complete within %.1f seconds.",
                           method.uppercaseString, path, self.configuration.requestTimeout + 1.0];
    }
    return [[SKTestResponse alloc] initWithHTTPResponse:HTTPResponse];
}

@end
