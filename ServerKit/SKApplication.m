#import "Platform/SKBridge.h"
#import "../Platform/SKJSON.h"
#import "SKApplication+InspectionInternal.h"
#import "../Platform/SKPlatform.h"
#import "SKApplication.h"

#import "SKRouter.h"
#import "SKContent.h"
#import "ServerKitHTTP/SKHTTPRequest+Internal.h"
#import "SKRoute+Internal.h"
#import "SKErrorHandler.h"
#import "SKExecutor.h"
#import "SKEnvironment.h"
#import "SKJobQueue.h"
#import "SKMiddleware.h"
#import "SKRequest.h"
#import "ServerKitHTTP/Parser/SKHTTPWirePolicy.h"
#import "SKResponse.h"
#import "SKRouteBuilder.h"
#import "SKRouteGroup.h"
#import "SKProcessManager.h"
#import "SKProcessManagerConfiguration.h"
#import <ServerKitHTTP/ServerKitHTTP.h>
#include "ServerKitCore/http.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <limits.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
#include <signal.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

// Environment the supervisor sets for its workers. SERVERKIT_MANAGED_* names
// are reserved: deployment tooling strips them from application configuration.
static NSString * const SKManagedListenDescriptorKey = @"SERVERKIT_MANAGED_LISTEN_FD";
static NSString * const SKManagedListenKindKey = @"SERVERKIT_MANAGED_LISTEN_KIND";
static NSString * const SKManagedAllowedPeerUIDKey = @"SERVERKIT_MANAGED_ALLOWED_PEER_UID";
static NSString * const SKWorkerControlDescriptorKey = @"SERVERKIT_WORKER_CONTROL_FD";

@implementation SKWorker

- (instancetype)initWithIndex:(NSUInteger)index count:(NSUInteger)count {
    self = [super init];
    if (self) {
        _index = index;
        _count = MAX((NSUInteger)1, count);
        _primary = index == 0;
        _processIdentifier = getpid();
    }
    return self;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<SKWorker %lu of %lu, pid %d>", (unsigned long)self.index,
            (unsigned long)self.count, self.processIdentifier];
}

@end

static NSString *SKCurrentExecutablePath(void) {
#ifdef __linux__
    NSString *launchPath = NSProcessInfo.processInfo.arguments.firstObject;
    if (launchPath.isAbsolutePath) return launchPath;
    char path[PATH_MAX];
    ssize_t size = readlink("/proc/self/exe", path, sizeof(path) - 1);
    if (size <= 0 || size >= sizeof(path) - 1) return nil;
    path[size] = 0;
    return @(path);
#else
    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    char *path = calloc(size + 1, 1);
    if (path == NULL || _NSGetExecutablePath(path, &size) != 0) {
        free(path);
        return nil;
    }
    // Keep an absolute path as launched, symlinks included, so a rolling
    // restart after a symlink-swap deployment starts the new release.
    NSString *result = nil;
    if (path[0] == '/') {
        result = @(path);
    } else {
        char resolved[PATH_MAX];
        result = realpath(path, resolved) != NULL ? @(resolved) : nil;
    }
    free(path);
    return result;
#endif
}

static NSString *SKBodyPreviewForLogging(NSData *body, NSUInteger maxBytes);
static NSString *SKLogEscapedValue(NSString *value);
static SKShutdownHandler SKShutdownHandlerForResource(id resource);
static NSString *SKHeaderValue(NSDictionary<NSString *, NSString *> *headers, NSString *name);
static NSString *SKNormalizedHostForAuthorization(NSString *host);
static BOOL SKAddressIsTrustedProxy(NSString *address, NSSet<NSString *> *trustedProxyAddresses);
static BOOL SKPathIsUniversallyReserved(NSString *path);

static NSArray<id<SKMiddleware>> *SKValidatedMiddleware(NSArray *middleware) {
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

typedef void (^SKAsyncRouteGroupRegistrar)(NSString *method,
                                           NSString *path,
                                           NSArray<id<SKMiddleware>> *middleware,
                                           SKAsyncRouteHandler handler);
typedef void (^SKStreamingRouteGroupRegistrar)(NSString *method,
                                               NSString *path,
                                               NSArray<id<SKMiddleware>> *middleware,
                                               SKStreamingRouteHandler handler);

@interface SKRouter (ApplicationPrivate)
- (SKRoute *)sk_routeForVerifiedPath:(const SKVerifiedPath *)path;
@end

@interface SKRequest (ApplicationPrivate)
- (void)sk_setDeadlineTime:(NSTimeInterval)time;
- (void)sk_prepareParametersForRoute:(SKRoute *)route query:(NSString *)query;
- (void)sk_markCancelled;
@end

@interface SKApplicationUploadReceiverAdapter : NSObject <SKHTTPRequestBodyReceiver>
@property (nonatomic, strong) id<SKUploadReceiver> receiver;
@property (nonatomic, strong) SKRequest *request;
@property (nonatomic, copy) SKRouteCompletion pipelineCompletion;
@property (atomic, copy) SKHTTPRequestBodyFinishCompletion transportCompletion;
@property (nonatomic, strong) NSLock *lock;
@property (nonatomic, assign) BOOL finishing;
@property (nonatomic, assign) BOOL cancelled;
@end

@implementation SKApplicationUploadReceiverAdapter
- (instancetype)init {
    self = [super init];
    if (self) _lock = [[NSLock alloc] init];
    return self;
}
- (void)receiveData:(NSData *)data completion:(SKHTTPRequestBodyChunkCompletion)completion {
    [self.lock lock];
    BOOL unavailable = self.cancelled || self.finishing;
    id<SKUploadReceiver> receiver = self.receiver;
    [self.lock unlock];
    if (unavailable || receiver == nil) {
        completion([NSError errorWithDomain:SKHTTPServerErrorDomain code:1
                                    userInfo:@{NSLocalizedDescriptionKey: @"Upload is no longer receiving data."}]);
        return;
    }
    @try {
        [receiver receiveData:data completion:completion];
    } @catch (NSException *exception) {
        completion([NSError errorWithDomain:SKHTTPServerErrorDomain code:1
                                    userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: @"Upload receiver failed."}]);
    }
}
- (void)finishWithCompletion:(SKHTTPRequestBodyFinishCompletion)completion {
    [self.lock lock];
    if (self.finishing || self.cancelled) { [self.lock unlock]; return; }
    self.finishing = YES;
    self.transportCompletion = completion;
    id<SKUploadReceiver> receiver = self.receiver;
    [self.lock unlock];
    __weak typeof(self) weakSelf = self;
    @try {
        SKUploadFinishCompletion finish = ^(SKResponse *response) {
            typeof(self) self = weakSelf;
            if (!self) return;
            [self.lock lock];
            if (self.cancelled) { [self.lock unlock]; return; }
            SKRouteCompletion pipeline = self.pipelineCompletion;
            self.receiver = nil;
            self.pipelineCompletion = nil;
            [self.lock unlock];
            if (pipeline)
                pipeline(response ?: [SKResponse text:@"Internal Server Error" status:500]);
        };
        [receiver finishWithCompletion:finish];
    } @catch (NSException *exception) {
        (void)exception;
        [self.lock lock];
        SKRouteCompletion pipeline = self.cancelled ? nil : self.pipelineCompletion;
        self.receiver = nil;
        self.pipelineCompletion = nil;
        [self.lock unlock];
        if (pipeline) pipeline([SKResponse text:@"Internal Server Error" status:500]);
    }
}
- (void)cancelWithError:(NSError *)error {
    [self.lock lock];
    if (self.cancelled) { [self.lock unlock]; return; }
    self.cancelled = YES;
    id<SKUploadReceiver> receiver = self.receiver;
    self.receiver = nil;
    self.pipelineCompletion = nil;
    self.transportCompletion = nil;
    [self.lock unlock];
    [self.request sk_markCancelled];
    @try { [receiver cancelWithError:error]; } @catch (__unused NSException *exception) {}
}
@end

@interface SKApplicationWebSocketRoute : SKRoute
@property (nonatomic, copy, nullable) SKWebSocketUpgradeHandler onUpgrade;
@property (nonatomic, copy, nullable) SKWebSocketOpenHandler onOpen;
@property (nonatomic, copy) SKWebSocketMessageHandler onMessage;
@property (nonatomic, copy, nullable) SKWebSocketCloseHandler onClose;
@end
@implementation SKApplicationWebSocketRoute
@end

@interface SKApplicationWebSocketSession : NSObject
@property (nonatomic, strong) SKApplicationWebSocketRoute *route;
@property (nonatomic, strong) SKRequest *request;
@end
@implementation SKApplicationWebSocketSession
@end

@interface SKRouteGroup ()
- (instancetype)initWithPathPrefix:(NSString *)pathPrefix
                        middleware:(NSArray<id<SKMiddleware>> *)middleware
                    asyncRegistrar:(SKAsyncRouteGroupRegistrar)asyncRegistrar
                streamingRegistrar:(SKStreamingRouteGroupRegistrar)streamingRegistrar;
@end

@interface SKApplication () <SKHTTPServerDelegate>
@property (nonatomic, strong, readwrite) SKRouter *router;
@property (nonatomic, strong, readwrite) id<SKExecutor> executor;
@property (nonatomic, strong, readwrite) SKConfiguration *configuration;
@property (nonatomic, strong, readwrite) SKJobQueue *jobs;
@property (nonatomic, strong) id<SKHTTPServer> HTTPServer;
@property (nonatomic, strong) NSMutableArray *middleware;
@property (nonatomic, copy) NSArray *activeMiddleware;
@property (nonatomic, copy) SKConfiguration *activeConfiguration;
@property (nonatomic, copy) NSSet<NSString *> *allowedExactHosts;
@property (nonatomic, copy) NSArray<NSString *> *allowedHostSuffixes;
@property (nonatomic, copy) SKOriginPolicy *activeWebSocketOriginPolicy;
@property (nonatomic, strong) SKErrorHandler *activeErrorHandler;
@property (nonatomic, assign, readwrite, getter=isRunning) BOOL running;
@property (nonatomic, assign) BOOL didStart;
@property (nonatomic, assign) BOOL inProcessTesting;
@property (nonatomic, strong) NSObject *lifecycleLock;
@property (nonatomic, assign) BOOL shutdownStarted;
@property (nonatomic, strong) NSMutableArray<SKShutdownHandler> *shutdownHandlers;
@property (nonatomic, strong) SKRouter *webSocketRouter;
@property (nonatomic, copy) NSString *registeringBuilder;
@property (nonatomic, strong) NSMutableArray<SKToolInspector> *toolInspectors;
@property (nonatomic, strong) NSLock *webSocketLock;
@property (nonatomic, strong) NSMutableDictionary<NSValue *, SKApplicationWebSocketSession *> *pendingWebSocketSessions;
@property (nonatomic, strong) NSMutableDictionary<NSUUID *, SKApplicationWebSocketSession *> *webSocketSessions;
@property (nonatomic, strong) NSMutableArray<SKSupervisorStartHandler> *supervisorStartHandlers;
@property (nonatomic, strong) NSMutableArray<SKWorkerStartHandler> *workerStartHandlers;
@property (nonatomic, strong, readwrite, nullable) SKWorker *worker;
@property (nonatomic, assign, readwrite, getter=isSupervisor) BOOL supervisor;
@property (nonatomic, strong, nullable) SKProcessManager *processManager;
@property (nonatomic, assign) int sharedListener;
@property (atomic, assign) BOOL supervisorFailed;
@property (nonatomic, strong) NSMutableArray *signalSources;
@property (nonatomic, SK_DISPATCH_PROPERTY, nullable) dispatch_source_t supervisorLifeline;
@property (nonatomic, SK_DISPATCH_PROPERTY) dispatch_queue_t rollingRestartQueue;

- (void)registerRouteForMethod:(NSString *)method
                          path:(NSString *)path
                    middleware:(NSArray<id<SKMiddleware>> *)middleware
                  asyncHandler:(SKAsyncRouteHandler)handler;
- (void)registerRouteForMethod:(NSString *)method path:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler middleware:(NSArray *)middleware;
- (void)assertNotStartedForMutation:(NSString *)mutation;
- (void)prepareSingleProcessLifecycle;
- (void)prepareApplicationRuntimeLocked;
- (NSString *)normalizedStaticPathPrefix:(NSString *)pathPrefix;
- (void)executeRoute:(SKRoute * _Nullable)route
              request:(SKRequest *)request
           completion:(SKRouteCompletion)completion;
- (void)executeMiddlewareAtIndex:(NSUInteger)index
                      middleware:(NSArray<id<SKMiddleware>> *)middleware
                           route:(SKRoute * _Nullable)route
                         request:(SKRequest *)request
                      completion:(SKRouteCompletion)completion;
- (SKResponse *)responseForRequest:(SKRequest *)request
                              kind:(SKErrorKind)kind
                         exception:(NSException * _Nullable)exception;
- (void)prepareAllowedHosts:(NSSet<NSString *> *)patterns;
- (BOOL)allowsNormalizedHost:(NSString *)host;
- (unsigned long long)nextOperationalRequestID;
- (void)logOperationalEvent:(NSString *)event fields:(NSDictionary<NSString *, NSString *> *)fields;
- (NSUInteger)runShutdownHandlersWithTimeout:(NSTimeInterval)timeout;
- (void)logRequest:(SKRequest *)request
          response:(SKResponse *)response
         startedAt:(NSTimeInterval)startedAt
         requestID:(unsigned long long)requestID;
- (NSDictionary<NSString *, NSString *> *)headersForLogging:(NSDictionary<NSString *, NSString *> *)headers;
- (SKHTTPResponse *)HTTPResponseFromResponse:(SKResponse *)response;
- (void)executeStreamingMiddlewareAtIndex:(NSUInteger)index
                               middleware:(NSArray *)middleware
                                    route:(SKRoute *)route
                                  request:(SKRequest *)request
                                admission:(void (^)(id<SKUploadReceiver> receiver,
                                                    unsigned long long maximumBodyBytes,
                                                    SKRouteCompletion pipelineCompletion))admission
                               completion:(SKRouteCompletion)completion;
@end

@interface SKStaticFileMiddleware : NSObject <SKAsyncMiddleware>
@property (nonatomic, weak) SKApplication *application;
@property (nonatomic, copy) NSString *root;
@property (nonatomic, copy) NSString *pathPrefix;

- (instancetype)initWithApplication:(SKApplication *)application
                                root:(NSString *)root
                          pathPrefix:(NSString *)pathPrefix;
@end

static NSString *SKBodyPreviewForLogging(NSData *body, NSUInteger maxBytes) {
    if (body.length == 0) {
        return @"";
    }
    NSUInteger length = MIN(body.length, maxBytes);
    NSData *previewData = [body subdataWithRange:NSMakeRange(0, length)];
    NSString *preview = [[NSString alloc] initWithData:previewData encoding:NSUTF8StringEncoding];
    if (preview == nil) {
        preview = [NSString stringWithFormat:@"<non-UTF-8 body: %lu bytes>",
                   (unsigned long)body.length];
    }
    if (body.length > length) {
        return [NSString stringWithFormat:@"%@... [truncated: %lu of %lu bytes]",
                preview,
                (unsigned long)length,
                (unsigned long)body.length];
    }
    return preview;
}

static NSString *SKLogEscapedValue(NSString *value) {
    NSString *escaped = [[(value ?: @"") stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"]
                         stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    escaped = [[escaped stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"]
               stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return escaped;
}

static SKShutdownHandler SKShutdownHandlerForResource(id resource) {
    if (resource == nil) {
        return nil;
    }

    SEL timedShutdown = NSSelectorFromString(@"shutdownWithTimeout:");
    if ([resource respondsToSelector:timedShutdown]) {
        return [^(NSTimeInterval timeout) {
            void (*invoke)(id, SEL, NSTimeInterval) = (void (*)(id, SEL, NSTimeInterval))[resource methodForSelector:timedShutdown];
            invoke(resource, timedShutdown, timeout);
        } copy];
    }

    NSArray<NSString *> *selectorNames = @[
        @"disconnectAll",
        @"disconnect",
        @"close",
        @"shutdown"
    ];
    for (NSString *selectorName in selectorNames) {
        SEL selector = NSSelectorFromString(selectorName);
        if ([resource respondsToSelector:selector]) {
            return [^(__unused NSTimeInterval timeout) {
                void (*invoke)(id, SEL) = (void (*)(id, SEL))[resource methodForSelector:selector];
                invoke(resource, selector);
            } copy];
        }
    }
    return nil;
}

static NSString *SKHeaderValue(NSDictionary<NSString *, NSString *> *headers, NSString *name) {
    return SKHTTPHeaderValue(headers, name) ?: @"";
}

static NSString *SKPathComponentWithoutBackupSuffix(NSString *component) {
    static NSArray<NSString *> *suffixes;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        suffixes = @[ @".bak", @".backup", @".old", @".orig", @".save", @".swp", @"~" ];
    });
    NSString *candidate = component;
    BOOL removed = YES;
    while (removed && candidate.length > 0) {
        removed = NO;
        for (NSString *suffix in suffixes) {
            if ([candidate hasSuffix:suffix] && candidate.length > suffix.length) {
                candidate = [candidate substringToIndex:candidate.length - suffix.length];
                removed = YES;
                break;
            }
        }
    }
    return candidate;
}

// Both paths use these exact rules. All other reserved names and suffixes
// require punctuation outside the simple alphabet below.
static const char *const SKSimpleReservedPaths[] = {
    "env", "server-status", "server-info", "actuator/env", "actuator/configprops",
    "actuator/heapdump", "actuator/logfile", "actuator/mappings", "actuator/shutdown",
    "debug/vars", NULL
};
#define SK_DEBUG_TREE "debug/pprof"

// Only the wire parser supplies verified paths. It already rejected adjacent
// slashes and dot segments. Defer all other spellings to the full policy.
static BOOL SKPathIsUniversallyReserved(NSString *path);
static BOOL SKVerifiedPathIsReserved(const SKVerifiedPath *verified, NSString *path) {
    char relative[sizeof(verified->path)];
    size_t n = 0;
    for (size_t i = 1; i < verified->length; i++) {
        char c = verified->path[i];
        if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        if (!(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') && c != '-' && c != '/')
            return SKPathIsUniversallyReserved(path);
        relative[n++] = c;
    }
    if (n && relative[n - 1] == '/') n--;
    if (!n) return NO;
    relative[n] = 0;
    for (const char *const *rule = SKSimpleReservedPaths; *rule; rule++)
        if (!strcmp(relative, *rule)) return YES;
    size_t prefix = sizeof(SK_DEBUG_TREE) - 1;
    return n >= prefix && !memcmp(relative, SK_DEBUG_TREE, prefix) &&
           (n == prefix || relative[prefix] == '/');
}

static BOOL SKPathHasPrefixComponent(NSString *relativePath, NSString *prefix) {
    return [relativePath isEqualToString:prefix] ||
           [relativePath hasPrefix:[prefix stringByAppendingString:@"/"]];
}

static BOOL SKPathIsUniversallyReserved(NSString *path) {
    NSString *decoded = [path stringByRemovingPercentEncoding];
    if (decoded.length == 0) return NO;
    NSString *normalized = decoded.precomposedStringWithCanonicalMapping.lowercaseString;
    NSMutableArray<NSString *> *components = [NSMutableArray array];
    for (NSString *component in [normalized componentsSeparatedByString:@"/"]) {
        if (component.length > 0) [components addObject:component];
    }
    if (components.count == 0) return NO;

    // Hidden web resources are reserved except for the IETF .well-known tree.
    // A hidden component beneath .well-known is still reserved.
    for (NSUInteger index = 0; index < components.count; index++) {
        NSString *component = components[index];
        if ([component hasPrefix:@"."] &&
            !(index == 0 && [component isEqualToString:@".well-known"])) {
            return YES;
        }
    }

    NSString *relativePath = [components componentsJoinedByString:@"/"];
    static NSSet<NSString *> *reservedPaths;
    static NSSet<NSString *> *reservedNames;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableSet *paths = [NSMutableSet setWithArray:@[
            @"phpinfo.php", @"info.php", @"config/master.key",
            @"config/credentials.yml.enc", @"config/database.yml"
        ]];
        for (const char *const *rule = SKSimpleReservedPaths; *rule; rule++)
            [paths addObject:@(*rule)];
        reservedPaths = [paths copy];
        reservedNames = [NSSet setWithArray:@[
            @"wp-config.php", @"web.config", @"phpinfo.php", @"master.key",
            @"credentials.yml.enc", @"database.yml", @"database.yaml",
            @"database.sqlite", @"database.sqlite3", @"secrets.yml", @"secrets.yaml",
            @"secrets.json", @"secrets.toml", @"secrets.properties", @"credentials.yml",
            @"credentials.yaml", @"credentials.json", @"docker-compose.yml",
            @"docker-compose.yaml", @"compose.yml", @"compose.yaml", @"id_rsa",
            @"id_ed25519", @"application_default_credentials.json",
            @"service-account.json", @"service_account.json"
        ]];
    });
    if ([reservedPaths containsObject:relativePath] ||
        SKPathHasPrefixComponent(relativePath, @SK_DEBUG_TREE)) {
        return YES;
    }

    for (NSString *rawComponent in components) {
        NSString *component = SKPathComponentWithoutBackupSuffix(rawComponent);
        if ([reservedNames containsObject:component]) return YES;
        if ([component hasSuffix:@".env"]) return YES;
        NSRange environmentMarker = [component rangeOfString:@".env"];
        if (environmentMarker.location != NSNotFound) {
            NSUInteger next = NSMaxRange(environmentMarker);
            if (next == component.length) return YES;
            unichar separator = [component characterAtIndex:next];
            if (separator == '.' || separator == '-' || separator == '~' || separator == ';') {
                return YES;
            }
        }
        if (([component isEqualToString:@"appsettings.json"] ||
             ([component hasPrefix:@"appsettings."] && [component hasSuffix:@".json"])) ||
            (([component hasPrefix:@"application-"] || [component hasPrefix:@"bootstrap-"]) &&
             ([component hasSuffix:@".properties"] || [component hasSuffix:@".yml"] ||
              [component hasSuffix:@".yaml"])) ||
            [component isEqualToString:@"application.properties"] ||
            [component isEqualToString:@"application.yml"] ||
            [component isEqualToString:@"application.yaml"] ||
            [component isEqualToString:@"bootstrap.properties"] ||
            [component isEqualToString:@"bootstrap.yml"] ||
            [component isEqualToString:@"bootstrap.yaml"]) {
            return YES;
        }
    }
    return NO;
}

static NSString *SKNormalizedHostForAuthorization(NSString *host) {
    NSString *authority = [host stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    const char *bytes = authority.UTF8String;
    // The same authority rules apply to wire, forwarded and custom-transport
    // hosts. Reject embedded NULs before passing a C string to the validator.
    if (!bytes || strlen(bytes) != [authority lengthOfBytesUsingEncoding:NSUTF8StringEncoding] ||
        !sk_http_host(bytes)) return nil;

    // Validated authorities are ASCII, so byte offsets are NSString indices.
    if (*bytes == '[') {
        const char *end = strchr(bytes, ']');
        return [authority substringWithRange:NSMakeRange(1, (NSUInteger)(end - bytes - 1))];
    }
    size_t length = strcspn(bytes, ":");
    if (bytes[length - 1] == '.') length--;
    return bytes[length] ? [authority substringToIndex:length] : authority;
}

static BOOL SKAddressIsTrustedProxy(NSString *address, NSSet<NSString *> *trustedProxyAddresses) {
    NSString *normalized = [[address stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
    return normalized.length > 0 && [trustedProxyAddresses containsObject:normalized];
}

// Resolve the peer once per callback. Keep the original authority for
// handlers and use only its validated, normalized form for authorization.
typedef struct {
    NSString *remoteAddress;
    NSString *host;
    NSString *normalizedHost;
    NSString *scheme;
    NSSet<NSString *> *trustedProxies;
} SKRequestOrigin;

static SKRequestOrigin SKResolveOrigin(NSString *remoteAddress, NSDictionary *headers,
                                       NSSet<NSString *> *proxies) {
    SKRequestOrigin origin = { .remoteAddress = remoteAddress ?: @"", .scheme = @"http" };
    if (proxies.count && SKAddressIsTrustedProxy(origin.remoteAddress, proxies)) {
        origin.trustedProxies = proxies;
        NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
        origin.host = [SKHeaderValue(headers, @"X-Forwarded-Host") stringByTrimmingCharactersInSet:space];
        NSString *rawScheme = SKHeaderValue(headers, @"X-Forwarded-Proto");
        if (rawScheme.length) {
            NSString *scheme = [rawScheme stringByTrimmingCharactersInSet:space].lowercaseString;
            origin.scheme = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] ? scheme : @"";
        }
    }
    if (!origin.host.length) origin.host = SKHeaderValue(headers, @"Host");
    if (origin.host.length) origin.normalizedHost = SKNormalizedHostForAuthorization(origin.host);
    return origin;
}

static NSString *SKClientAddress(const SKRequestOrigin *origin, NSDictionary *headers) {
    if (!origin->trustedProxies) return origin->remoteAddress;
    NSString *forwardedFor = SKHeaderValue(headers, @"X-Forwarded-For");
    if (!forwardedFor.length) return origin->remoteAddress;
    NSArray<NSString *> *parts = [forwardedFor componentsSeparatedByString:@","];
    for (NSInteger index = (NSInteger)parts.count - 1; index >= 0; index -= 1) {
        NSString *candidate = [parts[(NSUInteger)index] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (candidate.length > 0 &&
            !SKAddressIsTrustedProxy(candidate, origin->trustedProxies)) {
            return candidate;
        }
    }
    NSString *first = [parts.firstObject stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return first.length > 0 ? first : origin->remoteAddress;
}

@implementation SKStaticFileMiddleware

- (instancetype)initWithApplication:(SKApplication *)application
                                root:(NSString *)root
                          pathPrefix:(NSString *)pathPrefix {
    self = [super init];
    if (self) {
        _application = application;
        _root = [root copy];
        _pathPrefix = [pathPrefix copy];
    }
    return self;
}

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    SKApplication *application = self.application;
    if (application == nil || ![request.method isEqualToString:@"GET"]) {
        next(request, completion);
        return;
    }

    NSString *requestPath = request.path;
    BOOL matchesPrefix = [requestPath isEqualToString:self.pathPrefix] ||
                         [requestPath hasPrefix:[self.pathPrefix stringByAppendingString:@"/"]];
    if (!matchesPrefix) {
        next(request, completion);
        return;
    }

    NSString *relative = [requestPath isEqualToString:self.pathPrefix]
                             ? @""
                             : [requestPath substringFromIndex:self.pathPrefix.length + 1];
    relative = [relative stringByRemovingPercentEncoding];
    if (relative == nil) {
        completion([SKResponse text:@"Bad Request" status:400]);
        return;
    }
    sk_buffer data = {0};
    const char *mime = NULL;
    const char *child = relative.UTF8String;
    NSInteger status = child && strlen(child) == [relative lengthOfBytesUsingEncoding:NSUTF8StringEncoding]
        ? sk_static_file(self.root.fileSystemRepresentation, child, application.activeConfiguration.maxAggregateResponseBytes,
                         &data, &mime) : 400;
    if (status != 200) {
        sk_dispose(&data);
        completion([SKResponse text:status == 503 ? @"Service Unavailable" :
                           status == 400 ? @"Bad Request" : @"Not Found" status:status]);
        return;
    }
    completion([SKResponse responseWithStatus:200 body:SKTakeBuffer(&data) contentType:@(mime)]);
}

@end

@implementation SKApplication {
    _Atomic unsigned long long _nextRequestID;
    atomic_bool _running;
}

// Lifecycle transitions hold lifecycleLock. Readers polling from another
// thread must also observe the initialized state published at startup.
- (BOOL)isRunning {
    return atomic_load_explicit(&_running, memory_order_acquire);
}

- (void)setRunning:(BOOL)running {
    atomic_store_explicit(&_running, running, memory_order_release);
}

+ (instancetype)application {
    return [[self alloc] init];
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _router = [[SKRouter alloc] init];
        _errorHandler = [SKErrorHandler defaultHandler];
        _configuration = [SKConfiguration defaultConfiguration];
        _environment = [SKEnvironment currentEnvironment];
        _port = 3000;
        if (_environment.isProduction) [_configuration applyProductionDefaults];
        _jobs = [[SKJobQueue alloc] initWithMaxConcurrentJobs:_configuration.maxConcurrentJobs
                                               maxPendingJobs:_configuration.maxPendingJobs];
        _jobs.defaultMaxRetryAttempts = _configuration.maxJobRetryAttempts;
        _jobs.logJobs = _configuration.logJobs;
        _middleware = [NSMutableArray array];
        _httpServerFactory = [[SKDefaultHTTPServerFactory alloc] init];
        atomic_init(&_nextRequestID, 0);
        atomic_init(&_running, false);
        _lifecycleLock = [[NSObject alloc] init];
        _shutdownHandlers = [NSMutableArray array];
        _webSocketRouter = [[SKRouter alloc] init];
        _webSocketLock = [[NSLock alloc] init];
        _pendingWebSocketSessions = [NSMutableDictionary dictionary];
        _webSocketSessions = [NSMutableDictionary dictionary];
        _supervisorStartHandlers = [NSMutableArray array];
        _workerStartHandlers = [NSMutableArray array];
        _sharedListener = -1;
        _signalSources = [NSMutableArray array];
        _rollingRestartQueue = dispatch_queue_create("com.serverkit.rolling-restart", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

// The SDK test launcher captures the configured instance on this thread only.
+ (SKApplication *)sk_applicationFromEntryPoint:(int (*)(void))entry {
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    NSString *key = @"ServerKit.testing.entry";
    id previous = thread[key];
    thread[key] = NSNull.null;
    @try {
        int result = entry();
        if (result != 0 || ![thread[key] isKindOfClass:SKApplication.class]) {
            [NSException raise:NSInternalInconsistencyException format:@"Expected main.m to return [app run]"];
        }
        return thread[key];
    } @finally {
        if (previous) thread[key] = previous;
        else [thread removeObjectForKey:key];
    }
}

- (int)run {
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    if (thread[@"ServerKit.testing.entry"]) {
        thread[@"ServerKit.testing.entry"] = self;
        return 0;
    }
    NSArray *args = NSProcessInfo.processInfo.arguments;
    if (args.count > 1 && [args[1] isEqual:@"openapi"]) {
        @try {
            NSDictionary *document = [self openAPIDocumentWithTitle:@"ServerKit API" version:@"1.0.0"];
            NSJSONWritingOptions options = SKJSONWritingSortedKeys;
            if (args.count == 2) options |= NSJSONWritingPrettyPrinted;
            NSData *data = SKJSONDataWithObject(document, options, NULL);
            if (!data || fwrite(data.bytes, 1, data.length, stdout) != data.length) return 1;
            return putchar('\n') == EOF ? 1 : 0;
        } @catch (NSException *exception) {
            NSLog(@"Cannot export OpenAPI: %@", exception.reason);
            return 1;
        }
    }
    if (args.count > 1 && [args[1] isEqual:@"routes"]) {
        if (args.count == 3 && [args[2] isEqual:@"--json"]) {
            NSArray *routes = SKDescribeRoutes(self.router.registeredRoutes, self.webSocketRouter.registeredRoutes,
                                               self.activeMiddleware ?: self.middleware);
            NSMutableArray *tools = [NSMutableArray array];
            for (SKToolInspector inspect in self.toolInspectors) [tools addObjectsFromArray:inspect()];
            NSData *data = SKJSONDataWithObject(@{@"routes": routes, @"tools": tools}, 0, NULL);
            if (!data || fwrite(data.bytes, 1, data.length, stdout) != data.length) return 1;
            return putchar('\n') == EOF ? 1 : 0;
        }
        return fputs(self.routeListing.UTF8String, stdout) < 0 ? 1 : 0;
    }
    NSDictionary *env = self.environment.variables;
    NSString *input = env[@"SERVERKIT_PORT"];
    NSUInteger port = self.port;
    if (input) {
        NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
        port = [input rangeOfCharacterFromSet:invalid].location == NSNotFound ? input.integerValue : 0;
    }
    if (!port || port > 65535) {
        NSLog(@"Expected a port between 1 and 65535");
        return 64;
    }
    if (self.environment.isProduction) {
        NSString *host = env[@"SERVERKIT_ALLOWED_HOST"];
        if (host.length) self.configuration.allowedHosts = [NSSet setWithObject:host];
        if (!self.configuration.allowedHosts.count) {
            NSLog(@"Set SERVERKIT_ALLOWED_HOST to the public hostname");
            return 64;
        }
    }
    [self listenOnPort:port];
    return 0;
}

- (void)onSupervisorStart:(SKSupervisorStartHandler)handler {
    [self assertNotStartedForMutation:@"Supervisor start handlers must be registered before the server starts."];
    if (handler == nil) return;
    @synchronized (self.lifecycleLock) {
        [self.supervisorStartHandlers addObject:[handler copy]];
    }
}

- (void)onWorkerStart:(SKWorkerStartHandler)handler {
    [self assertNotStartedForMutation:@"Worker start handlers must be registered before the server starts."];
    if (handler == nil) return;
    @synchronized (self.lifecycleLock) {
        [self.workerStartHandlers addObject:[handler copy]];
    }
}

- (void)setHttpServerFactory:(id<SKHTTPServerFactory>)httpServerFactory {
    [self assertNotStartedForMutation:@"The HTTP server factory must be set before the server starts."];
    if (httpServerFactory == nil) {
        [NSException raise:NSInvalidArgumentException format:@"The HTTP server factory cannot be nil."];
    }
    _httpServerFactory = httpServerFactory;
}

- (void)setEnvironment:(SKEnvironment *)environment {
    [self assertNotStartedForMutation:@"The environment must be set before the server starts."];
    if (environment == nil) {
        [NSException raise:NSInvalidArgumentException format:@"The environment cannot be nil."];
    }
    _environment = environment;
}

- (NSInteger)maxConcurrentRequests {
    return self.configuration.maxConcurrentRequests;
}

- (void)setMaxConcurrentRequests:(NSInteger)maxConcurrentRequests {
    self.configuration.maxConcurrentRequests = maxConcurrentRequests;
}

- (BOOL)logRequests {
    return self.configuration.logRequests;
}

- (void)setLogRequests:(BOOL)logRequests {
    self.configuration.logRequests = logRequests;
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
    [self registerRouteForMethod:@"GET" path:path middleware:middleware asyncHandler:handler];
}
- (void)post:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
 asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerRouteForMethod:@"POST" path:path middleware:middleware asyncHandler:handler];
}
- (void)put:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerRouteForMethod:@"PUT" path:path middleware:middleware asyncHandler:handler];
}
- (void)patch:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
  asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerRouteForMethod:@"PATCH" path:path middleware:middleware asyncHandler:handler];
}
- (void)delete:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
   asyncHandler:(SKAsyncRouteHandler)handler {
    [self registerRouteForMethod:@"DELETE" path:path middleware:middleware asyncHandler:handler];
}

- (void)post:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler {
    [self post:path middleware:@[] streamHandler:handler];
}

- (void)put:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler {
    [self put:path middleware:@[] streamHandler:handler];
}

- (void)post:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler {
    [self registerRouteForMethod:@"POST" path:path streamHandler:handler middleware:middleware];
}

- (void)put:(NSString *)path middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler {
    [self registerRouteForMethod:@"PUT" path:path streamHandler:handler middleware:middleware];
}

- (void)sk_registerToolInspector:(SKToolInspector)inspector {
    NSArray *args = NSProcessInfo.processInfo.arguments;
    if (args.count != 3 || ![args[1] isEqual:@"routes"] || ![args[2] isEqual:@"--json"]) return;
    if (!self.toolInspectors) self.toolInspectors = [NSMutableArray array];
    [self.toolInspectors addObject:[inspector copy]];
}

- (NSDictionary *)openAPIDocumentWithTitle:(NSString *)title version:(NSString *)version {
    return SKOpenAPIDocument(self.router.registeredRoutes, title, version);
}

- (SKRoute *)describeMethod:(NSString *)method
                       path:(NSString *)path
                    summary:(NSString *)summary
                    request:(Class<SKContent>)request
                   response:(Class<SKContent>)response
                     status:(NSInteger)status
                contentType:(NSString *)contentType {
    [self assertNotStartedForMutation:@"Describe routes before the server starts."];
    for (SKRoute *route in self.router.registeredRoutes) {
        if (![route.method isEqual:method.uppercaseString] || ![route.pathPattern isEqual:path]) continue;
        if (route.contract || !summary.length || status < 200 || status > 599 ||
            (request && route.bodyMode == SKRouteBodyModeStreaming) ||
            ((response || contentType) && (sk_no_body((int)status) || [route.method isEqual:@"HEAD"])) ||
            (contentType && !contentType.length) ||
            (response && contentType && ![contentType isEqual:@"application/json"])) {
            [NSException raise:NSInvalidArgumentException format:@"Invalid or duplicate contract for %@ %@", method, path];
        }
        NSMutableDictionary *result = [@{@"description": @(sk_reason((int)status))} mutableCopy];
        if (response || contentType) {
            NSDictionary *schema = response ? SKJSONSchemaForContentClass(response)
                : ([contentType isEqual:@"application/json"] ? @{} : @{@"type": @"string"});
            result[@"content"] = @{(contentType ?: @"application/json"): @{@"schema": schema}};
        }
        NSMutableDictionary *operation = [@{@"summary": [summary copy],
                                            @"responses": @{@(status).stringValue: [result copy]}} mutableCopy];
        if (request) {
            operation[@"requestBody"] = @{@"required": @YES, @"content": @{
                @"application/json": @{@"schema": SKJSONSchemaForContentClass(request)}}};
        }
        route.contract = operation;
        return route;
    }
    [NSException raise:NSInvalidArgumentException format:@"No registered route for %@ %@", method, path];
    return nil;
}

- (NSString *)routeListing {
    return SKFormatRoutes(self.router.registeredRoutes, self.webSocketRouter.registeredRoutes,
                          self.activeMiddleware ?: self.middleware);
}

- (void)registerController:(id<SKController>)controller {
    [self assertNotStartedForMutation:@"Register controllers before the server starts."];
    if (![controller conformsToProtocol:@protocol(SKController)]) {
        [NSException raise:NSInvalidArgumentException format:@"Expected a controller conforming to SKController"];
    }
    NSString *previous = self.registeringBuilder;
    self.registeringBuilder = NSStringFromClass(controller.class);
    @try {
        [controller registerRoutes:self];
    } @finally {
        self.registeringBuilder = previous;
    }
}

- (void)use:(id<SKMiddleware>)middleware {
    [self useMiddleware:middleware];
}

- (SKAsyncRouteHandler)handlerForTarget:(id)target action:(SEL)action {
    Method method = target && action ? class_getInstanceMethod(object_getClass(target), action) : NULL;
    char result[16] = {0}, requestType[32] = {0}, completionType[32] = {0};
    if (method && method_getNumberOfArguments(method) == 4) {
        method_getReturnType(method, result, sizeof(result));
        method_getArgumentType(method, 2, requestType, sizeof(requestType));
        method_getArgumentType(method, 3, completionType, sizeof(completionType));
    }
    if (result[0] != 'v' || requestType[0] != '@' || requestType[1] == '?' ||
        strncmp(completionType, "@?", 2) != 0) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Expected a void action accepting a request and completion block: %@", NSStringFromSelector(action)];
    }
    return ^(SKRequest *request, SKRouteCompletion finish) {
        void (*invoke)(id, SEL, SKRequest *, SKRouteCompletion) =
            (void (*)(id, SEL, SKRequest *, SKRouteCompletion))[target methodForSelector:action];
        invoke(target, action, request, finish);
    };
}

- (void)get:(NSString *)path target:(id)target action:(SEL)action {
    [self get:path asyncHandler:[self handlerForTarget:target action:action]];
}

- (void)post:(NSString *)path target:(id)target action:(SEL)action {
    [self post:path asyncHandler:[self handlerForTarget:target action:action]];
}

- (void)put:(NSString *)path target:(id)target action:(SEL)action {
    [self put:path asyncHandler:[self handlerForTarget:target action:action]];
}

- (void)patch:(NSString *)path target:(id)target action:(SEL)action {
    [self patch:path asyncHandler:[self handlerForTarget:target action:action]];
}

- (void)delete:(NSString *)path target:(id)target action:(SEL)action {
    [self delete:path asyncHandler:[self handlerForTarget:target action:action]];
}

- (void)registerRoutesFromBuilder:(id<SKRouteBuilder>)routeBuilder {
    [self assertNotStartedForMutation:@"Route builders must be registered before the server starts."];
    if (routeBuilder == nil || ![(id)routeBuilder conformsToProtocol:@protocol(SKRouteBuilder)]) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Route builder must conform to SKRouteBuilder."];
    }
    NSString *previous = self.registeringBuilder;
    self.registeringBuilder = NSStringFromClass([(id)routeBuilder class]);
    @try {
        [routeBuilder registerRoutesOnApplication:self];
    } @finally {
        self.registeringBuilder = previous;
    }
}

- (void)useMiddleware:(id<SKMiddleware>)middleware {
    [self assertNotStartedForMutation:@"Middleware must be registered before the server starts."];
    if (middleware == nil || ![(id)middleware conformsToProtocol:@protocol(SKMiddleware)]) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Middleware must conform to SKMiddleware."];
    }
    [self.middleware addObject:middleware];
}

- (void)webSocket:(NSString *)path
           onOpen:(SKWebSocketOpenHandler)onOpen
         onMessage:(SKWebSocketMessageHandler)onMessage
          onClose:(SKWebSocketCloseHandler)onClose {
    [self webSocket:path onUpgrade:nil onOpen:onOpen onMessage:onMessage onClose:onClose];
}

- (void)webSocket:(NSString *)path
         onUpgrade:(SKWebSocketUpgradeHandler)onUpgrade
             onOpen:(SKWebSocketOpenHandler)onOpen
           onMessage:(SKWebSocketMessageHandler)onMessage
            onClose:(SKWebSocketCloseHandler)onClose {
    [self assertNotStartedForMutation:@"WebSocket routes must be registered before the server starts."];
    if (path.length == 0 || onMessage == nil) {
        [NSException raise:NSInvalidArgumentException format:@"WebSocket routes require a path and message handler."];
    }
    SKApplicationWebSocketRoute *route = [[SKApplicationWebSocketRoute alloc] initWithMethod:@"WS" pathPattern:path
                                      asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        completion([SKResponse text:@""]);
    }];
    route.onUpgrade = onUpgrade;
    route.onOpen = onOpen;
    route.onMessage = onMessage;
    route.onClose = onClose;
    route.builderName = self.registeringBuilder;
    [self.webSocketRouter addRoute:route];
}

- (void)registerRoutesWithPrefix:(NSString *)pathPrefix
                      middleware:(NSArray<id<SKMiddleware>> *)middleware
                          routes:(SKRouteRegistrationBlock)routes {
    [self assertNotStartedForMutation:@"Route groups must be registered before the server starts."];
    if (routes == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Route registration block cannot be nil."];
    }

    __weak typeof(self) weakSelf = self;
    SKRouteGroup *group =
        [[SKRouteGroup alloc] initWithPathPrefix:pathPrefix
                                     middleware:middleware
                                  asyncRegistrar:^(NSString *method, NSString *path,
                                                   NSArray<id<SKMiddleware>> *routeMiddleware,
                                                   SKAsyncRouteHandler handler) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf registerRouteForMethod:method path:path middleware:routeMiddleware
                                  asyncHandler:handler];
        }
    } streamingRegistrar:^(NSString *method, NSString *path,
                           NSArray<id<SKMiddleware>> *routeMiddleware,
                           SKStreamingRouteHandler handler) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf) [strongSelf registerRouteForMethod:method path:path streamHandler:handler
                                                middleware:routeMiddleware];
    }];
    routes(group);
}

- (void)configureForEnvironment:(SKEnvironmentConfigurationBlock)configurationBlock {
    [self assertNotStartedForMutation:@"Environment configuration must run before the server starts."];
    if (configurationBlock == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Environment configuration block cannot be nil."];
    }
    configurationBlock(self.environment, self.configuration);
}

- (void)manageResource:(id)resource {
    [self assertNotStartedForMutation:@"Managed resources must be registered before the server starts."];
    SKShutdownHandler handler = SKShutdownHandlerForResource(resource);
    if (handler == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Managed resources must implement shutdownWithTimeout:, disconnectAll, disconnect, close, or shutdown."];
    }
    [self.shutdownHandlers addObject:handler];
}

- (void)onShutdown:(SKShutdownHandler)handler {
    [self assertNotStartedForMutation:@"Shutdown handlers must be registered before the server starts."];
    if (handler == nil) {
        [NSException raise:NSInvalidArgumentException format:@"Shutdown handler cannot be nil."];
    }
    [self.shutdownHandlers addObject:[handler copy]];
}

- (void)serveStaticFilesFromDirectory:(NSString *)directory atPathPrefix:(NSString *)pathPrefix {
    [self assertNotStartedForMutation:@"Static files must be configured before the server starts."];

    NSString *standardizedRoot = [directory stringByStandardizingPath];
    BOOL isDirectory = NO;
    BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:standardizedRoot
                                                      isDirectory:&isDirectory];
    if (!exists || !isDirectory) {
        [NSException raise:NSInvalidArgumentException
                    format:@"Static file directory does not exist: %@", directory];
    }

    char resolvedRoot[PATH_MAX];
    if (!realpath(standardizedRoot.fileSystemRepresentation, resolvedRoot))
        [NSException raise:NSInvalidArgumentException format:@"Cannot resolve static directory %@", directory];
    NSString *root = @(resolvedRoot);
    NSString *prefix = [self normalizedStaticPathPrefix:pathPrefix];
    [self useMiddleware:[[SKStaticFileMiddleware alloc] initWithApplication:self
                                                                       root:root
                                                                 pathPrefix:prefix]];
}

- (void)registerRouteForMethod:(NSString *)method
                          path:(NSString *)path
                    middleware:(NSArray<id<SKMiddleware>> *)middleware
                  asyncHandler:(SKAsyncRouteHandler)handler {
    [self assertNotStartedForMutation:@"Routes must be registered before the server starts."];
    NSArray *validated = SKValidatedMiddleware(middleware);
    SKRoute *route = [[SKRoute alloc] initWithMethod:method pathPattern:path
                                         middleware:validated asyncHandler:handler];
    route.builderName = self.registeringBuilder;
    [self.router addRoute:route];
}

- (void)registerRouteForMethod:(NSString *)method path:(NSString *)path
                 streamHandler:(SKStreamingRouteHandler)handler middleware:(NSArray *)middleware {
    [self assertNotStartedForMutation:@"Routes must be registered before the server starts."];
    NSArray *validated = SKValidatedMiddleware(middleware);
    SKRoute *route = [[SKRoute alloc] initWithMethod:method pathPattern:path
                                      streamHandler:handler middleware:validated];
    route.builderName = self.registeringBuilder;
    [self.router addRoute:route];
}

- (void)assertNotStartedForMutation:(NSString *)mutation {
    @synchronized (self.lifecycleLock) {
        if (self.didStart) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"%@", mutation];
        }
    }
}

- (void)listenOnPort:(NSUInteger)port {
    [self listenOnPort:port listeningSocket:-1 allowedPeerUID:0];
}

- (void)listenWithListeningSocket:(int)descriptor allowedPeerUID:(uid_t)uid {
    if (descriptor < 0) {
        [NSException raise:NSInvalidArgumentException format:@"A listening socket descriptor is required."];
    }
    [self listenOnPort:0 listeningSocket:descriptor allowedPeerUID:uid];
}

- (void)listenOnPort:(NSUInteger)port listeningSocket:(int)descriptor allowedPeerUID:(uid_t)uid {
    NSDictionary<NSString *, NSString *> *environment = SKProcessEnvironment();
    if ([environment[SKManagedListenDescriptorKey] length] > 0) {
        [self runWorkerWithEnvironment:environment];
        return;
    }
    NSUInteger workerCount = [self effectiveWorkerCountWithEnvironment:environment];
    if (workerCount > 1) {
        [self runSupervisorOnPort:port listeningSocket:descriptor allowedPeerUID:uid workerCount:workerCount];
        return;
    }
    // One process: it is both the supervisor and worker 0 of 1.
    [self prepareSingleProcessLifecycle];
    [self installGracefulStopSignals];
    [self serveOnPort:port listeningSocket:descriptor allowedPeerUID:uid inheritedTCPListener:-1 onStarted:nil];
}

- (NSUInteger)effectiveWorkerCountWithEnvironment:(NSDictionary<NSString *, NSString *> *)environment {
    NSUInteger count = self.configuration.workerCount;
    NSString *override = environment[@"SERVERKIT_WORKERS"];
    if (override.length > 0) {
        NSScanner *scanner = [NSScanner scannerWithString:override];
        NSInteger value = 0;
        if (![scanner scanInteger:&value] || !scanner.isAtEnd) {
            [NSException raise:NSInvalidArgumentException format:@"SERVERKIT_WORKERS must be an integer."];
        }
        count = value > 0 ? (NSUInteger)value : 0;
    }
    if (count < 1 || count > 64) {
        [NSException raise:NSInvalidArgumentException format:@"The worker count must be between 1 and 64."];
    }
    return count;
}

- (void)runSupervisorStartHandlers {
    NSArray<SKSupervisorStartHandler> *handlers = nil;
    @synchronized (self.lifecycleLock) {
        handlers = [self.supervisorStartHandlers copy];
    }
    for (SKSupervisorStartHandler handler in handlers) handler(self.environment);
}

- (void)runWorkerStartHandlers {
    NSArray<SKWorkerStartHandler> *handlers = nil;
    @synchronized (self.lifecycleLock) {
        handlers = [self.workerStartHandlers copy];
    }
    for (SKWorkerStartHandler handler in handlers) handler(self.worker);
}

- (void)prepareSingleProcessLifecycle {
    [self runSupervisorStartHandlers];
    self.worker = [[SKWorker alloc] initWithIndex:0 count:1];
    [self runWorkerStartHandlers];
}

- (void)prepareApplicationRuntimeLocked {
    self.didStart = YES;

    // This is the single activation path for both a listening server and the
    // in-process transport used by ServerKitTesting.
    [self.router freeze];
    [self.webSocketRouter freeze];

    SKConfiguration *configuration = [self.configuration copy];
    NSInteger concurrency = MAX(1, configuration.maxConcurrentRequests);
    self.executor = [[SKDispatchExecutor alloc] initWithMaxConcurrentRequests:concurrency];
    self.activeConfiguration = configuration;
    [self prepareAllowedHosts:_activeConfiguration.allowedHosts];
    self.activeMiddleware = [self.middleware copy];
    self.activeWebSocketOriginPolicy = [self.webSocketOriginPolicy copy];
    self.activeErrorHandler = self.errorHandler ?: [SKErrorHandler defaultHandler];
    self.jobs.maxConcurrentJobs = configuration.maxConcurrentJobs;
    self.jobs.maxPendingJobs = configuration.maxPendingJobs;
    self.jobs.defaultMaxRetryAttempts = configuration.maxJobRetryAttempts;
    self.jobs.logJobs = configuration.logJobs;
}

- (void)serveOnPort:(NSUInteger)port
     listeningSocket:(int)descriptor
      allowedPeerUID:(uid_t)uid
inheritedTCPListener:(int)inheritedTCPListener
           onStarted:(nullable dispatch_block_t)onStarted {
    @synchronized (self.lifecycleLock) {
        if (self.didStart) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"Server is already running."];
        }
        if (self.environment.isProduction && self.configuration.allowedHosts.count == 0) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"Production startup requires configuration.allowedHosts to contain at least one trusted hostname."];
        }
        [self prepareApplicationRuntimeLocked];
        SKConfiguration *configuration = self.activeConfiguration;

        SKHTTPServerConfiguration *HTTPConfiguration =
            [SKHTTPServerConfiguration defaultConfiguration];
        HTTPConfiguration.bindAddress = configuration.bindAddress;
        HTTPConfiguration.maxConcurrentConnections = MAX((NSUInteger)1, configuration.maxConcurrentConnections);
        HTTPConfiguration.useEpoll = configuration.useEpoll;
        HTTPConfiguration.enableKeepAlive = configuration.enableKeepAlive;
        HTTPConfiguration.maxKeepAliveRequests = configuration.maxKeepAliveRequests;
        HTTPConfiguration.keepAliveIdleTimeout = configuration.keepAliveIdleTimeout;
        HTTPConfiguration.gracefulShutdownTimeout = configuration.gracefulShutdownTimeout;
        HTTPConfiguration.logOperationalEvents = configuration.logOperationalEvents;
        HTTPConfiguration.listenBacklog = configuration.listenBacklog;
        if (self.worker.count > 1) {
            // Workers share the machine: split the cores between them instead
            // of every worker running a full set of connection queues.
            NSUInteger cores = MAX((NSUInteger)1, [NSProcessInfo processInfo].activeProcessorCount);
            HTTPConfiguration.connectionQueueCount = MAX((NSUInteger)1, (cores + self.worker.count - 1) / self.worker.count);
        }
        HTTPConfiguration.maxRequestTargetBytes = configuration.maxRequestTargetBytes;
        HTTPConfiguration.maxRequestLineBytes = configuration.maxRequestLineBytes;
        HTTPConfiguration.maxRequestHeaderBytes = configuration.maxRequestHeaderBytes;
        HTTPConfiguration.maxRequestHeaderCount = configuration.maxRequestHeaderCount;
        HTTPConfiguration.maxRequestHeaderNameBytes = configuration.maxRequestHeaderNameBytes;
        HTTPConfiguration.maxRequestHeaderValueBytes = configuration.maxRequestHeaderValueBytes;
        HTTPConfiguration.allowedHTTPMethods = configuration.allowedHTTPMethods;
        HTTPConfiguration.maxRequestBodyBytes = configuration.maxRequestBodyBytes;
        HTTPConfiguration.maxAggregateRequestBodyBytes = configuration.maxAggregateRequestBodyBytes;
        HTTPConfiguration.maxUploadChunkBytes = configuration.maxUploadChunkBytes;
        HTTPConfiguration.maxUploadBufferedBytesPerRequest = configuration.maxUploadBufferedBytesPerRequest;
        HTTPConfiguration.maxAggregateUploadBufferedBytes = configuration.maxAggregateUploadBufferedBytes;
        HTTPConfiguration.maxConcurrentStreamingUploads = configuration.maxConcurrentStreamingUploads;
        HTTPConfiguration.maxStreamingRequestBodyBytes = configuration.maxStreamingRequestBodyBytes;
        HTTPConfiguration.uploadAdmissionTimeout = configuration.uploadAdmissionTimeout;
        HTTPConfiguration.uploadReceiveIdleTimeout = configuration.uploadReceiveIdleTimeout;
        HTTPConfiguration.uploadReceiveTotalTimeout = configuration.uploadReceiveTotalTimeout;
        HTTPConfiguration.uploadFinalizationTimeout = configuration.uploadFinalizationTimeout;
        HTTPConfiguration.maxAggregateResponseBytes = configuration.maxAggregateResponseBytes;
        HTTPConfiguration.maxWebSocketMessageBytes = configuration.maxWebSocketMessageBytes;
        HTTPConfiguration.maxWebSocketFragmentsPerMessage = configuration.maxWebSocketFragmentsPerMessage;
        HTTPConfiguration.maxWebSocketQueuedMessagesPerConnection = configuration.maxWebSocketQueuedMessagesPerConnection;
        HTTPConfiguration.maxWebSocketQueuedBytesPerConnection = configuration.maxWebSocketQueuedBytesPerConnection;
        HTTPConfiguration.maxAggregateWebSocketIncomingBytes = configuration.maxAggregateWebSocketIncomingBytes;
        HTTPConfiguration.maxAggregateWebSocketOutgoingBytes = configuration.maxAggregateWebSocketOutgoingBytes;
        HTTPConfiguration.webSocketUpgradeTimeout = configuration.webSocketUpgradeTimeout;
        HTTPConfiguration.webSocketMessageTimeout = configuration.webSocketMessageTimeout;
        HTTPConfiguration.connectionTimeout = configuration.connectionTimeout;
        HTTPConfiguration.requestHeaderTimeout = configuration.requestHeaderTimeout;
        HTTPConfiguration.requestBodyTimeout = configuration.requestBodyTimeout;
        HTTPConfiguration.readTimeout = configuration.requestTimeout;
        HTTPConfiguration.writeTimeout = configuration.requestTimeout;
        HTTPConfiguration.handlerTimeout = configuration.requestTimeout;

        id<SKHTTPServer> HTTPServer =
            [self.httpServerFactory serverWithConfiguration:HTTPConfiguration delegate:self];
        if (HTTPServer == nil) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"The HTTP server factory returned nil."];
        }
        if (self.router.hasStreamingRoutes &&
            (![HTTPServer respondsToSelector:@selector(supportsStreamingRequestBodies)] ||
             !HTTPServer.supportsStreamingRequestBodies)) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"The selected HTTP transport does not support streaming request bodies."];
        }
        self.HTTPServer = HTTPServer;

        NSError *error = nil;
        BOOL started = NO;
        if (inheritedTCPListener >= 0) {
            if ([HTTPServer respondsToSelector:@selector(startWithInheritedTCPListeningSocket:error:)]) {
                started = [HTTPServer startWithInheritedTCPListeningSocket:inheritedTCPListener error:&error];
            } else {
                error = [NSError errorWithDomain:SKHTTPServerErrorDomain code:SKHTTPServerErrorInvalidConfiguration
                                       userInfo:@{NSLocalizedDescriptionKey: @"Transport does not support inherited TCP listeners."}];
            }
        } else if (descriptor >= 0) {
            if ([HTTPServer respondsToSelector:@selector(startWithListeningSocket:allowedPeerUID:error:)]) {
                started = [HTTPServer startWithListeningSocket:descriptor allowedPeerUID:uid error:&error];
            } else {
                error = [NSError errorWithDomain:SKHTTPServerErrorDomain code:SKHTTPServerErrorInvalidConfiguration
                                       userInfo:@{NSLocalizedDescriptionKey: @"Transport does not support inherited Unix listeners."}];
            }
        } else {
            started = [HTTPServer startOnPort:port error:&error];
        }
        if (!started) {
            self.HTTPServer = nil;
            [NSException raise:NSInternalInconsistencyException
                        format:@"Failed to listen on port %lu: %@",
                               (unsigned long)port, error.localizedDescription];
        }
        self.running = YES;
        [self logOperationalEvent:@"app_started" fields:@{
            @"port": [NSString stringWithFormat:@"%lu", (unsigned long)HTTPServer.port],
            @"environment": self.environment.name,
            @"worker": [NSString stringWithFormat:@"%lu/%lu", (unsigned long)self.worker.index,
                        (unsigned long)self.worker.count]
        }];
    }
    id<SKApplicationDelegate> delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(applicationDidFinishLaunching:)]) {
        [delegate applicationDidFinishLaunching:self];
    }
    if (onStarted) onStarted();

    // Block the calling thread until -stop is called. Run the run loop so
    // dispatch sources (e.g. signal handlers) on the main queue still fire.
    while (self.isRunning) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        }
    }
}

#pragma mark - Worker processes

/// Stops gracefully on SIGTERM and SIGINT. Supervisors and workers install
/// this themselves so graceful shutdown never depends on application code.
- (void)installGracefulStopSignals {
    int signals[] = {SIGTERM, SIGINT};
    for (size_t index = 0; index < sizeof(signals) / sizeof(signals[0]); index++) {
        // Set the disposition before creating the source. Libdispatch installs
        // its own handler asynchronously when a signal source is created, so
        // doing this afterwards can overwrite the handler and lose the signal.
        signal(signals[index], SIG_IGN);
        dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)signals[index], 0,
                                                          dispatch_get_main_queue());
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(source, ^{ [weakSelf stop]; });
        dispatch_resume(source);
        [self trackSignalSource:source];
    }
}

- (void)trackSignalSource:(dispatch_source_t)source {
#ifdef __APPLE__
    [self.signalSources addObject:source];
#else
    [self.signalSources addObject:[NSValue valueWithPointer:source]];
#endif
}

#ifndef __APPLE__
- (void)dealloc {
    for (NSValue *value in _signalSources) {
        dispatch_source_t source = value.pointerValue;
        dispatch_source_cancel(source);
        dispatch_release(source);
    }
    if (_supervisorLifeline) dispatch_source_cancel(_supervisorLifeline);
    SKDispatchRelease(_supervisorLifeline);
    SKDispatchRelease(_rollingRestartQueue);
}
#endif

/// Worker side of the control channel: the supervisor holds the other end, so
/// end-of-file means the supervisor is gone and this worker must stop.
- (void)watchSupervisorLifeline:(int)control {
    fcntl(control, F_SETFL, fcntl(control, F_GETFL) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(control, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)control, 0,
                                                      dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        char buffer[64];
        ssize_t count = read(control, buffer, sizeof(buffer));
        if (count > 0 || (count < 0 && (errno == EAGAIN || errno == EINTR))) return;
        typeof(self) strongSelf = weakSelf;
        if (strongSelf.supervisorLifeline) dispatch_source_cancel(strongSelf.supervisorLifeline);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf logOperationalEvent:@"worker_supervisor_lost" fields:@{}];
            [weakSelf stop];
        });
    });
    dispatch_source_set_cancel_handler(source, ^{ close(control); });
    self.supervisorLifeline = source;
    dispatch_resume(source);
}

/// Global middleware only; route-level rate limits are covered by the
/// documentation's per-process state section.
- (void)warnAboutPerWorkerStateIfNeeded {
    if (self.worker.count < 2 || !self.worker.isPrimary) return;
    NSMutableArray *middleware = [NSMutableArray array];
    @synchronized (self.lifecycleLock) {
        [middleware addObjectsFromArray:self.middleware];
    }
    for (id entry in middleware) {
        if ([entry isKindOfClass:[SKRateLimitMiddleware class]]) {
            NSLog(@"ServerKit warning: SKRateLimitMiddleware counts requests per process; with %lu workers "
                  @"each worker enforces its own limit. Rate limit at the reverse proxy for a shared limit.",
                  (unsigned long)self.worker.count);
            return;
        }
    }
}

- (void)runWorkerWithEnvironment:(NSDictionary<NSString *, NSString *> *)environment {
    int listener = [environment[SKManagedListenDescriptorKey] intValue];
    NSString *kind = environment[SKManagedListenKindKey] ?: @"tcp";
    NSInteger index = [environment[@"SERVERKIT_WORKER_INDEX"] integerValue];
    NSInteger count = [environment[@"SERVERKIT_WORKER_COUNT"] integerValue];
    int control = [environment[SKWorkerControlDescriptorKey] length] > 0
        ? [environment[SKWorkerControlDescriptorKey] intValue] : -1;
    if (listener < 3 || fcntl(listener, F_GETFD) < 0 || index < 0 || count < 1 || index >= count) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Invalid worker environment from the ServerKit supervisor."];
    }
    // Keep these descriptors and variables out of anything the app spawns.
    fcntl(listener, F_SETFD, FD_CLOEXEC);
    if (control >= 0) fcntl(control, F_SETFD, FD_CLOEXEC);
    unsetenv(SKManagedListenDescriptorKey.UTF8String);
    unsetenv(SKManagedListenKindKey.UTF8String);
    unsetenv(SKManagedAllowedPeerUIDKey.UTF8String);
    unsetenv(SKWorkerControlDescriptorKey.UTF8String);

    self.worker = [[SKWorker alloc] initWithIndex:(NSUInteger)index count:(NSUInteger)count];
    // The supervisor owns reloads; a hangup sent to the whole process group
    // (a closing terminal) must not kill workers out from under it.
    signal(SIGHUP, SIG_IGN);
    [self installGracefulStopSignals];
    if (control >= 0) [self watchSupervisorLifeline:control];
    [self runWorkerStartHandlers];
    [self warnAboutPerWorkerStateIfNeeded];
    dispatch_block_t ready = ^{
        if (control < 0) return;
        static const char message[] = "READY\n";
        ssize_t written;
        do {
            written = send(control, message, sizeof(message) - 1, SK_SEND_FLAGS);
        } while (written < 0 && errno == EINTR);
    };
    if ([kind isEqualToString:@"unix"]) {
        uid_t peer = (uid_t)[environment[SKManagedAllowedPeerUIDKey] longLongValue];
        [self serveOnPort:0 listeningSocket:listener allowedPeerUID:peer inheritedTCPListener:-1 onStarted:ready];
    } else {
        [self serveOnPort:0 listeningSocket:-1 allowedPeerUID:0 inheritedTCPListener:listener onStarted:ready];
    }
}

- (void)runSupervisorOnPort:(NSUInteger)port
            listeningSocket:(int)descriptor
             allowedPeerUID:(uid_t)uid
                workerCount:(NSUInteger)workerCount {
    @synchronized (self.lifecycleLock) {
        if (self.didStart) {
            [NSException raise:NSInternalInconsistencyException format:@"Server is already running."];
        }
    }
    // As in a single process, these run before startup is locked, so they may
    // register managed resources and shutdown handlers for the supervisor.
    [self runSupervisorStartHandlers];

    SKConfiguration *configuration = nil;
    @synchronized (self.lifecycleLock) {
        if (self.didStart) {
            [NSException raise:NSInternalInconsistencyException format:@"Server is already running."];
        }
        if (self.environment.isProduction && self.configuration.allowedHosts.count == 0) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"Production startup requires configuration.allowedHosts to contain at least one trusted hostname."];
        }
        self.didStart = YES;
        self.supervisor = YES;
        configuration = [self.configuration copy];
        self.activeConfiguration = configuration;
    }

    // Open the listener once; every worker inherits it as descriptor 3.
    NSString *kind = descriptor >= 0 ? @"unix" : @"tcp";
    int listener = -1;
    NSError *error = nil;
    if (descriptor >= 0) {
        listener = fcntl(descriptor, F_DUPFD_CLOEXEC, 3);
    } else {
        listener = SKHTTPCreateTCPListeningSocket(configuration.bindAddress, port, configuration.listenBacklog, &error);
    }
    if (listener < 0) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"Failed to listen on port %lu: %@", (unsigned long)port,
                           error.localizedDescription ?: @"cannot duplicate the inherited listener"];
    }
    self.sharedListener = listener;

    NSString *executable = SKCurrentExecutablePath();
    if (executable.length == 0) {
        close(listener);
        [NSException raise:NSInternalInconsistencyException format:@"Cannot determine this executable's path."];
    }
    NSArray<NSString *> *processArguments = [[NSProcessInfo processInfo] arguments];
    NSArray<NSString *> *arguments = processArguments.count > 1
        ? [processArguments subarrayWithRange:NSMakeRange(1, processArguments.count - 1)] : @[];
    SKProcessManagerConfiguration *managerConfiguration =
        [SKProcessManagerConfiguration configurationWithExecutablePath:executable arguments:arguments];
    NSMutableDictionary<NSString *, NSString *> *workerEnvironment = [@{
        SKManagedListenDescriptorKey: @"3",
        SKManagedListenKindKey: kind
    } mutableCopy];
    if (descriptor >= 0) {
        workerEnvironment[SKManagedAllowedPeerUIDKey] = [NSString stringWithFormat:@"%u", (unsigned int)uid];
    }
    managerConfiguration.environment = workerEnvironment;
    managerConfiguration.workerCount = workerCount;
    managerConfiguration.inheritedDescriptors = @[@(listener)];
    managerConfiguration.providesWorkerControlChannel = YES;
    managerConfiguration.prefixesWorkerOutput = YES;
    managerConfiguration.restartPolicy = SKProcessRestartPolicyAlways;
    managerConfiguration.gracefulShutdownTimeout = configuration.gracefulShutdownTimeout + 1.0;
    managerConfiguration.logProcessLifecycle = configuration.logOperationalEvents;
    SKProcessManager *manager = [[SKProcessManager alloc] initWithConfiguration:managerConfiguration];
    __weak typeof(self) weakSelf = self;
    manager.restartCircuitOpenedHandler = ^(NSString *identifier) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) strongSelf = weakSelf;
            NSLog(@"ServerKit supervisor: %@ keeps failing; stopping all workers.", identifier);
            strongSelf.supervisorFailed = YES;
            [strongSelf stop];
        });
    };
    self.processManager = manager;
    [self installGracefulStopSignals];
    [self installRollingRestartSignal];

    NSError *startError = nil;
    if (![manager startWithError:&startError]) {
        close(listener);
        self.sharedListener = -1;
        [NSException raise:NSInternalInconsistencyException
                    format:@"Failed to start worker processes: %@", startError.localizedDescription];
    }
    @synchronized (self.lifecycleLock) {
        self.running = YES;
    }
    NSUInteger boundPort = port;
    struct sockaddr_storage address;
    memset(&address, 0, sizeof(address));
    socklen_t addressLength = sizeof(address);
    if (descriptor < 0 && getsockname(listener, (struct sockaddr *)&address, &addressLength) == 0) {
        if (address.ss_family == AF_INET) boundPort = ntohs(((struct sockaddr_in *)&address)->sin_port);
        if (address.ss_family == AF_INET6) boundPort = ntohs(((struct sockaddr_in6 *)&address)->sin6_port);
    }
    [self logOperationalEvent:@"supervisor_started" fields:@{
        @"port": descriptor >= 0 ? @"inherited-unix" : [NSString stringWithFormat:@"%lu", (unsigned long)boundPort],
        @"workers": [NSString stringWithFormat:@"%lu", (unsigned long)workerCount],
        @"environment": self.environment.name
    }];
    NSTimeInterval readinessTimeout = managerConfiguration.readinessTimeout;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL ready = [manager waitForReadyWorkerCount:workerCount timeout:readinessTimeout];
        [weakSelf logOperationalEvent:ready ? @"workers_ready" : @"workers_not_ready" fields:@{
            @"ready": [NSString stringWithFormat:@"%lu", (unsigned long)manager.readyWorkerCount],
            @"workers": [NSString stringWithFormat:@"%lu", (unsigned long)workerCount]
        }];
    });

    while (self.isRunning) {
        @autoreleasepool {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        }
    }
    if (self.supervisorFailed) {
        // A worker exceeded its restart budget: report failure to the outer
        // service manager instead of serving with missing capacity.
        exit(1);
    }
}

/// SIGHUP replaces every worker one at a time (for example after deploying a
/// new build) while the shared listener keeps accepting connections.
- (void)installRollingRestartSignal {
    signal(SIGHUP, SIG_IGN);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGHUP, 0,
                                                      dispatch_get_main_queue());
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        typeof(self) strongSelf = weakSelf;
        SKProcessManager *manager = strongSelf.processManager;
        if (manager == nil) return;
        dispatch_async(strongSelf.rollingRestartQueue, ^{
            [weakSelf logOperationalEvent:@"rolling_restart_started" fields:@{}];
            NSError *error = nil;
            BOOL succeeded = [manager performRollingRestartWithError:&error];
            [weakSelf logOperationalEvent:succeeded ? @"rolling_restart_completed" : @"rolling_restart_failed"
                                   fields:succeeded ? @{} : @{ @"error": error.localizedDescription ?: @"" }];
        });
    });
    dispatch_resume(source);
    [self trackSignalSource:source];
}

- (void)stopSupervisor {
    SKConfiguration *configuration = nil;
    SKProcessManager *manager = nil;
    int listener = -1;
    @synchronized (self.lifecycleLock) {
        if (self.shutdownStarted) return;
        self.shutdownStarted = YES;
        configuration = self.activeConfiguration ?: self.configuration;
        manager = self.processManager;
        listener = self.sharedListener;
        self.sharedListener = -1;
    }
    [self logOperationalEvent:@"supervisor_shutdown_started" fields:@{}];
    // Workers drain their own requests within their graceful timeout.
    [manager stop];
    if (listener >= 0) close(listener);
    [self runShutdownHandlersWithTimeout:configuration.gracefulShutdownTimeout];
    [self logOperationalEvent:@"supervisor_shutdown_completed" fields:@{}];
    @synchronized (self.lifecycleLock) {
        self.running = NO;
    }
}

- (void)stop {
    if (self.isSupervisor) {
        [self stopSupervisor];
        return;
    }
    SKConfiguration *configuration = nil;
    id<SKHTTPServer> HTTPServer = nil;
    @synchronized (self.lifecycleLock) {
        if (!self.didStart || self.shutdownStarted) {
            return;
        }
        self.shutdownStarted = YES;
        configuration = self.activeConfiguration ?: self.configuration;
        HTTPServer = self.HTTPServer;
        self.HTTPServer = nil;
    }
    id<SKApplicationDelegate> delegate = self.delegate;
    if (!self.inProcessTesting && [delegate respondsToSelector:@selector(applicationWillTerminate:)]) {
        [delegate applicationWillTerminate:self];
    }
    [self logOperationalEvent:@"app_shutdown_started" fields:@{
        @"timeout": [NSString stringWithFormat:@"%.3f", configuration.gracefulShutdownTimeout]
    }];
    NSTimeInterval deadline = SKMonotonicTime() + configuration.gracefulShutdownTimeout;
    [HTTPServer stop];
    [self.jobs shutdown];
    BOOL jobsDrained = [self.jobs waitUntilAllJobsAreFinishedWithTimeout:MAX(0, deadline - SKMonotonicTime())];
    NSUInteger resourcesClosed = [self runShutdownHandlersWithTimeout:MAX(0, deadline - SKMonotonicTime())];
    [self logOperationalEvent:@"app_shutdown_completed" fields:@{
        @"jobs_drained": jobsDrained ? @"true" : @"false",
        @"resources_closed": [NSString stringWithFormat:@"%lu", (unsigned long)resourcesClosed]
    }];
    @synchronized (self.lifecycleLock) {
        self.running = NO;
    }
}

#pragma mark - ServerKitTesting support

// Deliberately not declared by ServerKit's public headers. ServerKitTesting
// declares this narrow SPI privately and turns transport responses into its
// public SKTestResponse type.
- (void)sk_prepareForInProcessTesting {
    @synchronized (self.lifecycleLock) {
        if (self.inProcessTesting) {
            if (self.shutdownStarted) {
                [NSException raise:NSInternalInconsistencyException
                            format:@"This application test session has already stopped."];
            }
            return;
        }
        if (self.didStart) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"In-process requests must be made before the application starts listening."];
        }
    }

    [self prepareSingleProcessLifecycle];

    @synchronized (self.lifecycleLock) {
        if (self.environment.isProduction && self.configuration.allowedHosts.count == 0) {
            [NSException raise:NSInternalInconsistencyException
                        format:@"Production startup requires configuration.allowedHosts to contain at least one trusted hostname."];
        }
        [self prepareApplicationRuntimeLocked];
        self.inProcessTesting = YES;
    }
}

- (void)sk_performInProcessRequest:(SKHTTPRequest *)request
                        completion:(SKHTTPResponseCompletion)completion {
    if (request == nil || completion == nil) {
        [NSException raise:NSInvalidArgumentException
                    format:@"An in-process request and completion are required."];
    }
    [self sk_prepareForInProcessTesting];
    [self HTTPServer:(id<SKHTTPServer>)self didReceiveRequest:request completion:completion];
}

- (void)HTTPServer:(id<SKHTTPServer>)server
 didReceiveRequest:(SKHTTPRequest *)HTTPRequest
        completion:(SKHTTPResponseCompletion)completion {
    SKConfiguration *configuration = _activeConfiguration;
    NSString *target = HTTPRequest.target;
    NSString *method = HTTPRequest.method;
    // Custom transports must receive the same path policy as the default transport, before
    // query parsing, route selection, middleware, or application work.
    if (target.length > configuration.maxRequestTargetBytes) {
        completion([SKHTTPResponse text:@"Request target is too long." statusCode:414]);
        return;
    }
    __attribute__((objc_precise_lifetime)) SKHTTPRequest *owner = HTTPRequest;
    const SKVerifiedPath *verified = object_getClass(owner) == [SKHTTPRequest class]
        ? [owner sk_verifiedPath] : NULL;
    if (!verified && ![SKHTTPRequest isValidRequestTarget:target method:method]) {
        completion([SKHTTPResponse text:@"Bad Request" statusCode:400]);
        return;
    }
    NSTimeInterval startedAt = [NSDate timeIntervalSinceReferenceDate];
    unsigned long long requestID = [self nextOperationalRequestID];
    NSRange querySeparator = verified
        ? (verified->length == target.length ? NSMakeRange(NSNotFound, 0) : NSMakeRange(verified->length, 1))
        : [target rangeOfString:@"?"];
    NSString *path = querySeparator.location == NSNotFound
                       ? target
                       : [target substringToIndex:querySeparator.location];
    NSString *query = querySeparator.location == NSNotFound
                        ? @""
                        : [target substringFromIndex:querySeparator.location + 1];
    if (verified ? SKVerifiedPathIsReserved(verified, path) : SKPathIsUniversallyReserved(path)) {
        completion([SKHTTPResponse text:@"Not Found" statusCode:404]);
        return;
    }
    NSDictionary *headers = HTTPRequest.headers;
    SKRequestOrigin origin = SKResolveOrigin(HTTPRequest.remoteAddress, headers, configuration.trustedProxyAddresses);
    NSString *host = origin.host;
    NSString *remoteAddress = origin.remoteAddress;
    NSString *clientAddress = SKClientAddress(&origin, headers);
    NSString *scheme = origin.scheme;

    if ((host.length > 0 && !origin.normalizedHost) || scheme.length == 0) {
        SKRequest *request = [[SKRequest alloc] initWithMethod:method
                                                          path:path
                                                pathParameters:@{}
                                               queryParameters:@{}
                                                       headers:headers
                                                          host:host
                                                 remoteAddress:remoteAddress
                                                 clientAddress:clientAddress
                                                        scheme:scheme
                                                          body:HTTPRequest.body
                                                      deadline:[NSDate dateWithTimeIntervalSinceReferenceDate:startedAt + configuration.requestTimeout]];
        [request sk_prepareParametersForRoute:nil query:query];
        [self logOperationalEvent:@"request_rejected" fields:@{
            @"request_id": [NSString stringWithFormat:@"%llu", requestID],
            @"reason": scheme.length == 0 ? @"invalid_forwarded_proto" : @"invalid_host",
            @"host": host ?: @"",
            @"remote": remoteAddress
        }];
        SKResponse *response = [SKResponse text:@"Bad Request" status:400];
        [self logRequest:request response:response startedAt:startedAt requestID:requestID];
        completion([self HTTPResponseFromResponse:response]);
        return;
    }
    if (![self allowsNormalizedHost:origin.normalizedHost]) {
        SKRequest *request = [[SKRequest alloc] initWithMethod:method
                                                          path:path
                                                pathParameters:@{}
                                               queryParameters:@{}
                                                       headers:headers
                                                          host:host
                                                 remoteAddress:remoteAddress
                                                 clientAddress:clientAddress
                                                        scheme:scheme
                                                          body:HTTPRequest.body
                                                      deadline:[NSDate dateWithTimeIntervalSinceReferenceDate:startedAt + configuration.requestTimeout]];
        [request sk_prepareParametersForRoute:nil query:query];
        [self logOperationalEvent:@"request_rejected" fields:@{
            @"request_id": [NSString stringWithFormat:@"%llu", requestID],
            @"reason": @"host_not_allowed",
            @"host": host ?: @"",
            @"remote": remoteAddress
        }];
        SKResponse *response = [SKResponse text:@"Misdirected Request" status:421];
        [self logRequest:request response:response startedAt:startedAt requestID:requestID];
        completion([self HTTPResponseFromResponse:response]);
        return;
    }

    SKRoute *route = verified ? [_router sk_routeForVerifiedPath:verified]
                              : [_router routeForMethod:method path:path parameters:nil];
    static NSDictionary *empty;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ empty = @{}; });
    SKRequest *request = [[SKRequest alloc] initWithMethod:method
                                                      path:path
                                            pathParameters:empty
                                           queryParameters:empty
                                                   headers:headers
                                                      host:host
                                             remoteAddress:remoteAddress
                                             clientAddress:clientAddress
                                                    scheme:scheme
                                                      body:HTTPRequest.body
                                                  deadline:[NSDate distantFuture]];
    [request sk_setDeadlineTime:startedAt + configuration.requestTimeout];
    [request sk_prepareParametersForRoute:route query:query];

    __block atomic_bool didComplete = false;
    SKRouteCompletion finish = ^(SKResponse *response) {
        if (atomic_exchange_explicit(&didComplete, true, memory_order_relaxed)) return;
        if (response == nil) {
            response = [self responseForRequest:request kind:SKErrorKindInternal exception:nil];
        }
        [self logRequest:request response:response startedAt:startedAt requestID:requestID];
        completion([self HTTPResponseFromResponse:response]);
    };
    void (^work)(void) = ^{
        @autoreleasepool {
            @try {
                if (self.activeConfiguration.rejectMalformedJSONRequests &&
                    request.jsonBodyError != nil) {
                    finish([self responseForRequest:request kind:SKErrorKindBadRequest exception:nil]);
                } else {
                    [self executeRoute:route request:request completion:finish];
                }
            } @catch (NSException *exception) {
                [self logOperationalEvent:@"request_exception" fields:@{
                    @"request_id": [NSString stringWithFormat:@"%llu", requestID],
                    @"exception": exception.name ?: @"",
                    @"reason": exception.reason ?: @""
                }];
                finish([self responseForRequest:request kind:SKErrorKindInternal exception:exception]);
            }
        }
    };
    if (![self.executor trySubmit:work]) {
        SKResponse *response = [self responseForRequest:request
                                                   kind:SKErrorKindServiceUnavailable
                                              exception:nil];
        [self logRequest:request response:response startedAt:startedAt requestID:requestID];
        completion([self HTTPResponseFromResponse:response]);
    }
}

// Request callbacks only validate, route, and hand application work to the
// executor, so the transport may run them on its connection queues.
- (BOOL)HTTPServerShouldInvokeRequestCallbacksInline:(id<SKHTTPServer>)server {
    (void)server;
    return YES;
}

- (BOOL)sk_buffersAllRequests {
    return object_getClass(self) == [SKApplication class] && !_router.hasStreamingRoutes;
}

// Only streaming routes need the admission step; everything else is buffered
// within the configured limits and fully validated when the request arrives.
- (BOOL)HTTPServer:(id<SKHTTPServer>)server shouldAdmitRequestHeaders:(SKHTTPRequest *)request {
    (void)server;
    if (!_router.hasStreamingRoutes) return NO;
    return [request.method isEqualToString:@"POST"] || [request.method isEqualToString:@"PUT"];
}

- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveRequestHeaders:(SKHTTPRequest *)HTTPRequest
        completion:(SKHTTPRequestBodyAdmissionCompletion)completion {
    (void)server;
    SKConfiguration *configuration = _activeConfiguration;
    NSString *target = HTTPRequest.target;
    NSString *method = HTTPRequest.method;
    if (HTTPRequest.bodyMode != SKHTTPRequestBodyModeStreaming ||
        target.length > configuration.maxRequestTargetBytes ||
        ![SKHTTPRequest isValidRequestTarget:target method:method]) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Bad Request" statusCode:400]);
        return;
    }

    NSRange separator = [target rangeOfString:@"?"];
    NSString *path = separator.location == NSNotFound ? target
        : [target substringToIndex:separator.location];
    NSString *query = separator.location == NSNotFound ? @""
        : [target substringFromIndex:separator.location + 1];
    if (SKPathIsUniversallyReserved(path)) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Not Found" statusCode:404]);
        return;
    }
    NSDictionary *headers = HTTPRequest.headers;
    SKRequestOrigin origin = SKResolveOrigin(HTTPRequest.remoteAddress, headers, configuration.trustedProxyAddresses);
    NSString *host = origin.host;
    NSString *remoteAddress = origin.remoteAddress;
    NSString *scheme = origin.scheme;
    if ((host.length > 0 && !origin.normalizedHost) || scheme.length == 0) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Bad Request" statusCode:400]);
        return;
    }
    if (![self allowsNormalizedHost:origin.normalizedHost]) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Misdirected Request" statusCode:421]);
        return;
    }

    SKRoute *route = [_router routeForMethod:method path:path parameters:nil];
    NSString *incomingContentType = [[SKHeaderValue(headers, @"Content-Type")
        componentsSeparatedByString:@";"].firstObject
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if (route == nil && [incomingContentType isEqualToString:@"application/octet-stream"] &&
        ([method isEqualToString:@"POST"] || [method isEqualToString:@"PUT"])) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Not Found" statusCode:404]);
        return;
    }
    if (route == nil || route.bodyMode != SKRouteBodyModeStreaming) {
        completion(SKHTTPRequestBodyAdmissionBuffer, nil, 0, nil);
        return;
    }

    NSString *contentLength = SKHeaderValue(headers, @"Content-Length");
    if (contentLength.length == 0) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Length Required" statusCode:411]);
        return;
    }
    if (![incomingContentType isEqualToString:@"application/octet-stream"]) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Unsupported Media Type" statusCode:415]);
        return;
    }
    if (HTTPRequest.declaredBodyLength > configuration.maxStreamingRequestBodyBytes) {
        completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                   [SKHTTPResponse text:@"Payload Too Large" statusCode:413]);
        return;
    }

    NSArray *middleware = [self.activeMiddleware arrayByAddingObjectsFromArray:route.middleware];
    for (id entry in middleware) {
        if ([entry respondsToSelector:@selector(supportsStreamingRequestBodies)] &&
            ![entry supportsStreamingRequestBodies]) {
            completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                       [SKHTTPResponse text:@"Streaming route uses body-dependent middleware." statusCode:500]);
            return;
        }
    }

    NSTimeInterval startedAt = [NSDate timeIntervalSinceReferenceDate];
    unsigned long long requestID = [self nextOperationalRequestID];
    SKRequest *request = [[SKRequest alloc]
        initStreamingWithMethod:method path:path pathParameters:@{}
        queryParameters:@{} headers:headers
        host:host remoteAddress:remoteAddress
        clientAddress:SKClientAddress(&origin, headers)
        scheme:scheme declaredBodyLength:HTTPRequest.declaredBodyLength
        deadline:[NSDate dateWithTimeIntervalSinceReferenceDate:startedAt + configuration.uploadReceiveTotalTimeout]];
    [request sk_prepareParametersForRoute:route query:query];

    NSObject *gate = [[NSObject alloc] init];
    __block BOOL pipelineCompleted = NO;
    __block BOOL admitted = NO;
    __block __weak SKApplicationUploadReceiverAdapter *adapter = nil;
    SKRouteCompletion pipelineCompletion = ^(SKResponse *response) {
        BOOL shouldFinishTransport = NO;
        SKApplicationUploadReceiverAdapter *currentAdapter = nil;
        @synchronized (gate) {
            if (pipelineCompleted) return;
            pipelineCompleted = YES;
            shouldFinishTransport = admitted;
            currentAdapter = adapter;
        }
        SKResponse *effective = response ?: [self responseForRequest:request
                                                                 kind:SKErrorKindInternal
                                                            exception:nil];
        [self logRequest:request response:effective startedAt:startedAt requestID:requestID];
        if (shouldFinishTransport) {
            SKHTTPRequestBodyFinishCompletion finish = currentAdapter.transportCompletion;
            if (finish) finish([self HTTPResponseFromResponse:effective]);
        } else {
            completion(SKHTTPRequestBodyAdmissionReject, nil, 0,
                       [self HTTPResponseFromResponse:effective]);
        }
    };

    void (^work)(void) = ^{
        @autoreleasepool {
            @try {
                void (^admit)(id<SKUploadReceiver>, unsigned long long, SKRouteCompletion) =
                    ^(id<SKUploadReceiver> receiver, unsigned long long maximumBodyBytes,
                      SKRouteCompletion finalCompletion) {
                    if (receiver == nil || maximumBodyBytes == 0) {
                        finalCompletion([SKResponse text:@"Invalid upload admission" status:500]);
                        return;
                    }
                    unsigned long long effectiveLimit = MIN(maximumBodyBytes,
                        self.activeConfiguration.maxStreamingRequestBodyBytes);
                    if (HTTPRequest.declaredBodyLength > effectiveLimit) {
                        @try {
                            [receiver cancelWithError:[NSError errorWithDomain:SKHTTPServerErrorDomain code:413
                                userInfo:@{NSLocalizedDescriptionKey: @"Declared upload length exceeds the admitted limit."}]];
                        } @catch (__unused NSException *exception) {}
                        finalCompletion([SKResponse text:@"Payload Too Large" status:413]);
                        return;
                    }
                    SKApplicationUploadReceiverAdapter *acceptedAdapter =
                        [[SKApplicationUploadReceiverAdapter alloc] init];
                    acceptedAdapter.receiver = receiver;
                    acceptedAdapter.request = request;
                    acceptedAdapter.pipelineCompletion = finalCompletion;
                    @synchronized (gate) {
                        adapter = acceptedAdapter;
                        admitted = YES;
                    }
                    completion(SKHTTPRequestBodyAdmissionStream, acceptedAdapter,
                               effectiveLimit, nil);
                };
                [self executeStreamingMiddlewareAtIndex:0 middleware:middleware route:route
                                                request:request admission:admit completion:pipelineCompletion];
            } @catch (NSException *exception) {
                pipelineCompletion([self responseForRequest:request kind:SKErrorKindInternal exception:exception]);
            }
        }
    };
    if (![self.executor trySubmit:work]) {
        pipelineCompletion([self responseForRequest:request kind:SKErrorKindServiceUnavailable exception:nil]);
    }
}

- (void)HTTPServer:(id<SKHTTPServer>)server
didReceiveWebSocketUpgrade:(SKHTTPRequest *)HTTPRequest
        completion:(SKWebSocketUpgradeCompletion)completion {
    SKConfiguration *configuration = _activeConfiguration;
    NSString *target = HTTPRequest.target;
    NSString *method = HTTPRequest.method;
    if (target.length > configuration.maxRequestTargetBytes ||
        ![SKHTTPRequest isValidRequestTarget:target method:method]) {
        completion(NO, nil, [SKHTTPResponse text:@"Bad Request" statusCode:400]);
        return;
    }
    NSRange separator = [target rangeOfString:@"?"];
    NSString *path = separator.location == NSNotFound ? target : [target substringToIndex:separator.location];
    NSString *query = separator.location == NSNotFound ? @"" : [target substringFromIndex:separator.location + 1];
    if (SKPathIsUniversallyReserved(path)) {
        completion(NO, nil, [SKHTTPResponse text:@"Not Found" statusCode:404]);
        return;
    }
    NSDictionary *headers = HTTPRequest.headers;
    SKRequestOrigin origin = SKResolveOrigin(HTTPRequest.remoteAddress, headers, configuration.trustedProxyAddresses);
    NSString *host = origin.host;
    NSString *remoteAddress = origin.remoteAddress;
    NSString *scheme = origin.scheme;
    if (!origin.normalizedHost || scheme.length == 0 || ![self allowsNormalizedHost:origin.normalizedHost]) {
        completion(NO, nil, [SKHTTPResponse text:@"Forbidden" statusCode:403]);
        return;
    }

    SKApplicationWebSocketRoute *matched = (SKApplicationWebSocketRoute *)
        [self.webSocketRouter routeForMethod:@"WS" path:path parameters:nil];
    if (!matched) {
        completion(NO, nil, [SKHTTPResponse text:@"Not Found" statusCode:404]);
        return;
    }
    SKRequest *request = [[SKRequest alloc] initWithMethod:@"GET" path:path pathParameters:@{}
                                           queryParameters:@{}
                                                   headers:headers host:host remoteAddress:remoteAddress
                                             clientAddress:SKClientAddress(&origin, headers)
                                                    scheme:scheme body:[NSData data]
                                                  deadline:[[NSDate date] dateByAddingTimeInterval:configuration.requestTimeout]];
    [request sk_prepareParametersForRoute:matched query:query];
    if (self.activeWebSocketOriginPolicy != nil &&
        [request headerValueForName:@"Origin"].length > 0 &&
        ![self.activeWebSocketOriginPolicy allowsOriginHeaderForRequest:request]) {
        completion(NO, nil, [SKHTTPResponse text:@"Forbidden" statusCode:403]);
        return;
    }
    SKApplicationWebSocketSession *session = [[SKApplicationWebSocketSession alloc] init];
    session.route = matched;
    session.request = request;
    NSValue *requestKey = [NSValue valueWithNonretainedObject:HTTPRequest];
    void (^accept)(BOOL, NSString *, SKResponse *) = ^(BOOL accepted, NSString *subprotocol, SKResponse *rejection) {
        if (accepted) {
            [self.webSocketLock lock];
            self.pendingWebSocketSessions[requestKey] = session;
            [self.webSocketLock unlock];
        }
        completion(accepted, subprotocol,
                   rejection ? [self HTTPResponseFromResponse:rejection] : nil);
    };
    if (!matched.onUpgrade) {
        accept(YES, nil, nil);
        return;
    }
    if (![self.executor trySubmit:^{
        @try {
            matched.onUpgrade(request, accept);
        } @catch (NSException *exception) {
            accept(NO, nil, [self responseForRequest:request kind:SKErrorKindInternal exception:exception]);
        }
    }]) {
        accept(NO, nil, [self responseForRequest:request kind:SKErrorKindServiceUnavailable exception:nil]);
    }
}

- (void)HTTPServer:(id<SKHTTPServer>)server
  webSocketDidOpen:(SKWebSocket *)webSocket
            request:(SKHTTPRequest *)HTTPRequest {
    NSValue *key = [NSValue valueWithNonretainedObject:HTTPRequest];
    [self.webSocketLock lock];
    SKApplicationWebSocketSession *session = self.pendingWebSocketSessions[key];
    [self.pendingWebSocketSessions removeObjectForKey:key];
    if (session) self.webSocketSessions[webSocket.identifier] = session;
    [self.webSocketLock unlock];
    if (!session) {
        [webSocket closeWithCode:1008 reason:@"No authorized WebSocket session"];
        return;
    }
    if (session.route.onOpen && ![self.executor trySubmit:^{
        session.route.onOpen(session.request, webSocket);
    }]) {
        [webSocket closeWithCode:1013 reason:@"Application is busy"];
    }
}

- (void)HTTPServer:(id<SKHTTPServer>)server
 webSocketUpgradeDidCancelForRequest:(SKHTTPRequest *)HTTPRequest {
    NSValue *key = [NSValue valueWithNonretainedObject:HTTPRequest];
    [self.webSocketLock lock];
    [self.pendingWebSocketSessions removeObjectForKey:key];
    [self.webSocketLock unlock];
}

- (void)HTTPServer:(id<SKHTTPServer>)server
         webSocket:(SKWebSocket *)webSocket
 didReceiveMessage:(SKWebSocketMessage *)message
        completion:(SKWebSocketMessageCompletion)completion {
    [self.webSocketLock lock];
    SKApplicationWebSocketSession *session = self.webSocketSessions[webSocket.identifier];
    [self.webSocketLock unlock];
    if (!session) { completion(); return; }
    if (![self.executor trySubmit:^{
        @try {
            session.route.onMessage(session.request, webSocket, message, completion);
        } @catch (NSException *exception) {
            [webSocket closeWithCode:1011 reason:@"Application handler failed"];
            completion();
        }
    }]) {
        [webSocket closeWithCode:1013 reason:@"Application is busy"];
        completion();
    }
}

- (void)HTTPServer:(id<SKHTTPServer>)server
 webSocketDidClose:(SKWebSocket *)webSocket
              code:(NSUInteger)code
            reason:(NSString *)reason {
    [self.webSocketLock lock];
    SKApplicationWebSocketSession *session = self.webSocketSessions[webSocket.identifier];
    [self.webSocketSessions removeObjectForKey:webSocket.identifier];
    [self.webSocketLock unlock];
    if (session.route.onClose) {
        [self.executor submit:^{ session.route.onClose(session.request, code, reason); }];
    }
}

- (void)executeRoute:(SKRoute *)route
              request:(SKRequest *)request
           completion:(SKRouteCompletion)completion {
    NSArray<id<SKMiddleware>> *middleware = _activeMiddleware;
    NSArray<id<SKMiddleware>> *local = route.middleware;
    if (!middleware.count) middleware = local;
    else if (local.count) middleware = [middleware arrayByAddingObjectsFromArray:local];
    [self executeMiddlewareAtIndex:0 middleware:middleware route:route request:request
                        completion:completion];
}

- (void)executeMiddlewareAtIndex:(NSUInteger)index
                      middleware:(NSArray<id<SKMiddleware>> *)middleware
                           route:(SKRoute *)route
                         request:(SKRequest *)request
                      completion:(SKRouteCompletion)completion {
    if (index >= middleware.count) {
        if (route == nil) {
            completion([self responseForRequest:request kind:SKErrorKindNotFound exception:nil]);
            return;
        }
        route.asyncHandler(request, completion);
        return;
    }

    id<SKMiddleware> entry = middleware[index];
    // Own escaping callbacks before handing them to middleware or a handler.
    // On libobjc2 a generic retain of a stack block can lose the heap copy.
    SKAsyncNext next = ^(SKRequest *nextRequest, SKRouteCompletion nextCompletion) {
        [self executeMiddlewareAtIndex:index + 1 middleware:middleware route:route
                               request:nextRequest completion:nextCompletion];
    };
    [entry interceptRequest:request nextAsync:next completion:completion];
}

- (void)executeStreamingMiddlewareAtIndex:(NSUInteger)index
                               middleware:(NSArray *)middleware
                                    route:(SKRoute *)route
                                  request:(SKRequest *)request
                                admission:(void (^)(id<SKUploadReceiver>, unsigned long long,
                                                    SKRouteCompletion))admission
                               completion:(SKRouteCompletion)completion {
    if (index >= middleware.count) {
        NSObject *gate = [[NSObject alloc] init];
        __block BOOL completed = NO;
        SKStreamingRouteAdmissionCompletion accept = ^(SKResponse *rejection, id<SKUploadReceiver> receiver,
                                                       unsigned long long maximumBodyBytes) {
            @synchronized (gate) {
                if (completed) return;
                completed = YES;
            }
            if (rejection != nil || receiver == nil) {
                completion(rejection ?: [SKResponse text:@"Invalid upload admission" status:500]);
                return;
            }
            admission(receiver, maximumBodyBytes, completion);
        };
        route.streamingHandler(request, accept);
        return;
    }

    id<SKMiddleware> entry = middleware[index];
    SKAsyncNext next = ^(SKRequest *nextRequest, SKRouteCompletion nextCompletion) {
        [self executeStreamingMiddlewareAtIndex:index + 1 middleware:middleware route:route
                                        request:nextRequest admission:admission
                                     completion:nextCompletion];
    };
    [entry interceptRequest:request nextAsync:next completion:completion];
}

- (SKResponse *)responseForRequest:(SKRequest *)request
                              kind:(SKErrorKind)kind
                         exception:(NSException *)exception {
    @try {
        return [self.activeErrorHandler responseForRequest:request kind:kind exception:exception];
    } @catch (NSException *handlerException) {
        [self logOperationalEvent:@"error_handler_failed" fields:@{
            @"exception": handlerException.name ?: @"",
            @"reason": handlerException.reason ?: @""
        }];
        return [SKResponse text:@"Internal Server Error" status:500];
    }
}

// Compile the frozen configuration once. Only an unconfigured allowlist
// permits every host. A nonempty set of invalid patterns must deny all.
- (void)prepareAllowedHosts:(NSSet<NSString *> *)patterns {
    if (!patterns.count) return;
    NSMutableSet *exact = [NSMutableSet set];
    NSMutableArray *suffixes = [NSMutableArray array];
    for (NSString *pattern in patterns) {
        BOOL wildcard = [pattern hasPrefix:@"*."];
        NSString *name = SKNormalizedHostForAuthorization(wildcard ? [pattern substringFromIndex:2] : pattern);
        if (!name) continue;
        if (wildcard) [suffixes addObject:[@"." stringByAppendingString:name]];
        else [exact addObject:name];
    }
    self.allowedExactHosts = exact;
    self.allowedHostSuffixes = suffixes;
}

- (BOOL)allowsNormalizedHost:(NSString *)host {
    if (!_allowedExactHosts) return YES;
    if (!host) return NO;
    if ([_allowedExactHosts containsObject:host]) return YES;
    for (NSString *suffix in _allowedHostSuffixes) {
        if (host.length > suffix.length && [host hasSuffix:suffix]) return YES;
    }
    return NO;
}

- (unsigned long long)nextOperationalRequestID {
    return atomic_fetch_add_explicit(&_nextRequestID, 1, memory_order_relaxed) + 1;
}

- (void)logOperationalEvent:(NSString *)event fields:(NSDictionary<NSString *, NSString *> *)fields {
    SKConfiguration *configuration = self.activeConfiguration ?: self.configuration;
    if (!configuration.logOperationalEvents) {
        return;
    }
    NSMutableString *line = [NSMutableString stringWithFormat:@"ServerKit event=%@", event];
    NSArray<NSString *> *keys = [fields.allKeys sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *key in keys) {
        [line appendFormat:@" %@=\"%@\"", key, SKLogEscapedValue(fields[key])];
    }
    NSLog(@"%@", line);
}

- (NSUInteger)runShutdownHandlersWithTimeout:(NSTimeInterval)timeout {
    NSArray<SKShutdownHandler> *handlers = [self.shutdownHandlers copy];
    NSTimeInterval deadline = SKMonotonicTime() + timeout;
    NSUInteger completed = 0;
    for (NSInteger index = (NSInteger)handlers.count - 1; index >= 0; index -= 1) {
        SKShutdownHandler handler = handlers[(NSUInteger)index];
        @try {
            handler(MAX(0, deadline - SKMonotonicTime()));
            completed += 1;
        } @catch (NSException *exception) {
            [self logOperationalEvent:@"shutdown_handler_failed" fields:@{
                @"exception": exception.name ?: @"",
                @"reason": exception.reason ?: @""
            }];
        }
    }
    return completed;
}

- (void)logRequest:(SKRequest *)request
          response:(SKResponse *)response
         startedAt:(NSTimeInterval)startedAt
         requestID:(unsigned long long)requestID {
    if (!_activeConfiguration.logRequests) {
        return;
    }
    NSTimeInterval duration = [NSDate timeIntervalSinceReferenceDate] - startedAt;
    NSLog(@"ServerKit event=request_completed request_id=%llu method=\"%@\" path=\"%@\" status=%ld duration_ms=%.3f",
          requestID,
          SKLogEscapedValue(request.method),
          SKLogEscapedValue(request.path),
          (long)response.statusCode,
          duration * 1000.0);
    if (self.activeConfiguration.logRequestHeaders) {
        NSLog(@"ServerKit event=request_headers request_id=%llu headers=\"%@\"",
              requestID,
              SKLogEscapedValue([[self headersForLogging:request.headers] description]));
    }
    if (self.activeConfiguration.logRequestBody && request.bodyMode == SKRequestBodyModeBuffered) {
        NSLog(@"ServerKit event=request_body request_id=%llu body=\"%@\"",
              requestID,
              SKLogEscapedValue(SKBodyPreviewForLogging(request.body,
                                                        self.activeConfiguration.maxLoggedRequestBodyBytes)));
    }
}

- (NSDictionary<NSString *, NSString *> *)headersForLogging:(NSDictionary<NSString *, NSString *> *)headers {
    NSMutableDictionary<NSString *, NSString *> *loggedHeaders = [NSMutableDictionary dictionary];
    NSSet<NSString *> *redactedNames = self.activeConfiguration.redactedRequestHeaderNames ?: [NSSet set];
    for (NSString *name in headers) {
        loggedHeaders[name] = [redactedNames containsObject:name.lowercaseString]
                                ? @"[REDACTED]"
                                : headers[name];
    }
    return loggedHeaders;
}

- (SKHTTPResponse *)HTTPResponseFromResponse:(SKResponse *)response {
    NSMutableDictionary<NSString *, NSString *> *headers = [response.headers mutableCopy];
    if (response.contentType.length > 0) {
        headers[@"Content-Type"] = response.contentType;
    }
    @try {
        if (response.stream) {
            return [[SKHTTPResponse alloc] initWithStatusCode:response.statusCode headers:headers
                                       setCookieHeaderValues:response.setCookieHeaderValues stream:response.stream];
        }
        return [[SKHTTPResponse alloc] initWithStatusCode:response.statusCode
                                                 headers:headers
                                   setCookieHeaderValues:response.setCookieHeaderValues
                                                    body:response.body];
    } @catch (__unused NSException *exception) {
        return [SKHTTPResponse text:@"Internal Server Error" statusCode:500];
    }
}

- (NSString *)normalizedStaticPathPrefix:(NSString *)pathPrefix {
    NSString *prefix = pathPrefix.length > 0 ? pathPrefix : @"/";
    if (![prefix hasPrefix:@"/"]) {
        prefix = [@"/" stringByAppendingString:prefix];
    }
    while (prefix.length > 1 && [prefix hasSuffix:@"/"]) {
        prefix = [prefix substringToIndex:prefix.length - 1];
    }
    return prefix;
}

@end
