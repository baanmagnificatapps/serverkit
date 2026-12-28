#import <Foundation/Foundation.h>
#include <sys/types.h>

#import <ServerKit/SKRoute.h>
#import <ServerKit/SKMiddleware.h>
#import <ServerKit/SKConfiguration.h>

NS_ASSUME_NONNULL_BEGIN

@class SKApplication;

/// Controllers declare routes after their dependencies have been supplied.
@protocol SKController <NSObject>
- (void)registerRoutes:(SKApplication *)app;
@end

/// Callbacks run in each serving process, never in the supervisor.
@protocol SKApplicationDelegate <NSObject>
@optional
- (void)applicationDidFinishLaunching:(SKApplication *)application;
- (void)applicationWillTerminate:(SKApplication *)application;
@end

@class SKRoute;
@protocol SKContent;
@class SKRouter;
@class SKErrorHandler;
@class SKJobQueue;
@class SKEnvironment;
@class SKRequest;
@class SKResponse;
@class SKRouteGroup;
@class SKWebSocket;
@class SKWebSocketMessage;
@protocol SKExecutor;
@protocol SKHTTPServerFactory;
@protocol SKRouteBuilder;
@protocol DBKDatabase;

typedef void (^SKEnvironmentConfigurationBlock)(SKEnvironment *environment,
                                                SKConfiguration *configuration);
typedef void (^SKShutdownHandler)(NSTimeInterval timeout);
typedef void (^SKRouteRegistrationBlock)(SKRouteGroup *routes);
typedef void (^SKWebSocketOpenHandler)(SKRequest *request, SKWebSocket *webSocket);
typedef void (^SKWebSocketRouteUpgradeCompletion)(BOOL accepted,
                                                   NSString * _Nullable subprotocol,
                                                   SKResponse * _Nullable rejectionResponse);
typedef void (^SKWebSocketUpgradeHandler)(SKRequest *request,
                                           SKWebSocketRouteUpgradeCompletion completion);
typedef void (^SKWebSocketMessageHandler)(SKRequest *request,
                                           SKWebSocket *webSocket,
                                           SKWebSocketMessage *message,
                                           void (^completion)(void));
typedef void (^SKWebSocketCloseHandler)(SKRequest *request,
                                         NSUInteger code,
                                         NSString * _Nullable reason);

/// Identity of the process serving requests. With one process (the default)
/// there is exactly one worker: index 0 of 1, primary.
@interface SKWorker : NSObject
/// 0-based worker index; stable across restarts of that worker.
@property (nonatomic, assign, readonly) NSUInteger index;
/// Total number of workers.
@property (nonatomic, assign, readonly) NSUInteger count;
/// YES for worker 0. Use it for work that must run in exactly one process,
/// such as a recurring-job scheduler.
@property (nonatomic, assign, readonly, getter=isPrimary) BOOL primary;
@property (nonatomic, assign, readonly) pid_t processIdentifier;
- (instancetype)init NS_UNAVAILABLE;
@end

/// Runs once before any worker starts: in the supervisor when workerCount > 1,
/// otherwise in the single process just before it starts listening.
typedef void (^SKSupervisorStartHandler)(SKEnvironment *environment);
/// Runs in every worker process (or the single process) before it accepts
/// connections.
typedef void (^SKWorkerStartHandler)(SKWorker *worker);

/// A ServerKit application: route registration, concurrency configuration, and
/// server lifecycle. Routes are only registered before the server starts; once
/// -listenOnPort: is called the route table is frozen.
@interface SKApplication : NSObject

+ (instancetype)application;

/// Starts the server or prints the route table for the routes command.
/// Returns a process exit status. SERVERKIT_PORT overrides the default of 3000.
- (int)run;
@property (nonatomic, assign) NSUInteger port;
/// Retained for the application lifetime. Use a weak back-reference.
@property (nonatomic, strong, nullable) id<SKApplicationDelegate> delegate;

- (void)registerController:(id<SKController>)controller;
- (void)use:(id<SKMiddleware>)middleware;

/// The target is retained. Actions must return void and take an SKRequest
/// followed by an SKRouteCompletion, which must be called exactly once.
- (void)get:(NSString *)path target:(id)target action:(SEL)action;
- (void)post:(NSString *)path target:(id)target action:(SEL)action;
- (void)put:(NSString *)path target:(id)target action:(SEL)action;
- (void)patch:(NSString *)path target:(id)target action:(SEL)action;
- (void)delete:(NSString *)path target:(id)target action:(SEL)action;

/// Maximum number of route handlers that run concurrently. Read once when the
/// server starts; changes after that point have no effect.
@property (nonatomic, assign) NSInteger maxConcurrentRequests;

/// Runtime configuration. ServerKit reads a copy when -listenOnPort: starts.
@property (nonatomic, strong, readonly) SKConfiguration *configuration;

/// Current runtime environment. Defaults to SERVERKIT_ENV, or development when
/// SERVERKIT_ENV is unset. May be replaced before startup for tests or custom
/// launch wiring.
@property (nonatomic, strong) SKEnvironment *environment;

/// The application's router.
@property (nonatomic, strong, readonly) SKRouter *router;

/// Lists registered HTTP and WebSocket routes without starting the application.
- (NSString *)routeListing;

/// Attach documentation to an existing HTTP route before starting the app.
/// Types describe JSON objects. For other responses pass nil for response
/// and supply a media type (e.g. text/event-stream), or nil for no body.
- (SKRoute *)describeMethod:(NSString *)method
                       path:(NSString *)path
                    summary:(NSString *)summary
                    request:(nullable Class<SKContent>)request
                   response:(nullable Class<SKContent>)response
                     status:(NSInteger)status
                contentType:(nullable NSString *)contentType;

/// OpenAPI 3.1 document for HTTP routes, excluding WebSocket upgrades.
- (NSDictionary *)openAPIDocumentWithTitle:(NSString *)title version:(NSString *)version;

/// Customizes 404/500 responses. Defaults to ServerKit's built-in handler.
@property (nonatomic, strong, nullable) SKErrorHandler *errorHandler;

/// The request executor, created when the server starts.
@property (nonatomic, strong, readonly) id<SKExecutor> executor;

/// In-process background job queue. Jobs run separately from request handlers.
@property (nonatomic, strong, readonly) SKJobQueue *jobs;

/// Optional DatabaseKit dependency for routes and tests. Applications can
/// supply a SQLiteKit connection, a PostgresKit pool or another DBKDatabase.
@property (nonatomic, strong, nullable) id<DBKDatabase> database;

/// Whether the server is currently running.
@property (nonatomic, assign, readonly, getter=isRunning) BOOL running;

/// Factory for the HTTP runtime. Defaults to ServerKitHTTP's SKDefaultHTTPServerFactory
/// and may be replaced before startup by a mock or another implementation.
@property (nonatomic, strong) id<SKHTTPServerFactory> httpServerFactory;

/// Optional browser Origin policy enforced before WebSocket upgrades reach an
/// onUpgrade handler. Nil leaves WebSocket origin enforcement to application
/// upgrade authorization.
@property (nonatomic, strong, nullable) SKOriginPolicy *webSocketOriginPolicy;

/// Whether completed requests are logged with method, path, status, and timing.
/// Defaults to YES.
@property (nonatomic, assign) BOOL logRequests;

/// Registers asynchronous routes. The handler must call its completion exactly
/// once, either inline or after nonblocking work finishes.
- (void)get:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)post:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)put:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)patch:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;
- (void)delete:(NSString *)path asyncHandler:(SKAsyncRouteHandler)handler;

/// Registers asynchronous routes with route-scoped middleware.
- (void)get:(NSString *)path
  middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler;
- (void)post:(NSString *)path
   middleware:(NSArray<id<SKMiddleware>> *)middleware
 asyncHandler:(SKAsyncRouteHandler)handler;
- (void)put:(NSString *)path
  middleware:(NSArray<id<SKMiddleware>> *)middleware
asyncHandler:(SKAsyncRouteHandler)handler;
- (void)patch:(NSString *)path
    middleware:(NSArray<id<SKMiddleware>> *)middleware
  asyncHandler:(SKAsyncRouteHandler)handler;
- (void)delete:(NSString *)path
     middleware:(NSArray<id<SKMiddleware>> *)middleware
   asyncHandler:(SKAsyncRouteHandler)handler;

/// Registers a raw-body streaming upload route. Admission runs after normal
/// routing and middleware. The handler must either reject or supply a receiver
/// and a nonzero application byte limit.
- (void)post:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler;
- (void)put:(NSString *)path streamHandler:(SKStreamingRouteHandler)handler;
- (void)post:(NSString *)path
   middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler;
- (void)put:(NSString *)path
  middleware:(NSArray<id<SKMiddleware>> *)middleware
streamHandler:(SKStreamingRouteHandler)handler;

/// Invokes an application-owned route builder. This is the preferred entry
/// point for keeping route declarations outside the executable's main file.
/// Must be called before -listenOnPort:.
- (void)registerRoutesFromBuilder:(id<SKRouteBuilder>)routeBuilder;

/// Adds asynchronous middleware to every route. Must be called before
/// -listenOnPort:.
- (void)useMiddleware:(id<SKMiddleware>)middleware;

/// Registers a WebSocket endpoint. The message completion applies inbound
/// backpressure and must be called exactly once after the message is consumed.
- (void)webSocket:(NSString *)path
           onOpen:(nullable SKWebSocketOpenHandler)onOpen
         onMessage:(SKWebSocketMessageHandler)onMessage
          onClose:(nullable SKWebSocketCloseHandler)onClose;

/// Full registration form with an asynchronous authorization decision before
/// the handshake is sent. Reject by returning an application response.
- (void)webSocket:(NSString *)path
         onUpgrade:(nullable SKWebSocketUpgradeHandler)onUpgrade
             onOpen:(nullable SKWebSocketOpenHandler)onOpen
           onMessage:(SKWebSocketMessageHandler)onMessage
            onClose:(nullable SKWebSocketCloseHandler)onClose;

/// Registers a route group under `pathPrefix`. The supplied middleware applies
/// only to routes registered by `routes`. Must be called before -listenOnPort:.
- (void)registerRoutesWithPrefix:(NSString *)pathPrefix
                      middleware:(NSArray<id<SKMiddleware>> *)middleware
                          routes:(SKRouteRegistrationBlock)routes;

/// Adds middleware that serves files from `directory` under `pathPrefix`.
/// Hidden files and path traversal attempts are not served.
/// Only regular files are read, bounded by configuration.maxAggregateResponseBytes.
/// Symlinks may resolve to visible files inside the root; hidden/outside targets are denied.
- (void)serveStaticFilesFromDirectory:(NSString *)directory atPathPrefix:(NSString *)pathPrefix;

/// Applies environment-specific settings to the app configuration. Must be
/// called before -listenOnPort:.
- (void)configureForEnvironment:(SKEnvironmentConfigurationBlock)configurationBlock;

/// Registers an app-owned resource to close during shutdown. Supported resource
/// methods are `shutdownWithTimeout:`, `disconnectAll`, `disconnect`, `close`,
/// or `shutdown`. Resources are closed in reverse registration order.
- (void)manageResource:(id)resource;

/// Registers custom cleanup to run during shutdown in reverse registration
/// order after HTTP and in-process jobs have drained.
- (void)onShutdown:(SKShutdownHandler)handler;

/// Registers work to run once before any worker starts, such as database
/// migrations. Must be called before -listenOnPort:.
- (void)onSupervisorStart:(SKSupervisorStartHandler)handler;

/// Registers per-worker setup, such as opening a database pool sized for one
/// worker or starting a scheduler only when `worker.isPrimary`. Runs before the
/// worker accepts connections. Must be called before -listenOnPort:.
- (void)onWorkerStart:(SKWorkerStartHandler)handler;

/// This process's worker identity. Set when -listenOnPort: starts serving;
/// nil in a supervisor and before startup.
@property (nonatomic, strong, readonly, nullable) SKWorker *worker;

/// YES while this process is a supervisor managing worker processes.
@property (nonatomic, assign, readonly, getter=isSupervisor) BOOL supervisor;

/// Starts the server on `port` and blocks the calling thread until -stop is
/// called (for example, from a SIGINT/SIGTERM handler).
///
/// With configuration.workerCount (or SERVERKIT_WORKERS) above 1, this process
/// becomes a supervisor: it opens the listening socket once, runs the
/// onSupervisorStart handlers, and starts that many copies of this executable
/// (same arguments and environment) that share the socket. Each worker runs
/// its onWorkerStart handlers and serves requests. The supervisor restarts
/// workers that fail, replaces them one at a time without refusing
/// connections on SIGHUP, and stops them gracefully on SIGTERM or SIGINT. If a
/// worker keeps failing, the supervisor stops everything and exits with
/// status 1 so an outer service manager can react.
- (void)listenOnPort:(NSUInteger)port;

/// Opt-in inherited Unix ingress. The listener is duplicated; the caller owns its
/// original descriptor. Only the specified effective Unix peer UID is admitted.
/// This does not trust forwarded headers or imply application readiness.
- (void)listenWithListeningSocket:(int)descriptor allowedPeerUID:(uid_t)uid;

/// Stops the server, unblocking -listenOnPort:.
- (void)stop;

@end

NS_ASSUME_NONNULL_END
