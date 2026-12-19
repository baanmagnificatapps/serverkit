#import "SKRouteGroup.h"

typedef void (^SKAsyncRouteGroupRegistrar)(NSString *method,
                                           NSString *path,
                                           NSArray<id<SKMiddleware>> *middleware,
                                           SKAsyncRouteHandler handler);
typedef void (^SKStreamingRouteGroupRegistrar)(NSString *method,
                                               NSString *path,
                                               NSArray<id<SKMiddleware>> *middleware,
                                               SKStreamingRouteHandler handler);

static NSString *SKRouteGroupNormalizePrefix(NSString *prefix) {
    NSString *value = [prefix copy] ?: @"";
    if (value.length == 0 || [value isEqualToString:@"/"]) return @"";
    if (![value hasPrefix:@"/"]) value = [@"/" stringByAppendingString:value];
    while (value.length > 1 && [value hasSuffix:@"/"]) {
        value = [value substringToIndex:value.length - 1];
    }
    return value;
}

static NSString *SKRouteGroupJoinPath(NSString *prefix, NSString *path) {
    NSString *normalizedPrefix = SKRouteGroupNormalizePrefix(prefix);
    NSString *routePath = [path copy] ?: @"";
    if (routePath.length == 0 || [routePath isEqualToString:@"/"]) {
        return normalizedPrefix.length > 0 ? normalizedPrefix : @"/";
    }
    if (![routePath hasPrefix:@"/"]) routePath = [@"/" stringByAppendingString:routePath];
    return normalizedPrefix.length == 0 ? routePath
                                        : [normalizedPrefix stringByAppendingString:routePath];
}

static NSArray<id<SKMiddleware>> *SKRouteGroupValidateMiddleware(NSArray *middleware) {
    NSMutableArray<id<SKMiddleware>> *validated =
        [NSMutableArray arrayWithCapacity:middleware.count];
    for (id entry in middleware ?: @[]) {
        if (![entry conformsToProtocol:@protocol(SKMiddleware)]) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Route middleware entries must conform to SKMiddleware."];
        }
        [validated addObject:entry];
    }
    return [validated copy];
}

@interface SKRouteGroup ()
@property (nonatomic, copy, readwrite) NSString *pathPrefix;
@property (nonatomic, copy) NSArray<id<SKMiddleware>> *middleware;
@property (nonatomic, copy) SKAsyncRouteGroupRegistrar asyncRegistrar;
@property (nonatomic, copy) SKStreamingRouteGroupRegistrar streamingRegistrar;

- (instancetype)initWithPathPrefix:(NSString *)pathPrefix
                        middleware:(NSArray<id<SKMiddleware>> *)middleware
                    asyncRegistrar:(SKAsyncRouteGroupRegistrar)asyncRegistrar
                streamingRegistrar:(SKStreamingRouteGroupRegistrar)streamingRegistrar;
@end

@implementation SKRouteGroup

- (instancetype)initWithPathPrefix:(NSString *)pathPrefix
                        middleware:(NSArray<id<SKMiddleware>> *)middleware
                    asyncRegistrar:(SKAsyncRouteGroupRegistrar)asyncRegistrar
                streamingRegistrar:(SKStreamingRouteGroupRegistrar)streamingRegistrar {
    if (asyncRegistrar == nil || streamingRegistrar == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Route groups require a registrar."];
    }
    self = [super init];
    if (self) {
        _pathPrefix = SKRouteGroupNormalizePrefix(pathPrefix);
        _middleware = SKRouteGroupValidateMiddleware(middleware);
        _asyncRegistrar = [asyncRegistrar copy];
        _streamingRegistrar = [streamingRegistrar copy];
    }
    return self;
}

- (NSArray<id<SKMiddleware>> *)combinedMiddleware:(NSArray<id<SKMiddleware>> *)middleware {
    NSArray *routeMiddleware = SKRouteGroupValidateMiddleware(middleware);
    return [self.middleware arrayByAddingObjectsFromArray:routeMiddleware];
}

- (void)get:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler {
    [self get:path middleware:@[] asyncHandler:handler];
}
- (void)post:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler {
    [self post:path middleware:@[] asyncHandler:handler];
}
- (void)put:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler {
    [self put:path middleware:@[] asyncHandler:handler];
}
- (void)patch:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler {
    [self patch:path middleware:@[] asyncHandler:handler];
}
- (void)delete:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler {
    [self delete:path middleware:@[] asyncHandler:handler];
}

- (void)get:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerMethod:@"GET" path:path middleware:middleware handler:handler];
}
- (void)post:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
 asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerMethod:@"POST" path:path middleware:middleware handler:handler];
}
- (void)put:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerMethod:@"PUT" path:path middleware:middleware handler:handler];
}
- (void)patch:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
  asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerMethod:@"PATCH" path:path middleware:middleware handler:handler];
}
- (void)delete:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
   asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerMethod:@"DELETE" path:path middleware:middleware handler:handler];
}

- (void)registerMethod:(NSString *)method path:(NSString *)path
             middleware:(NSArray<id<SKMiddleware>> *)middleware
                handler:(SKAsyncRouteHandler)handler {
    if (handler == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Route groups require a route handler."];
    }
    self.asyncRegistrar(method, SKRouteGroupJoinPath(self.pathPrefix, path),
                        [self combinedMiddleware:middleware], handler);
}

- (void)post:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler {
    [self post:path middleware:@[] streamHandler:handler];
}
- (void)put:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler {
    [self put:path middleware:@[] streamHandler:handler];
}
- (void)post:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler {
    [self registerStreamingMethod:@"POST" path:path middleware:middleware handler:handler];
}
- (void)put:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler {
    [self registerStreamingMethod:@"PUT" path:path middleware:middleware handler:handler];
}

- (void)registerStreamingMethod:(NSString *)method path:(NSString *)path
                      middleware:(NSArray<id<SKMiddleware>> *)middleware
                         handler:(SKStreamingRouteHandler)handler {
    if (handler == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Route groups require a streaming handler."];
    }
    self.streamingRegistrar(method, SKRouteGroupJoinPath(self.pathPrefix, path),
                            [self combinedMiddleware:middleware], handler);
}

@end
