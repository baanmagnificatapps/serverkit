#include "ServerKitCore/http.h"
#import "SKRouter.h"
#include "ServerKitCore/routes.h"
#import "SKRoute+Internal.h"
#import "ServerKitHTTP/SKHTTPRequest+Internal.h"

@interface SKRouter ()
@property (nonatomic, strong) NSMutableArray<SKRoute *> *routes;
@property (nonatomic, copy) NSArray<SKRoute *> *frozenRoutes;
@property (nonatomic, assign, readwrite, getter=isFrozen) BOOL frozen;
@property (nonatomic, assign, readwrite) BOOL hasStreamingRoutes;
@end

@implementation SKRouter {
    sk_routes *_index;
}

- (void)dealloc { sk_routes_destroy(_index); }

- (instancetype)init {
    self = [super init];
    if (self) {
        _routes = [NSMutableArray array];
    }
    return self;
}

- (void)addRoute:(SKRoute *)route {
    if (self.isFrozen) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Routes must be registered before the router is frozen."];
    }
    NSUInteger low = 0, high = self.routes.count;
    while (low < high) {
        NSUInteger mid = low + (high - low) / 2;
        SKRoute *existing = self.routes[mid];
        NSComparisonResult order = [route compareForRouting:existing];
        if (order == NSOrderedSame) {
            [NSException raise:NSInvalidArgumentException
                        format:@"Duplicate %@ route %@ matches the same paths as %@.",
                               route.method, route.pathPattern, existing.pathPattern];
        }
        if (order == NSOrderedAscending) high = mid;
        else low = mid + 1;
    }
    [self.routes insertObject:route atIndex:low];
    if (route.bodyMode == SKRouteBodyModeStreaming) self.hasStreamingRoutes = YES;
}

- (NSArray<SKRoute *> *)registeredRoutes {
    return self.frozenRoutes ?: [self.routes copy];
}

- (void)freeze {
    if (self.isFrozen) return;
    self.frozenRoutes = [self.routes copy];
    sk_routes *index = sk_routes_create();
    for (NSUInteger i = 0; i < self.frozenRoutes.count; i++) {
        SKRoute *route = self.frozenRoutes[i];
        const char *method = route.method.UTF8String, *pattern = route.pathPattern.UTF8String;
        if (!method || !pattern || strlen(method) != [route.method lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
            strlen(pattern) != [route.pathPattern lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
            !sk_routes_add(index, method, pattern, i)) {
            // An incomplete index must never influence precedence.
            sk_routes_destroy(index);
            index = NULL;
            break;
        }
    }
    _index = index;
    self.frozen = YES;
}

- (SKRoute *)routeForMethod:(NSString *)method
                       path:(NSString *)path
                 parameters:(NSMutableDictionary<NSString *, NSString *> *)parameters {
    NSString *upperMethod = [method uppercaseString];
    NSArray<SKRoute *> *routes = self.frozenRoutes ?: self.routes;
    [parameters removeAllObjects];
    if ([path isEqualToString:@"*"]) {
        if ([upperMethod isEqualToString:@"OPTIONS"]) {
            for (SKRoute *route in routes)
                if ([route.method isEqualToString:upperMethod] && [route.pathPattern isEqualToString:@"*"])
                    return route;
        }
        return nil;
    }
    if (!path.length || path.length > 65536) return nil;
    const char *bytes = path.UTF8String, *verb = upperMethod.UTF8String;
    size_t length = [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (!verb || strlen(verb) != [upperMethod lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
        !sk_http_path(bytes, length)) return nil;
    if (memchr(bytes, '%', length) && ![SKHTTPRequest isValidPath:path]) return nil;

    SKRoute *matched = [self sk_matchVerb:verb method:upperMethod bytes:bytes routes:routes];
    [matched capturePath:path bytes:bytes parameters:parameters];
    return matched;
}

// The application captures parameters lazily, using its own immutable path.
- (SKRoute *)sk_routeForVerifiedPath:(const SKVerifiedPath *)path {
    return [self sk_matchVerb:SKVerbBytes(path->verb) method:SKVerbName(path->verb)
                        bytes:path->path routes:_frozenRoutes ?: _routes];
}

- (SKRoute *)sk_matchVerb:(const char *)verb method:(NSString *)upperMethod
                    bytes:(const char *)bytes routes:(NSArray<SKRoute *> *)routes {
    SKRoute *matched = nil;
    if (_index) {
        size_t rank = sk_routes_find(_index, verb, bytes);
        if (rank != SIZE_MAX) matched = routes[rank];
    } else {
        for (SKRoute *route in routes) {
            if ([route.method isEqualToString:upperMethod] && [route matchesValidatedBytes:bytes]) {
                matched = route;
                break;
            }
        }
    }
    return matched;
}

@end
