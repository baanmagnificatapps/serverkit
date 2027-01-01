# ServerKit developer guide

## Install ServerKit and run your first app

Follow the [macOS SDK](README.md#install-on-macos) or [Ubuntu APT](README.md#install-on-ubuntu) instructions. Then [create and run a starter app](README.md#run-your-first-app) to try the greeting route and run the tests. For a source build on Linux, see the [Linux build guide](docs/linux.md).

## Your application object

This complete `main.m` serves one route. The generated project adds a root greeting and a JSON echo route.

```objc
#import <ServerKit/ServerKit.h>

int main(void)
{
    @autoreleasepool {
        SKApplication *app = [SKApplication new];

        [app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
            NSString *name = request.params[@"name"];
            finish([SKResponse json:@{@"hello": name}]);
        }];

        return [app run];
    }
}
```

Set properties and register middleware, controllers and inline handlers before `[app run]`. For example, set `app.port = 8080;` to change the default of 3000. The `SERVERKIT_PORT` environment variable takes precedence. Use `[app use:middleware]` to register an object conforming to `SKMiddleware`.

An optional `app.delegate` conforms to `SKApplicationDelegate`. Each serving process sends `applicationDidFinishLaunching:` after opening the listener and `applicationWillTerminate:` on graceful shutdown. The app retains the delegate. Keep any reference back to the app weak. Use the [worker hooks](#per-process-setup) for setup before requests arrive.

## Create an application with optional modules

The following example creates a separate app with PostgreSQL and ViewKit.

```sh
serverkit new Blog --modules postgres,viewkit
cd Blog
serverkit test
serverkit build
serverkit run
```

Omit `--modules` for a core app or choose a comma-separated subset of
`postgres`, `sqlite`, `viewkit` and `mcp`. The SDK links ServerKit statically.
The template places the entry point and routes in `main.m`
and tests under `Tests/`. Put additional implementation files in `Sources/`.
Use `serverkit db:migrate` with sqlite or postgres for SQL migrations.

### Change modules in an existing app

Run these commands from a generated project root. The SDK includes the
`postgres`, `sqlite` and `viewkit` libraries, so adding them requires no downloads.
The `mcp` module needs [objcpm](https://github.com/baanmagnificatapps/objcpm),
which downloads MCPKit into the app.

```sh
serverkit modules
serverkit add postgres viewkit
serverkit remove viewkit
serverkit modules --json
serverkit build
serverkit test
```

Starting with a core app, this leaves PostgresKit enabled. Both commands
accept one or more module names. Repeating a name is harmless. An unknown
name rejects the entire change. Use `serverkit add mcp` to link the HTTP MCP
adapter and pin MCPKit in `objcpm.json` and `objcpm.lock`. Commit both files.
Removing `mcp` leaves them in place. The local development MCP server works with any module selection.

`serverkit modules` reads the project selection from `modules.cmake` without
building the app. Add `--json` to get an object such as `{"modules":["postgres"]}`.
The add and remove commands update the generated declaration and reconfigure
an existing CMake build, clearing only the `SERVERKIT_MODULES` cache entry.
They leave application code and migrations alone. Remove any code that
depends on a removed library before rebuilding.

Commit `modules.cmake` with your source changes. Subsequent builds pick up
changes pulled from version control. A different local `-DSERVERKIT_MODULES`
override takes precedence until you run `add`, `remove` or
`cmake -S . -B build -U SERVERKIT_MODULES`. Use that CMake command once
to refresh a build directory created with an older SDK. Edit custom module
declarations directly.

## Developer tools

Every new project includes an editable `AGENTS.md` with the SDK version,
initial module selection, file layout, commands, route and test examples,
SQL conventions and MCP permissions. Existing apps keep their own instructions.
To adopt the guide, create a temporary project with the same modules and merge
the relevant sections into your project.

### Inspect the installed SDK and project

```sh
serverkit docs
serverkit docs routing
serverkit docs sql --json
serverkit routes --json
serverkit openapi --json
serverkit context --json
serverkit db:schema --json
serverkit context --with-db --json
```

`docs` reads the developer guide bundled with this CLI. It works offline outside
a project. Omit the topic to list available names. JSON results include the SDK
version and either `topics` or the selected `topic` and its `markdown`.

Run `routes` and `context` in a trusted application root. Both build locally
and execute registration code in `main.m`. Neither starts an HTTP listener.
Move network setup into worker hooks and write startup logs to stderr.
`routes` keeps its human-readable table by default. Its JSON object contains
`routes` in matching order with method, path, handler, body mode and middleware,
plus `tools` registered through MCP HTTP adapters at inspection time.
Tool contracts include endpoint, name, description and input/output schemas.
Keep secrets out of these definitions.

`context` adds the SDK version, configured modules, common commands and local
migration filenames. Use `--with-db` to explicitly include the schema.
`context` and `db:schema` print formatted JSON by default and compact JSON
with `--json`. They and the development MCP server require a development or
test environment. An unset `SERVERKIT_ENV` defaults to development.

For PostgreSQL, `db:schema` uses the SDK's PostgresKit and a fixed metadata query. It requires
libpq and `SERVERKIT_DATABASE_URL` for a development or test database. Use
a least-privileged role. The default schema is `public`. Set
`SERVERKIT_DATABASE_SCHEMA` to inspect a different schema. This inspection
setting does not change the app or migration connection. Results include
selectable columns of tables and views with name, PostgreSQL type, nullability
and primary key membership. No records, default expressions or credentials
are returned. Review schema and object names before sharing them.

### Local development MCP server

Configure a stdio MCP client to launch `serverkit` in the project root with
`mcp` as the first argument. For example, in clients that use an `mcpServers`
configuration and inherit the project working directory, use this entry.

```json
{
  "mcpServers": {
    "serverkit": {
      "command": "serverkit",
      "args": ["mcp"]
    }
  }
}
```

The SDK includes this executable even for apps created without the `mcp` module.
It reads newline-delimited JSON-RPC over stdin and writes replies to stdout.
The client can discover only the tools enabled at launch.

| Launch option | Tools | Access |
| --- | --- | --- |
| Default | `lookup_documentation`, `list_migrations` | Read installed docs by optional `topic` and list SQL filenames in the configured migrations directory |
| `--allow-project` | `project_context`, `list_routes`, `describe_tool` | Build and execute registration code. Inspect application tools by `name` without invoking them |
| `--allow-tests` | `run_tests` | Build and run `serverkit test` and return pass/fail. Run the command directly for detailed logs |
| `--allow-db` | `describe_schema` | Run the same metadata query as `db:schema` |

Combine flags as needed, for example `serverkit mcp --allow-project --allow-tests`.
Project context never includes database metadata over MCP. Call
`describe_schema` separately. No tool accepts arbitrary commands or SQL.
Project inspection and tests can execute arbitrary code in a trusted workspace
and inherit its environment, including any database credentials. These flags
control tool availability and do not sandbox project code. Use isolated test
dependencies. Each build or test command has a two-minute limit. The MCP
server processes one request at a time and accepts messages up to 1 MiB.

## Very Important Production Security Requirements

Do not deploy ServerKit directly to the public internet. For production, run it
behind a maintained reverse proxy such as nginx or Caddy and bind ServerKit to
`127.0.0.1`. The intended topology is:

```text
Internet clients -> HTTPS reverse proxy -> ServerKit on 127.0.0.1
```

`allowedHosts` validates the hostname used to reach the API. It does not limit
the client's IP address. With `api.example.com` allowed, any internet client can
call `https://api.example.com`; requests claiming another hostname or using the
server IP directly are rejected. Production startup fails when `allowedHosts`
is empty.

```objc
[app configureForEnvironment:^(SKEnvironment *environment,
                                SKConfiguration *configuration) {
    if (environment.isProduction) {
        [configuration applyProductionDefaults];
        configuration.allowedHosts =
            [NSSet setWithObject:@"api.example.com"];
        configuration.trustedProxyAddresses =
            [NSSet setWithObject:@"127.0.0.1"];
    }
}];
```

`trustedProxyAddresses` is different: it lists only reverse proxies that connect
directly to ServerKit. It does not list end users. Never trust every address.
The proxy must overwrite `Host`, `X-Forwarded-Host`, `X-Forwarded-Proto`, and
`X-Forwarded-For` rather than accepting or appending attacker-supplied values.

The following controls are also required for production:

- Set `SERVERKIT_ENV=production`; never deploy with development defaults.
- Provide secrets through the production process environment or secret manager.
  Production must not use `.env`.
- Terminate TLS at the proxy, reject unknown hostnames there, and apply rate,
  connection, request-size, and timeout limits.
- Keep PostgreSQL and libpq patched. Use TLS verification for remote PostgreSQL,
  a least-privileged runtime role, a bounded connection pool, and backups.
- Require authentication and authorization in application middleware. Host
  validation is not user authentication and is not an IP allowlist.
- Check the middleware on each overlapping route with `serverkit routes`.
  Only the selected route contributes scoped middleware.
- Use request deadlines for database work and avoid unbounded handler work.
- Do not log credentials, authorization headers, cookies, or production request
  bodies. Never run destructive integration-test tooling against production.
- In ViewKit, interpolate values only as HTML text. Pass browser data with
  `{{json value}}` inside `script type="application/json"`; dynamic template
  directives in attributes, executable scripts, styles, comments, and raw-text
  elements (`title`, `textarea`, `iframe`, `noscript`, `noembed`, `noframes`,
  `xmp`, `plaintext`) are rejected. The context scanner follows HTML5 comment
  endings (`-->`, `--!>`, `<!-->`, `<!--->`) and unquoted attribute rules, but
  templates are still trusted code: keep them well-formed and add a
  Content-Security-Policy as defense in depth.
- Use multiple supervised workers and external health, error, and saturation
  monitoring so one blocked or failed worker does not remove the service.

These are security requirements, not optional performance recommendations.

## Application Structure

A ServerKit application is a small set of long-lived objects. `main.m` creates
each object once and connects them through initializers. Routes then call
methods on those objects directly.

| Object | Responsibility | Conforms to |
| --- | --- | --- |
| Model | Maps rows and owns the SQL for one table or read shape | `DBKModel` or `DBKPersistableModel` |
| Middleware | Runs before an action and can stop the request | `SKMiddleware` |
| Controller | Declares its routes and turns requests into responses | `SKController` |

ServerKit does not require a base class for any of these objects. The rest of
this section builds one small API with them:

| Route | Access |
| --- | --- |
| `GET /health` | Public |
| `GET /api/v1/posts` | Bearer token |
| `POST /api/v1/posts` | Bearer token |
| `GET /api/v1/posts/:postID` | Bearer token |

The example uses this layout under `Sources/`:

```text
Controllers/
    AuthenticationMiddleware.h/.m
    HealthController.h/.m
    PostsController.h/.m
    SKRequest+CurrentUser.h/.m
Models/
    Post.h/.m
    User.h/.m
```

The application and test targets both compile every `.m` file beneath `Sources/`.

The example's tables are:

```sql
CREATE TABLE users (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    token_digest bytea NOT NULL UNIQUE
);

CREATE TABLE posts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    author_id uuid NOT NULL REFERENCES users (id),
    title text NOT NULL,
    body text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
```

### Models are objects

A model is an `NSObject` subclass with one property per mapped column. Class
methods hold the SQL, so controllers never write queries. The database and
deadline are parameters because a model has no connection of its own.

A read-only model conforms to `DBKModel`:

`Models/User.h`

```objc
#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface User : NSObject <DBKModel>

@property (nonatomic, copy) NSString *userID;
@property (nonatomic, copy) NSString *name;

/// Returns nil without an error when no user has this token.
+ (nullable instancetype)userForToken:(NSString *)token
                             database:(id<DBKDeadlineDatabase>)database
                             deadline:(NSDate *)deadline
                                error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
```

`Models/User.m`

```objc
#import "User.h"

@implementation User

+ (NSString *)tableName {
    return @"users";
}

+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{
        @"id": @"userID",
        @"name": @"name"
    };
}

+ (instancetype)userForToken:(NSString *)token
                    database:(id<DBKDeadlineDatabase>)database
                    deadline:(NSDate *)deadline
                       error:(NSError **)error {
    DBKResult *result = [database execute:@"SELECT id, name FROM users "
                                           "WHERE token_digest = sha256(convert_to($1, 'UTF8'))"
                               parameters:@[ token ]
                                 deadline:deadline
                                    error:error];
    DBKRow *row = result.rows.firstObject;
    if (row == nil) {
        return nil;
    }
    return [DBKModelMapper modelOfClass:self fromRow:row error:error];
}

@end
```

A model that `DBKModelContext` can save conforms to `DBKPersistableModel`. It
also declares the columns that may be written and the columns that must match
on every update and delete:

`Models/Post.h`

```objc
#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface Post : NSObject <DBKPersistableModel>

@property (nonatomic, copy, nullable) NSString *postID;
@property (nonatomic, copy) NSString *authorID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *body;
@property (nonatomic, copy, nullable) NSString *createdAt;

+ (nullable NSArray<Post *> *)postsByAuthorID:(NSString *)authorID
                                     database:(id<DBKDeadlineDatabase>)database
                                     deadline:(NSDate *)deadline
                                        error:(NSError **)error;

/// Returns nil without an error when the author has no post with this ID.
+ (nullable instancetype)postWithID:(NSString *)postID
                           authorID:(NSString *)authorID
                           database:(id<DBKDeadlineDatabase>)database
                           deadline:(NSDate *)deadline
                              error:(NSError **)error;

- (NSDictionary<NSString *, id> *)JSONRepresentation;

@end

NS_ASSUME_NONNULL_END
```

`Models/Post.m`

```objc
#import "Post.h"

@implementation Post

+ (NSString *)tableName {
    return @"posts";
}

+ (NSString *)primaryKeyColumn {
    return @"id";
}

+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{
        @"id": @"postID",
        @"author_id": @"authorID",
        @"title": @"title",
        @"body": @"body",
        @"created_at": @"createdAt"
    };
}

+ (NSSet<NSString *> *)writableColumns {
    return [NSSet setWithArray:@[
        @"author_id",
        @"title",
        @"body"
    ]];
}

+ (NSSet<NSString *> *)persistenceScopeColumns {
    return [NSSet setWithArray:@[
        @"author_id"
    ]];
}

+ (NSArray<Post *> *)postsByAuthorID:(NSString *)authorID
                            database:(id<DBKDeadlineDatabase>)database
                            deadline:(NSDate *)deadline
                               error:(NSError **)error {
    DBKResult *result = [database execute:@"SELECT * FROM posts WHERE author_id = $1::uuid "
                                           "ORDER BY created_at DESC"
                               parameters:@[ authorID ]
                                 deadline:deadline
                                    error:error];
    if (result == nil) {
        return nil;
    }
    return [DBKModelMapper modelsOfClass:self fromRows:result.rows error:error];
}

+ (instancetype)postWithID:(NSString *)postID
                  authorID:(NSString *)authorID
                  database:(id<DBKDeadlineDatabase>)database
                  deadline:(NSDate *)deadline
                     error:(NSError **)error {
    DBKResult *result = [database execute:@"SELECT * FROM posts WHERE id = $1::uuid AND author_id = $2::uuid"
                               parameters:@[ postID, authorID ]
                                 deadline:deadline
                                    error:error];
    DBKRow *row = result.rows.firstObject;
    if (row == nil) {
        return nil;
    }
    return [DBKModelMapper modelOfClass:self fromRow:row error:error];
}

- (NSDictionary<NSString *, id> *)JSONRepresentation {
    return @{
        @"id": self.postID ?: [NSNull null],
        @"title": self.title,
        @"body": self.body,
        @"createdAt": self.createdAt ?: [NSNull null]
    };
}

@end
```

PostgresKit returns column values as strings, so these properties are
`NSString`. Convert values in `JSONRepresentation` when the API needs a number.
See [Model Mapping](#model-mapping) and
[Optional Model Persistence](#optional-model-persistence) for the full
protocols.

### Middleware is an object

Middleware is one shared instance, so it receives its dependencies through its
initializer in the same way as a controller. This class checks the bearer token
and stops the chain when the token is missing or unknown:

`Controllers/AuthenticationMiddleware.h`

```objc
#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>
#import <ServerKit/ServerKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Requires a valid bearer token and sets `request.app_currentUser`.
@interface AuthenticationMiddleware : NSObject <SKMiddleware>

- (instancetype)initWithDatabase:(id<DBKDeadlineDatabase>)database NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
```

`Controllers/AuthenticationMiddleware.m`

```objc
#import "AuthenticationMiddleware.h"

#import "SKRequest+CurrentUser.h"
#import "User.h"

@interface AuthenticationMiddleware ()

@property (nonatomic, strong, readonly) id<DBKDeadlineDatabase> database;

@end

@implementation AuthenticationMiddleware

- (instancetype)initWithDatabase:(id<DBKDeadlineDatabase>)database {
    self = [super init];
    if (self) {
        _database = database;
    }
    return self;
}

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    NSString *token = request.bearerToken;
    if (token == nil) {
        completion([SKResponse json:@{ @"error": @"unauthorized" } status:401]);
        return;
    }

    NSError *error = nil;
    User *user = [User userForToken:token
                           database:self.database
                           deadline:request.deadline
                              error:&error];
    if (error != nil) {
        completion([SKResponse json:@{ @"error": @"database_unavailable" } status:503]);
        return;
    }
    if (user == nil) {
        completion([SKResponse json:@{ @"error": @"unauthorized" } status:401]);
        return;
    }

    request.app_currentUser = user;
    next(request, completion);
}

@end
```

`SKRequest` has no general-purpose storage for application values. Add a typed
property in a category to pass the signed-in user from middleware to a
controller, and prefix its name so that it cannot collide with a later
ServerKit property:

`Controllers/SKRequest+CurrentUser.h`

```objc
#import <Foundation/Foundation.h>
#import <ServerKit/ServerKit.h>

@class User;

NS_ASSUME_NONNULL_BEGIN

@interface SKRequest (CurrentUser)

@property (nonatomic, strong, nullable) User *app_currentUser;

@end

NS_ASSUME_NONNULL_END
```

`Controllers/SKRequest+CurrentUser.m`

```objc
#import "SKRequest+CurrentUser.h"

#import <objc/runtime.h>

@implementation SKRequest (CurrentUser)

- (User *)app_currentUser {
    return objc_getAssociatedObject(self, @selector(app_currentUser));
}

- (void)setApp_currentUser:(User *)currentUser {
    objc_setAssociatedObject(self, @selector(app_currentUser), currentUser, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

@end
```

### Controllers are objects

A controller conforms to `SKController`, so its routes sit beside the actions
that serve them. Here each async handler passes its helper method’s response to its completion:

`Controllers/PostsController.h`

```objc
#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>
#import <ServerKit/ServerKit.h>

@class AuthenticationMiddleware;

NS_ASSUME_NONNULL_BEGIN

@interface PostsController : NSObject <SKController>

- (instancetype)initWithDatabase:(id<DBKDeadlineDatabase>)database
                  authentication:(AuthenticationMiddleware *)authentication NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (SKResponse *)index:(SKRequest *)request;
- (SKResponse *)show:(SKRequest *)request;
- (SKResponse *)create:(SKRequest *)request;

@end

NS_ASSUME_NONNULL_END
```

`Controllers/PostsController.m`

```objc
#import "PostsController.h"

#import "AuthenticationMiddleware.h"
#import "Post.h"
#import "SKRequest+CurrentUser.h"
#import "User.h"

@interface PostsController ()

@property (nonatomic, strong, readonly) id<DBKDeadlineDatabase> database;
@property (nonatomic, strong, readonly) AuthenticationMiddleware *authentication;

@end

@implementation PostsController

- (instancetype)initWithDatabase:(id<DBKDeadlineDatabase>)database
                  authentication:(AuthenticationMiddleware *)authentication {
    self = [super init];
    if (self) {
        _database = database;
        _authentication = authentication;
    }
    return self;
}

- (void)registerRoutes:(SKApplication *)app {
    [app registerRoutesWithPrefix:@"/api/v1"
                       middleware:@[ self.authentication ]
                           routes:^(SKRouteGroup *routes) {
        [routes get:@"/posts" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([self index:request]);
        }];

        [routes post:@"/posts" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([self create:request]);
        }];

        [routes get:@"/posts/:postID" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([self show:request]);
        }];
    }];
}

- (SKResponse *)index:(SKRequest *)request {
    NSError *error = nil;
    NSArray<Post *> *posts = [Post postsByAuthorID:request.app_currentUser.userID
                                          database:self.database
                                          deadline:request.deadline
                                             error:&error];
    if (posts == nil) {
        return [self databaseUnavailableResponse];
    }
    return [SKResponse json:@{ @"posts": [posts valueForKey:@"JSONRepresentation"] }];
}

- (SKResponse *)show:(SKRequest *)request {
    NSString *postID = request.params[@"postID"];
    if ([[NSUUID alloc] initWithUUIDString:postID] == nil) {
        return [self notFoundResponse];
    }

    NSError *error = nil;
    Post *post = [Post postWithID:postID
                         authorID:request.app_currentUser.userID
                         database:self.database
                         deadline:request.deadline
                            error:&error];
    if (error != nil) {
        return [self databaseUnavailableResponse];
    }
    if (post == nil) {
        return [self notFoundResponse];
    }
    return [SKResponse json:[post JSONRepresentation]];
}

- (SKResponse *)create:(SKRequest *)request {
    NSString *title = [request JSONBodyValueForKey:@"title" expectedClass:[NSString class]];
    NSString *body = [request JSONBodyValueForKey:@"body" expectedClass:[NSString class]];
    if (title.length == 0 || body.length == 0) {
        return [SKResponse json:@{ @"error": @"title_and_body_required" } status:422];
    }

    Post *post = [[Post alloc] init];
    post.authorID = request.app_currentUser.userID;
    post.title = title;
    post.body = body;

    DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:self.database];
    NSError *error = nil;
    if (![context save:post deadline:request.deadline error:&error]) {
        return [self databaseUnavailableResponse];
    }
    return [SKResponse json:[post JSONRepresentation] status:201];
}

- (SKResponse *)notFoundResponse {
    return [SKResponse json:@{ @"error": @"not_found" } status:404];
}

- (SKResponse *)databaseUnavailableResponse {
    return [SKResponse json:@{ @"error": @"database_unavailable" } status:503];
}

@end
```

A controller with no dependencies needs no custom initializer:

`Controllers/HealthController.h`

```objc
#import <Foundation/Foundation.h>
#import <ServerKit/ServerKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface HealthController : NSObject <SKController>

- (void)show:(SKRequest *)request completion:(SKRouteCompletion)finish;

@end

NS_ASSUME_NONNULL_END
```

`Controllers/HealthController.m`

```objc
#import "HealthController.h"

@implementation HealthController

- (void)registerRoutes:(SKApplication *)app {
    [app get:@"/health" target:self action:@selector(show:completion:)];
}

- (void)show:(SKRequest *)request completion:(SKRouteCompletion)finish {
    finish([SKResponse json:@{@"status": @"ok"}]);
}

@end
```

Follow these rules for controllers:

- Target actions return `void` and receive a request and a completion block. ServerKit checks the method shape at registration and retains the target. Both styles use the same asynchronous middleware.
- Capture `self` strongly in route blocks. The application keeps those blocks,
  and they keep the controller alive after registration.
- Treat controller properties as read-only after `init`. One instance serves
  concurrent requests, so per-request values belong in local variables or on the
  request.
- Pass `request.deadline` to every database call so abandoned work can stop.
- Put an action that finishes later in its own method that takes the completion,
  and call that completion exactly once:

```objc
[routes get:@"/posts/export" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    [self export:request completion:completion];
}];
```

The example's actions use blocking database calls, so each request holds a
thread while PostgreSQL works. Set the pool size to match
`maxConcurrentRequests`. See [Asynchronous Routes](#asynchronous-routes) for
`PGKAsyncConnectionPool` when a route must not hold a thread.

### Setting up routes

Create the database and middleware once per process in `main.m`. Pass them to the controllers that need them. Import PostgresKit and the controller and middleware headers in your app.

```objc
SKApplication *app = [SKApplication new];
app.port = 8080;

PGKConnectionPool *database = [PGKConnectionPool poolFromEnvironment];
if (!database) {
    NSLog(@"Set SERVERKIT_DATABASE_URL");
    return 64;
}
app.database = database;
[app manageResource:database];

AuthenticationMiddleware *authentication = [[AuthenticationMiddleware alloc] initWithDatabase:database];
PostsController *posts = [[PostsController alloc] initWithDatabase:database authentication:authentication];

[app registerController:[HealthController new]];
[app registerController:posts];

return [app run];
```

This example requires `SERVERKIT_DATABASE_URL`. The pool opens connections on demand. If the variable is missing, `poolFromEnvironment` returns nil. For an app that requires a database, validate the setting before constructing dependent objects. For tests you can inject an `SKMockDatabase` instead.

Middleware runs in this order for a request to `GET /api/v1/posts`:

1. Middleware registered with `useMiddleware:`.
2. Middleware from the `registerRoutesWithPrefix:` group, here
   `AuthenticationMiddleware`.
3. Middleware attached to the single route, if any.
4. The route block, which calls `[self index:request]`.

`GET /health` is outside the group, so it skips `AuthenticationMiddleware`.
Several controllers can use the same prefix. The generated `AppRouteBuilder`
remains a good home for a few routes that do not need a controller; register it
in the same way.

### Testing the same objects

Tests build the same objects with `SKMockDatabase` in place of PostgreSQL, so
requests still pass through the real router, middleware, and controller:

`PostsControllerTests.m`

```objc
#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitTesting/ServerKitTesting.h>

#import "AuthenticationMiddleware.h"
#import "PostsController.h"

@interface PostsControllerTests : XCTestCase
@end

@implementation PostsControllerTests

- (SKApplication *)applicationWithDatabase:(SKMockDatabase *)database {
    AuthenticationMiddleware *authentication = [[AuthenticationMiddleware alloc] initWithDatabase:database];
    PostsController *controller = [[PostsController alloc] initWithDatabase:database authentication:authentication];
    SKApplication *app = [SKApplication new];
    [app registerController:controller];
    return app;
}

- (void)testMissingTokenStopsTheRequest {
    SKMockDatabase *database = [SKMockDatabase new];
    SKApplication *app = [self applicationWithDatabase:database];

    SKTestResponse *response = [app GET:@"/api/v1/posts"];

    XCTAssertEqual(response.statusCode, 401);
    XCTAssertEqual(database.executedQueries.count, 0);
}

- (void)testIndexListsTheCurrentUsersPosts {
    NSString *userID = @"3f2504e0-4f89-41d3-9a0c-0305e82c3301";
    SKMockDatabase *database = [SKMockDatabase new];
    [database whenQuery:@"SELECT id, name FROM users WHERE token_digest = sha256(convert_to($1, 'UTF8'))"
             returnRows:@[
        @{
            @"id": userID,
            @"name": @"Ada"
        }
    ]];
    [database whenQuery:@"SELECT * FROM posts WHERE author_id = $1::uuid ORDER BY created_at DESC"
             parameters:@[ userID ]
             returnRows:@[
        @{
            @"id": @"9a7b1c1e-3f4d-4a7e-8f55-5f1d6c0a2b11",
            @"author_id": userID,
            @"title": @"Hello",
            @"body": @"First post",
            @"created_at": @"2026-10-30 12:00:00+00"
        }
    ]];
    SKApplication *app = [self applicationWithDatabase:database];

    SKTestResponse *response = [app GET:@"/api/v1/posts"
                                headers:@{ @"Authorization": @"Bearer test-token" }];

    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(response.JSONBody[@"posts"][0][@"title"], @"Hello");
}

@end
```

The stubbed SQL must match the text that the model sends exactly, including
strings joined across lines.

### Sharing code with base classes

When several classes repeat the same setup, move it to a base class of your own.
ServerKit treats these as ordinary subclasses:

`Controllers/ApplicationController.h`

```objc
#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>
#import <ServerKit/ServerKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface ApplicationController : NSObject

@property (nonatomic, strong, readonly) id<DBKDeadlineDatabase> database;

- (instancetype)initWithDatabase:(id<DBKDeadlineDatabase>)database NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

- (SKResponse *)databaseUnavailableResponse;

@end

NS_ASSUME_NONNULL_END
```

`Models/ApplicationRecord.h`

```objc
#import <Foundation/Foundation.h>
#import <DatabaseKit/DatabaseKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface ApplicationRecord : NSObject

/// Returns nil without an error when nothing matched.
+ (nullable instancetype)findBySQL:(NSString *)sql
                        parameters:(NSArray *)parameters
                          database:(id<DBKDeadlineDatabase>)database
                          deadline:(NSDate *)deadline
                             error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
```

Subclasses keep the same protocols, for example
`@interface PostsController : ApplicationController <SKController>` and
`@interface Post : ApplicationRecord <DBKPersistableModel>`.

## Application Tests

Run `serverkit test` from the project root. CMake builds the app sources
and tests with ServerKitTesting and the SDK's XCTest-compatible test runner.
CTest runs each suite with `SERVERKIT_ENV=test`. The CLI refuses to run
tests from a production environment. In generated tests, use `SKApplication *app = [SKApplication testApplication];` to run the real `main.m` configuration. The SDK captures the app at `[app run]` and skips the listener. Setup code still executes, so use test dependencies. To test one route in isolation, build a separate app:

```objc
#import <XCTest/XCTest.h>
#import <ServerKit/ServerKit.h>
#import <ServerKitTesting/ServerKitTesting.h>

- (void)testUserRoute
{
    SKApplication *app = [SKApplication new];
    [app get:@"/users/:id"
        asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
            completion([SKResponse json:@{ @"id": request.params[@"id"] }]);
        }];

    SKTestResponse *response = [app GET:@"/users/123"];

    XCTAssertEqual(response.statusCode, 200);
    XCTAssertEqualObjects(response.JSONBody, (@{ @"id": @"123" }));
}
```

Requests do not bind a port or open a socket. They still use the application's
real router, middleware chain, configuration snapshot, error handling, request
executor, and startup handlers. The first test request freezes that app's route
table just as starting the server does, so create a fresh `SKApplication` for
each independently configured test.

The JSON convenience methods serialize request bodies and set the content type:

```objc
SKTestResponse *response =
    [app POST:@"/users"
          JSON:@{ @"name": @"Stephen",
                  @"email": @"test@example.com" }];

XCTAssertEqual(response.statusCode, 201);
```

Use `GET:headers:` or `requestWithMethod:path:headers:body:` when a test needs
request headers, such as an authorization token.

`SKMockDatabase` implements DatabaseKit's database protocols. Assign it through
the application's optional database dependency:

```objc
SKMockDatabase *database = [SKMockDatabase new];
[database whenQuery:@"SELECT * FROM users WHERE id = $1"
           returnRows:@[
               @{ @"id": @"123", @"name": @"Stephen" }
           ]];
app.database = database;
```

The short stub form matches the SQL text with any parameter list. Use
`whenQuery:parameters:returnRows:` when parameters must match exactly.
Unmatched queries return an explanatory error and every execution is available
through `executedQueries` or `executionCountForQuery:`.

## Environments

ServerKit supports three conventional environments:

- `development`
- `test`
- `production`

Set the active environment with `SERVERKIT_ENV`:

```sh
SERVERKIT_ENV=production SERVERKIT_ALLOWED_HOST=api.example.com SERVERKIT_PORT=8080 serverkit run
```

If `SERVERKIT_ENV` is unset, the app runs in `development`.

The CLI inherits the process environment. It does not load dotfiles.
Set `SERVERKIT_ALLOWED_HOST` before starting the production template.

Use environment variables for secrets and deploy-specific settings:

```objc
NSError *error = nil;
NSString *databaseURL = [app.environment requiredVariableForName:@"SERVERKIT_DATABASE_URL"
                                                           error:&error];
if (databaseURL == nil) {
    NSLog(@"Missing database URL: %@", error.localizedDescription);
    return 1;
}
```

Read the environment directly from the app. Production defaults are applied at initialization, before your own settings.

```objc
if (app.environment.isDevelopment) {
    app.configuration.logRequestHeaders = YES;
} else if (app.environment.isTest) {
    app.configuration.logRequests = NO;
} else if (app.environment.isProduction) {
    app.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
}
```

Production startup fails before opening the listener when `allowedHosts` is
empty. List every public hostname the application is expected to receive. Add
an internal hostname only when a trusted health check or proxy actually uses it.

## Routing

### Route selection and inspection

Run `serverkit routes` in a generated app to build it and print the registered
routes. This runs your registration code without binding a port, invoking
request handlers or starting workers. Put connection setup in `onWorkerStart:`
if registration should work offline.

```text
METHOD  PATH          HANDLER          BODY       MIDDLEWARE
GET     /users/admin  UsersController  buffered   RequestLog -> RequireAdmin
GET     /users/:id    UsersController  buffered   RequestLog
PUT     /files/:id    block            streaming  RequestLog -> RequireLogin
WS      /events       block            upgrade    -
```

The handler column identifies the class passed to `registerController:` or `registerRoutesFromBuilder:`.
Directly registered blocks have no controller name and appear as `block`.
HTTP middleware appears in execution order, including global, group and route
entries. Static files are served by middleware. WebSocket upgrades have their
own origin and upgrade checks outside the HTTP middleware pipeline.

The SDK handles route inspection before port and host validation. Keep startup work lazy because `main.m` still constructs the objects. To upgrade an older app, generate a fresh project with the same modules, move your routes into its `main.m` or controllers and bring over your sources, tests and migrations. Keep the new build configuration and review any custom build settings.

**Migration from registration order.** For a given method, fewer parameters
win. When counts tie, a literal wins at the first position where one pattern
has a parameter and the other has a literal. For example, `/users/admin`
beats `/users/:id`, which beats `/:group/admin` for this request. Order of
registration does not affect the result. The same rules apply to buffered
and streaming handlers and separately to WebSocket upgrades.

Registration raises `NSInvalidArgumentException` for equivalent patterns,
including `/users/:id` and `/users/:name/` on the same method. Review the
winning route's middleware when upgrading. A literal route does not inherit
middleware from a parameterized sibling.

### Registering routes

Register inline routes in `main.m` or send `registerController:` to the app. See [Controllers are objects](#controllers-are-objects) for both target actions and route groups. Existing objects conforming to `SKRouteBuilder`, including the MCP adapter, still use `registerRoutesFromBuilder:`.

Direct methods use the same asynchronous completion contract:

```objc
[app get:@"/health" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    completion([SKResponse json:@{ @"status": @"ok" }]);
}];
```

Supported methods:

```objc
[app get:@"/path" asyncHandler:handler];
[app post:@"/path" asyncHandler:handler];
[app put:@"/path" asyncHandler:handler];
[app patch:@"/path" asyncHandler:handler];
[app delete:@"/path" asyncHandler:handler];
```

Path parameters use `:name` segments:

```objc
[app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    NSString *name = request.params[@"name"] ?: @"there";
    completion([SKResponse json:@{ @"message": [NSString stringWithFormat:@"Hello %@", name] }]);
}];
```

Query parameters are available on `request.queryParameters`:

```objc
[app get:@"/search" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    NSString *query = request.query[@"q"] ?: @"";
    completion([SKResponse json:@{ @"query": query }]);
}];
```

JSON request bodies are parsed when the request content type is JSON:

```objc
[app post:@"/echo" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    if (request.jsonBodyError != nil) {
        completion([SKResponse json:@{ @"error": @"Malformed JSON" } status:400]);
        return;
    }

    completion([SKResponse json:@{
        @"json_body": request.jsonBody ?: [NSNull null],
        @"raw_body_bytes": @(request.body.length)
    }]);
}];
```

Use the request helpers for case-insensitive headers, strict bearer tokens, and
typed values from JSON object bodies:

```objc
NSString *requestID = [request headerValueForName:@"X-Request-ID"];
NSString *token = request.bearerToken;
NSDictionary<NSString *, id> *object = request.JSONBodyObject;
NSString *title = [request JSONBodyValueForKey:@"title"
                                expectedClass:[NSString class]];
```

`headerValueForName:` returns an empty string when the header is absent.
`bearerToken` returns `nil` unless the header uses the exact `Bearer ` prefix
and contains one nonempty token without whitespace. `JSONBodyObject` returns
`nil` for malformed JSON and for valid JSON whose top-level value is not an
object. `JSONBodyValueForKey:expectedClass:` returns `nil` when the key is
missing or the value has a different class.

### Typed JSON content

For structured request objects, make an `NSObject` subclass conform to
`SKContent` and explicitly declare every accepted JSON field:

```objc
@interface AddressContent : NSObject <SKContent>
@property (nonatomic, copy) NSString *street;
@property (nonatomic, copy) NSString *postalCode;
@end

@implementation AddressContent
+ (NSDictionary<NSString *, SKContentField *> *)contentFields {
    return @{
        @"street": [SKContentField requiredString],
        @"postal_code": [[SKContentField requiredString]
            mappedToProperty:@"postalCode"]
    };
}
@end

@interface CreatePostContent : NSObject <SKContent>
@property (nonatomic, copy) NSString *title;
@property (nonatomic, strong) NSDate *publishAt;
@property (nonatomic, strong) AddressContent *address;
@property (nonatomic, copy) NSArray<NSString *> *tags;
@property (nonatomic, copy) NSArray<AddressContent *> *previousAddresses;
@property (nonatomic, strong) NSNumber *published;
@end

@implementation CreatePostContent
+ (NSDictionary<NSString *, SKContentField *> *)contentFields {
    return @{
        @"title": [SKContentField requiredString],
        @"publish_at": [[SKContentField requiredISO8601Date]
            mappedToProperty:@"publishAt"],
        @"address": [SKContentField requiredObjectOfClass:[AddressContent class]],
        @"tags": [SKContentField requiredArrayOfField:[SKContentField requiredString]],
        @"previous_addresses": [[SKContentField optionalArrayOfField:
            [SKContentField requiredObjectOfClass:[AddressContent class]]]
            mappedToProperty:@"previousAddresses"],
        @"published": [SKContentField requiredBoolean]
    };
}
@end
```

That schema accepts a payload such as:

```json
{
  "title": "Hello",
  "publish_at": "2026-09-10T12:00:01Z",
  "address": {
    "street": "Main Street",
    "postal_code": "10001"
  },
  "tags": ["objective-c", "serverkit"],
  "previous_addresses": [
    {
      "street": "First Avenue",
      "postal_code": "10002"
    }
  ],
  "published": true
}
```

Decode it in a route handler:

```objc
NSError *error = nil;
CreatePostContent *content =
    [request decodeJSONBodyAsClass:[CreatePostContent class] error:&error];
if (content == nil) {
    return [SKResponse json:@{
        @"error": @"invalid_request",
        @"message": error.localizedDescription ?: @"Invalid JSON payload.",
        @"path": error.userInfo[SKContentErrorPathKey] ?: @"$"
    } status:400];
}

NSLog(@"Title: %@", content.title);
NSLog(@"Date: %@", content.publishAt);
NSLog(@"Postal code: %@", content.address.postalCode);

return [SKResponse json:@{@"created": @YES} status:201];
```

Normal decoding failures do not raise an Objective-C exception and do not
crash the application. The method returns `nil` and, when supplied, populates
the `NSError` pointer. This includes malformed JSON, missing required fields,
unknown fields, incorrect types, invalid dates, and decoder limit violations.

For example, this payload contains an invalid date and other invalid values:

```json
{
  "title": "Hello",
  "publish_at": "not-a-date",
  "address": {},
  "tags": "not-an-array",
  "published": true
}
```

Decoding returns `nil`; the first detected failure is available through the
error and includes its exact JSON path:

```objc
NSError *error = nil;
CreatePostContent *content =
    [request decodeJSONBodyAsClass:[CreatePostContent class] error:&error];

if (content == nil) {
    NSLog(@"Code: %ld", (long)error.code);
    NSLog(@"Path: %@", error.userInfo[SKContentErrorPathKey]);
    // For the payload above, the path is $.publish_at.
}
```

When detailed diagnostics are unnecessary, pass `NULL`. Failure still returns
`nil`:

```objc
CreatePostContent *content =
    [request decodeJSONBodyAsClass:[CreatePostContent class] error:NULL];

if (content == nil) {
    return [SKResponse json:@{@"error": @"Invalid request"} status:400];
}
```

Available field declarations include required and optional variants of:

- `String`
- `Number`
- `Boolean`
- `ISO8601Date`
- `ObjectOfClass:` for nested `SKContent` objects
- `ArrayOfField:` for typed arrays, including arrays of nested objects

Unknown JSON fields are rejected by default and are never assigned. A content
class may implement `+rejectsUnknownContentFields` and return `NO` when an API
intentionally permits extra fields. `SKContentDecoder` also enforces configurable
nesting-depth, per-array element, and per-string length limits.

Content classes should be request objects rather than database models. Copy
validated values into persistence models explicitly so clients cannot assign
internal fields such as ownership, roles, or administrative state.

Useful request properties:

- `method`
- `path`
- `pathParameters`
- `queryParameters`
- `headers`
- `cookies`
- `session` when cookie-session middleware is configured
- `host`
- `remoteAddress`
- `clientAddress`
- `scheme`
- `body`
- `jsonBody`
- `jsonBodyError`
- `bearerToken`
- `JSONBodyObject`
- `deadline`
- `expired`

`requestTimeout` sets the deadline for request work. It does not forcibly stop
arbitrary Objective-C code, so long-running handlers should check
`request.expired` or pass `request.deadline` to database calls.

## API contracts

Run `serverkit openapi > openapi.json` in a trusted app to export OpenAPI 3.1.
Use `--json` for compact output. Both forms sort keys. Like `routes`, this
builds the app and runs registration code without starting a listener.
For a custom title and version use `[app openAPIDocumentWithTitle:@"Posts" version:@"2"]`.

The exporter reads the registered HTTP methods and paths. It turns
`/teams/:id/posts` into `/teams/{id}/posts`, with a required string parameter.
Use consistent parameter names across methods. Ambiguous paths raise an
exception. WebSocket upgrades and `OPTIONS *` are omitted. Raw upload routes
declare an octet-stream request. Other routes start with an unspecified
response and no inferred JSON bodies.

After registering a route, describe its request and one response using
`SKContent` classes. For example, given an existing POST route and two
content classes, add this before `[app run]`.

```objc
SKRoute *create = [app describeMethod:@"POST" path:@"/teams/:id/posts"
                              summary:@"Create a post in a team"
                              request:CreatePostContent.class
                             response:PostResultContent.class
                               status:201 contentType:nil];
```

A typed response defaults to `application/json`. For a bodyless response
use `response:nil status:204 contentType:nil`. For an event stream use
`response:nil status:200 contentType:@"text/event-stream"`. Declarations
also appear under `contract` in `serverkit routes --json` and
`serverkit context --json`. They document the handler. Keep decoding requests
and constructing responses in the handler. Query fields, error variants
and authentication requirements are outside the generated contract.

Use `SKJSONSchemaForContentClass(CreatePostContent.class)` to get the JSON
Schema dictionary directly. It uses JSON keys, nested objects and arrays,
required fields, date-time formats and the class's unknown-field policy.
Optional fields accept null. Array elements never accept null. Inline
schemas reject cycles and unsupported nesting. The decoder also applies
runtime limits such as UTF-16 string length.

With `ServerKitMCP`, you can register a tool for a selected JSON operation.
Supply a separate handler that checks the MCP caller's permissions and
calls the same application service. For example, given an `MCPToolHandler`
called `createPostHandler` and an `MCPServer` called `mcp`, register the tool
as follows.

```objc
MCPTool *tool = SKMCPToolForRoute(create, @"create_post", createPostHandler);
NSError *error = nil;
if (![mcp registerTool:tool error:&error]) NSLog(@"%@", error.localizedDescription);
```

The handler receives `arguments[@"path"][@"id"]` and `arguments[@"body"]`.
The tool schema requires each declared group and omits absent groups.
Return structured content matching the declared JSON response. The handler
runs under MCP authorization and does not invoke HTTP route middleware.
Exporting a contract alone never registers a tool.

## Asynchronous Routes

Use synchronous handlers for short CPU work that can return a response
immediately. Use asynchronous handlers for PostgreSQL, network calls, or other
work that waits on a socket. An asynchronous handler returns immediately and
eventually calls its completion with one response:

```objc
PGKAsyncConnectionPool *database =
    [[PGKAsyncConnectionPool alloc]
        initWithConnectionString:databaseURL
              maximumConnections:8
                applicationSchema:@"app"];
[app manageResource:database];

[app get:@"/users/:id"
 asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    NSString *userID = request.params[@"id"] ?: @"";
    [database execute:@"SELECT id, display_name FROM app.users WHERE id = $1"
            parameters:@[userID]
              deadline:request.deadline
            completion:^(DBKResult *result, NSError *error) {
        if (error != nil) {
            completion([SKResponse json:@{
                @"error": @"database_unavailable"
            } status:503]);
            return;
        }

        DBKRow *row = result.rows.firstObject;
        if (row == nil) {
            completion([SKResponse json:@{
                @"error": @"not_found"
            } status:404]);
            return;
        }

        completion([SKResponse json:@{
            @"id": [row stringForColumn:@"id"],
            @"display_name": [row stringForColumn:@"display_name"]
        }]);
    }];
}];
```

The completion is thread-safe and may be called from any queue. Call it exactly
once. ServerKit ignores duplicate route completions, but application code must
still treat a duplicate call as a bug. Return a non-`nil` response on every
path.

`request.deadline` is calculated from `configuration.requestTimeout`. Passing
it to PostgresKit lets queued and active work fail when the request can no
longer use the result. Cancellation and deadlines are cooperative; they cannot
forcibly interrupt arbitrary Objective-C code.

`PGKAsyncConnection` and `PGKAsyncConnectionPool` observe libpq socket
readiness with dispatch sources. Waiting on PostgreSQL therefore does not
occupy a ServerKit request-executor thread. Each connection still processes one
query at a time, and pending queries, result rows, and result bytes remain
bounded.

Grouped routes use the same asynchronous contract and support group-scoped
middleware:

```objc
[app registerRoutesWithPrefix:@"/api"
                  middleware:@[authentication]
                      routes:^(SKRouteGroup *routes) {
    [routes get:@"/profile"
     asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
        // Begin nonblocking work, then call completion exactly once.
    }];
}];
```

Every middleware uses the asynchronous-capable contract, whether it completes
inline or waits for I/O:

```objc
@interface AsyncAuthenticationMiddleware : NSObject <SKAsyncMiddleware>
@end

@implementation AsyncAuthenticationMiddleware

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(void (^)(SKResponse *response))completion {
    [self authorizeRequest:request completion:^(BOOL allowed) {
        if (!allowed) {
            completion([SKResponse text:@"Forbidden" status:403]);
            return;
        }
        next(request, completion);
    }];
}

@end
```

Register it globally with `useMiddleware:`:

```objc
[app useMiddleware:[[AsyncAuthenticationMiddleware alloc] init]];
```

Middleware may instead be attached to a route group or a single route. Global,
group, and route middleware run in that order before the route handler.

## Streaming Uploads

Raw-body streaming routes are opt-in. Ordinary routes continue to buffer their
request body and keep their existing API. A streaming route receives a
headers-only `SKRequest`; body bytes are delivered to an application-owned
`SKUploadReceiver` under transport backpressure.

Register POST or PUT uploads with `streamHandler:`:

```objc
// Framework ceiling. Per-route admission limits below remain authoritative.
app.configuration.maxStreamingRequestBodyBytes = 250000000;

[app post:@"/uploads/photos"
 streamHandler:^(SKRequest *request,
                 SKStreamingRouteAdmissionCompletion admit) {
    // Authentication middleware has already run. Validate the trusted token's
    // upload grant here and derive account ownership from that trusted result.
    // Never accept an arbitrary client-supplied owner ID.
    id<SKUploadReceiver> receiver =
        [[EncryptedUploadReceiver alloc] initWithAuthenticatedRequest:request];
    if (receiver == nil) {
        admit([SKResponse text:@"Forbidden" status:403], nil, 0);
        return;
    }
    admit(nil, receiver, 3000000); // photo policy: 3,000,000 bytes
}];

[app put:@"/uploads/videos"
 streamHandler:^(SKRequest *request,
                 SKStreamingRouteAdmissionCompletion admit) {
    id<SKUploadReceiver> receiver =
        [[EncryptedUploadReceiver alloc] initWithAuthenticatedRequest:request];
    admit(receiver == nil ? [SKResponse text:@"Forbidden" status:403] : nil,
          receiver,
          10000000); // current video policy; increase the app policy when ready
}];
```

Grouped streaming routes use the same API on `SKRouteGroup`. ServerKit selects
the most specific route once, then runs global, group and route middleware
before the streaming handler. Keep authentication and authorization in that pipeline.

Middleware that requires buffered body bytes must implement
`supportsStreamingRequestBodies` and return `NO`; ServerKit then rejects use on
a streaming route with an explicit server error. Header-only middleware may
return `YES`. Middleware can observe or modify the final response after upload
finalization through its completion callback.

The receiver lifecycle is:

1. `receiveData:completion:` receives an immutable chunk. Persist or encrypt it
   away from the caller, then call the completion exactly once. Success means
   all dependent work has released the chunk. Holding the completion applies
   backpressure; failure terminates the upload.
2. `finishWithCompletion:` runs only after the declared body is received and
   every chunk is acknowledged. Publish the completed object, then return the
   final `SKResponse` exactly once.
3. `cancelWithError:` is delivered once for disconnect, timeout, receiver
   failure, shutdown, or another terminal failure. Quiesce writes and remove
   the incomplete artifact. A late chunk or finalization callback is ignored by
   the transport and must not touch a closed or committed object.

`request.bodyMode` is `SKRequestBodyModeStreaming`, and
`request.declaredBodyLength` contains the validated `Content-Length`. Accessing
`request.body` raises an exception, and ServerKit does not parse JSON or log a
streaming body. `request.cancelled` becomes true when the transport cancels the
upload.

### Upload HTTP contract

Version 1 accepts a single valid `Content-Length` and
`Content-Type: application/octet-stream`. It returns 411 for missing length,
400 for invalid or conflicting framing, 413 when the framework or admitted
route limit is exceeded, 415 for another content type, and 503 when bounded
process capacity is temporarily unavailable. Transfer-Encoding chunking is not
supported. `Expect: 100-continue` and every other nonempty `Expect` value are
explicitly rejected with 417. Application chunk delivery is independent of
HTTP transfer chunking.

The effective body limit is the minimum of the framework ceiling and the
nonzero limit returned by the route. The recommended photo and video limits
above are application policy, not ServerKit defaults.

### Upload configuration

| Setting | Default | Meaning |
| --- | ---: | --- |
| `maxUploadChunkBytes` | 64 KiB | Largest immutable application chunk |
| `maxUploadBufferedBytesPerRequest` | 256 KiB | Logical queued/in-flight bytes per upload |
| `maxAggregateUploadBufferedBytes` | 8 MiB | Logical queued/in-flight bytes per process |
| `maxConcurrentStreamingUploads` | 4 | Active uploads per process |
| `maxStreamingRequestBodyBytes` | 1 GiB | Framework ceiling before route policy |
| `uploadAdmissionTimeout` | 5 seconds | Time to authenticate and admit |
| `uploadReceiveIdleTimeout` | 30 seconds | Time without a received/acknowledged chunk |
| `uploadReceiveTotalTimeout` | 3600 seconds | Total receiving phase |
| `uploadFinalizationTimeout` | 30 seconds | Time for final publication and response |

Buffer capacity is reserved before each copy and retained through chunk
acknowledgement. These settings describe the logical upload budget; process RSS
also includes sockets, framework state, allocator overhead, and application
sinks. Worker processes each have their own limits, so aggregate deployment
capacity is the per-process value multiplied by worker count unless the proxy
or application adds a shared limit.

### Storage and cancellation

ServerKit never creates a plaintext upload spool. The receiver owns paths,
encryption, quotas, checksums, and publication. Create temporary files under a
private directory with server-generated names, exclusive creation, and mode
`0600`; publish only after a successful finish. Cancellation must close pending
writes before deleting the partial file. On application startup, reconcile and
remove abandoned temporary artifacts left by a process crash.

Authentication should validate the token and upload grant supplied by the
trusted backend, then derive user/application identity from that result. Do not
assume the token is a JWT and do not trust a client-selected owner identifier.
An application receiver may stream through an encryption sink. Media
conversion, key management, signed downloads, and encrypted range delivery are
separate application concerns.

### nginx for upload routes

Disable request buffering only on the upload location so unrelated routes keep
normal proxy buffering:

```nginx
location ^~ /uploads/ {
    client_max_body_size 250000000;

    proxy_http_version 1.1;
    proxy_request_buffering off;
    proxy_pass http://serverkit;

    proxy_connect_timeout 5s;
    proxy_send_timeout 3600s;
    proxy_read_timeout 60s;
}

location / {
    proxy_request_buffering on;
    proxy_pass http://serverkit;
}
```

Coordinate nginx body, timeout, connection, and rate limits with ServerKit and
the route grant. The client must still send a known length. In the deployed
nginx build, validate this location with a large test upload while monitoring
the configured client-body temporary directory; it must remain unchanged.
Early rejection can leave bytes already in client, kernel, or proxy buffers,
but unauthorized body bytes are not delivered to the application receiver.

Streaming upload v1 intentionally does not include multipart parsing,
resumable uploads, media conversion, automatic spooling, HTTP chunked request
bodies, or range handling. See [Streaming responses](#streaming-responses)
for sending a response in chunks.

## WebSockets

ServerKit supports HTTP/1.1 WebSocket upgrades through the same application and
configuration used for normal routes. Register every WebSocket route before
calling `run`.

The short form accepts every handshake that matches the route:

```objc
[app webSocket:@"/socket"
        onOpen:^(SKRequest *request, SKWebSocket *socket) {
            NSLog(@"WebSocket opened: %@", socket.identifier.UUIDString);
        }
      onMessage:^(SKRequest *request,
                  SKWebSocket *socket,
                  SKWebSocketMessage *message,
                  void (^consumed)(void)) {
          SKWebSocketSendCompletion sent = ^(SKWebSocketSendResult result) {
              if (result == SKWebSocketSendResultBackpressure) {
                  [socket closeWithCode:1013 reason:@"Try again later"];
              }
              consumed();
          };

          if (message.type == SKWebSocketMessageTypeText) {
              [socket sendText:message.text ?: @"" completion:sent];
          } else {
              [socket sendData:message.data completion:sent];
          }
      }
       onClose:^(SKRequest *request, NSUInteger code, NSString *reason) {
           NSLog(@"WebSocket closed: %lu %@",
                 (unsigned long)code, reason ?: @"");
       }];
```

Use the full form to authorize before the server sends the upgrade response:

```objc
[app webSocket:@"/events"
       onUpgrade:^(SKRequest *request,
                   SKWebSocketRouteUpgradeCompletion completion) {
    [authorizer authorizeRequest:request completion:^(BOOL allowed) {
        if (!allowed) {
            completion(NO, nil,
                       [SKResponse json:@{ @"error": @"forbidden" }
                                      status:403]);
            return;
        }
        completion(YES, nil, nil);
    }];
}
           onOpen:nil
         onMessage:^(SKRequest *request,
                     SKWebSocket *socket,
                     SKWebSocketMessage *message,
                     void (^consumed)(void)) {
    // Consume the message, then release inbound backpressure.
    consumed();
}
          onClose:nil];
```

The upgrade completion is asynchronous, thread-safe, and must be called exactly
once. To accept, pass `YES`, an optional negotiated subprotocol, and `nil`. To
reject, pass `NO` and an application response. Upgrade authorization must
finish within `webSocketUpgradeTimeout`, which defaults to five seconds.

The message completion named `consumed` above controls inbound backpressure.
ServerKit pauses reads for that connection until the completion is called. Call
it exactly once after the message is no longer queued in application work. If
it is not called within `webSocketMessageTimeout`, which defaults to ten
seconds, the transport closes the connection.

`SKWebSocketMessage` provides:

- `type`, either `SKWebSocketMessageTypeText` or
  `SKWebSocketMessageTypeBinary`.
- `data`, containing the complete reassembled message.
- `text`, containing decoded UTF-8 for a text message and `nil` for binary.

Incoming fragments are reassembled and validated before the handler runs.
Invalid UTF-8, excessive fragments, and oversized messages are rejected by the
transport. Configure the bounds before startup:

```objc
app.configuration.maxWebSocketMessageBytes = 64 * 1024;
app.configuration.maxWebSocketFragmentsPerMessage = 128;
app.configuration.maxWebSocketQueuedMessagesPerConnection = 32;
app.configuration.maxWebSocketQueuedBytesPerConnection = 256 * 1024;
app.configuration.maxAggregateWebSocketIncomingBytes = 8 * 1024 * 1024;
app.configuration.maxAggregateWebSocketOutgoingBytes = 8 * 1024 * 1024;
app.configuration.webSocketUpgradeTimeout = 5.0;
app.configuration.webSocketMessageTimeout = 10.0;
```

Sending is thread-safe and bounded:

```objc
[socket sendText:@"hello" completion:^(SKWebSocketSendResult result) {
    switch (result) {
        case SKWebSocketSendResultAccepted:
            break;
        case SKWebSocketSendResultClosed:
            break;
        case SKWebSocketSendResultBackpressure:
            [socket closeWithCode:1013 reason:@"Try again later"];
            break;
        case SKWebSocketSendResultInvalidMessage:
            [socket closeWithCode:1007 reason:@"Invalid message"];
            break;
    }
}];
```

`Accepted` means the bounded local transport queue accepted the message. It
does not confirm that the peer received or processed it. Build application
acknowledgements when delivery semantics matter.

Host validation and trusted-proxy handling apply before a WebSocket route is
matched. Authenticate and authorize inside `onUpgrade:` before accepting a
protected connection. Continue authorizing individual messages when actions
have different permissions or when authorization may change during a long
session.

For browser clients, enforce an Origin allowlist before the upgrade reaches the
route:

```objc
app.webSocketOriginPolicy =
    [SKOriginPolicy policyWithAllowedOrigins:
        [NSSet setWithObject:@"https://app.example.com"]];
```

Production WSS terminates at the reverse proxy. Configure nginx to forward the
upgrade headers and use bounded proxy timeouts. ServerKitHTTP does not expose
its private parser or WebSocket codec types and does not terminate public TLS in
this deployment model. A subprotocol passed to the upgrade completion must be
one of the values the client offered in `Sec-WebSocket-Protocol`; otherwise the
upgrade is rejected with 403. WebSocket extensions such as compression are not
negotiated.

During `[app stop]`, ServerKit stops accepting new work and closes established
WebSockets with code `1012` (`Service Restart`). Clients must reconnect with
bounded exponential backoff and jitter. A service restart can interrupt connections.

## MCP Servers

MCP support is split into two optional libraries. `MCPKit` is a
transport-independent MCP JSON-RPC core with no ServerKit dependency. Apps
install it with objcpm. The SDK does not include it.
`ServerKitMCP` exposes that core through a stateless Streamable HTTP endpoint.
This release supports MCP protocol versions `2025-06-18` and `2025-03-26` and
the initialize, ping, tools/list, tools/call, resources/list, and resources/read
methods. Static text resources and protocol `_meta` support the MCP Apps UI
contract used by ChatGPT.

Define a bounded tool in `MCPKit`:

```objc
#import <MCPKit/MCPKit.h>

MCPServer *mcp = [[MCPServer alloc]
    initWithName:@"acme-tools"
         version:@"1.0.0"];
mcp.title = @"Acme Tools";
mcp.toolCallTimeout = 15.0;

MCPTool *lookup = [[MCPTool alloc]
    initWithName:@"lookup_order"
           title:@"Look up order"
     description:@"Returns one order visible to the authenticated user."
     inputSchema:@{
         @"type": @"object",
         @"properties": @{
             @"order_id": @{
                 @"type": @"string",
                 @"minLength": @1,
                 @"maxLength": @64,
             },
         },
         @"required": @[@"order_id"],
         @"additionalProperties": @NO,
     }
    outputSchema:@{
        @"type": @"object",
        @"properties": @{
            @"order_id": @{ @"type": @"string" },
            @"status": @{ @"type": @"string" },
        },
        @"required": @[@"order_id", @"status"],
        @"additionalProperties": @NO,
    }
     annotations:@{
         @"readOnlyHint": @YES,
         @"destructiveHint": @NO,
     }
         handler:^(NSDictionary *arguments,
                   MCPRequestContext *context,
                   MCPToolCompletion completion) {
             NSString *principal = context.userInfo[@"principal"];
             if (principal.length == 0) {
                 completion([MCPToolResult errorText:@"Authentication required."], nil);
                 return;
             }

             // Query only records authorized for principal and pass
             // context.deadline to database or HTTP operations.
             completion([MCPToolResult structuredContent:@{
                 @"order_id": arguments[@"order_id"],
                 @"status": @"processing",
             }], nil);
         }];

NSError *registrationError = nil;
if (![mcp registerTool:lookup error:&registrationError]) {
    NSLog(@"Could not register MCP tool: %@", registrationError.localizedDescription);
    return 1;
}
```

Tool names are unique and tools are listed in deterministic lexical order.
Handlers complete asynchronously and are bounded by `toolCallTimeout` and the
request deadline. `MCPToolResult` supports text, error text, and structured
content. When an output schema exists, structured output must satisfy it.
Exceptions and handler errors become a generic model-visible failure instead of
leaking internal details.

Schemas use a fail-closed supported dialect: `type`, `enum`, `const`,
`required`, `properties`, `additionalProperties`, `items`, string/array/object
bounds, `pattern`, numeric bounds, `allOf`, `anyOf`, `oneOf`, and `not`.
Unsupported validation keywords and malformed schemas are rejected when the
tool is constructed. Handlers must still enforce authorization and all
application-specific business rules.

For a ChatGPT Apps component, register trusted, built HTML under a versioned
`ui://` URI and link a rendering tool to it:

```objc
static NSString * const OrdersUI = @"ui://orders/v1.html";

MCPResource *resource = [[MCPResource alloc]
    initWithName:@"orders-ui"
           title:@"Orders"
             URI:OrdersUI
     description:@"Interactive order results."
        MIMEType:MCPAppResourceMIMEType
            text:componentHTML
     annotations:nil
        metadata:@{ @"ui": @{} }
 contentMetadata:@{
     @"ui": @{
         @"prefersBorder": @YES,
         @"domain": @"https://orders.example.com",
         @"csp": @{
             @"connectDomains": @[@"https://api.orders.example.com"],
             @"resourceDomains": @[],
         },
     },
 }];
[mcp registerResource:resource error:NULL];

MCPTool *render = [[MCPTool alloc]
    initWithName:@"render_orders"
           title:@"Render orders"
     description:@"Displays authorized orders."
     inputSchema:@{ @"type": @"object", @"additionalProperties": @NO }
    outputSchema:@{
        @"type": @"object",
        @"properties": @{ @"order_ids": @{
            @"type": @"array", @"items": @{ @"type": @"string" }
        } },
        @"required": @[@"order_ids"],
        @"additionalProperties": @NO,
    }
     annotations:@{ @"readOnlyHint": @YES }
 securitySchemes:@[@{ @"type": @"noauth" }]
        metadata:@{
            @"ui": @{
                @"resourceUri": OrdersUI,
                @"visibility": @[@"model", @"app"],
            },
            @"openai/outputTemplate": OrdersUI,
            @"openai/widgetAccessible": @YES,
        }
         handler:^(NSDictionary *arguments, MCPRequestContext *context,
                   MCPToolCompletion completion) {
             completion([[MCPToolResult alloc]
                 initWithContent:@[@{ @"type": @"text", @"text": @"Ready." }]
                 structuredContent:@{ @"order_ids": authorizedOrderIDs }
                 metadata:@{ @"private_by_id": authorizedComponentData }
                 isError:NO], nil);
         }];
[mcp registerTool:render error:NULL];
```

The component must implement the MCP Apps `ui/*` postMessage bridge; optional
ChatGPT-only features may use capability-detected `window.openai` APIs. The
resource is executable code, not a ServerKit-rendered or sanitized view. Never
interpolate untrusted, secret, or per-user values into it. Return authorized
dynamic data through `structuredContent` or result `_meta`, and declare exact
component CSP origins. Result `_meta` is hidden from the model by compatible
hosts but remains visible to component JavaScript and the user. The default
resource limit is 5 MiB and can be changed with `maximumResourceTextLength`.

Client operation `_meta` is available as `context.requestMetadata`. It is
untrusted presentation context and must never be used for authentication,
tenant selection, or authorization.

Expose the server at `/mcp`:

```objc
#import <ServerKitMCP/ServerKitMCP.h>

SKMCPHTTPAdapter *mcpHTTP = [[SKMCPHTTPAdapter alloc]
    initWithServer:mcp
     endpointPath:@"/mcp"];

mcpHTTP.contextProvider = ^NSDictionary *(SKRequest *request) {
    // Use identity established by global authentication middleware. This
    // example reads an encrypted request-scoped session. OAuth deployments can
    // verify request.bearerToken with an app-owned verifier instead.
    NSString *principal = [request.session objectForKey:@"principal"];
    NSString *tenant = [request.session objectForKey:@"tenant"];
    return @{
        @"principal": principal ?: @"",
        @"tenant": tenant ?: @"",
    };
};

[app registerRoutesFromBuilder:mcpHTTP];
```

The adapter does not copy headers or credentials into the tool context. The
application must authenticate `/mcp` with global middleware or a trusted
reverse proxy and return only approved identifiers from `contextProvider`.
Every tool must then authorize its concrete object and action for that identity.
Connecting to the endpoint is not blanket authorization for every tool.

The HTTP adapter accepts one JSON-RPC object per POST. It requires
`Content-Type: application/json` and an `Accept` header containing both
`application/json` and `text/event-stream`. Notifications receive `202`. This
release does not advertise server-sent events, so GET and DELETE return `405`.
Resource templates, subscriptions, binary resources, prompts, local stdio, and
OAuth discovery are not included.

When an `Origin` header is present it is rejected by default. If a documented
browser client needs an origin, configure exact HTTP(S) origins only:

```objc
mcpHTTP.allowedOrigins = [NSSet setWithArray:@[
    @"https://example.com",
    @"https://admin.example.com:8443",
]];
```

Do not add wildcard or speculative client domains. Non-browser MCP clients that
omit `Origin` remain supported.

Before publishing an MCP endpoint:

- Terminate HTTPS at the maintained reverse proxy and keep ServerKit private.
- Configure ServerKit `allowedHosts`, request/body/concurrency bounds, and
  per-principal rate limits.
- Use least-privileged database/API credentials and authorize every tool call.
- Use strict, bounded schemas with `additionalProperties: @NO`.
- Mark read-only, destructive, and idempotent behavior accurately, but do not
  treat model-visible annotations as authorization controls.
- Require application-level confirmation or idempotency for costly,
  destructive, financial, or externally visible actions.
- Keep secrets, raw credentials, internal exceptions, and unauthorized records
  out of tool output and logs.
- Register only trusted, versioned component HTML and use exact CSP allowlists.
- Audit safe identity, tool, outcome, latency, and request ID fields without
  recording sensitive arguments or results.
- Test prompt-injection and cross-tenant cases as authorization attacks.

Connect MCP Inspector, ChatGPT, Claude, or another Streamable HTTP client to the
public HTTPS URL ending in `/mcp`. Re-check each client's current documentation
before publishing; protocol support and product setup can change independently
of this ServerKit release.

## Responses

Choose one response per request and pass it to the completion. These are independent examples.

```objc
finish([SKResponse text:@"ok"]);
finish([SKResponse html:@"<h1>Welcome</h1>"]);
finish([SKResponse json:@{@"ok": @YES}]);
finish([SKResponse created:@{@"id": @42}]);
finish([SKResponse noContent]);
finish([SKResponse redirectTo:@"/login"]);
finish([SKResponse badRequest:@"Email is required"]);
finish([SKResponse unauthorized]);
finish([SKResponse forbidden]);
finish([SKResponse notFound]);
finish([SKResponse conflict:@"Email already registered"]);
finish([SKResponse unprocessableEntity:@{@"email": @"Invalid"}]);
finish([SKResponse internalServerError]);
```

`request.params` and `request.query` expose path and query parameters. `request.json` gives the top-level JSON dictionary or nil. Use `request.jsonBody` for other JSON types.

ServerKit exposes common status codes, header names, cache directives, and UTF-8
content types so applications do not need to repeat fragile string literals:

```objc
SKHTTPStatusOK
SKHTTPStatusNotFound
SKHTTPHeaderCacheControl
SKHTTPCacheControlNoStore
SKHTTPContentTypeHTMLUTF8
SKHTTPContentTypeJSONUTF8
SKHTTPContentTypeTextPlainUTF8
```

Custom body and headers:

```objc
NSData *body = [@"custom" dataUsingEncoding:NSUTF8StringEncoding];
return [SKResponse responseWithStatus:SKHTTPStatusOK
                                 body:body
                          contentType:SKHTTPContentTypeTextPlainUTF8
                              headers:@{ @"X-App-Version": @"1" }];
```

HTML responses can include explicit status and headers while keeping the content
type centralized:

```objc
return [SKResponse html:html
                 status:SKHTTPStatusOK
                headers:@{ SKHTTPHeaderCacheControl: SKHTTPCacheControlNoStore }];
```

Do not set framing headers such as `Content-Length` or `Connection` manually.

## Streaming responses

Return a stream from an ordinary async route. This example sends two
server-sent events and ends the response. Try `curl -N http://127.0.0.1:3000/events`.

```objc
[app get:@"/events" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
    __block NSUInteger index = 0;
    NSArray *messages = @[@"started", @"finished"];
    finish([SKResponse eventStreamWithNextChunk:^(SKHTTPChunkCompletion send) {
        if (index == messages.count) {
            send(nil, nil);
            return;
        }
        NSString *message = messages[index++];
        send([SKResponse eventWithData:message name:@"progress"
                            identifier:@(index).stringValue], nil);
    } onClose:^(BOOL finished) {
        NSLog(@"Stream %@", finished ? @"finished" : @"aborted");
    }]);
}];
```

For binary or text chunks use
`[SKResponse streamWithStatus:200 contentType:@"application/octet-stream" headers:@{} nextChunk:producer onClose:cleanup]`.
The transport sends the headers first, then asks for one chunk at a time
on a serial queue. It asks again only after the previous chunk drains.
Call `send` once per pull, immediately or asynchronously. Return promptly
and keep application queues bounded. The in-process test response exposes
`stream.nextChunk` so tests can drive the producer directly.

- Send 1 byte to 1 MiB per chunk. Framing and data count toward
  `maxAggregateResponseBytes`. Send `nil, nil` to finish normally or
  `nil, error` to abort. Invalid chunks and exhausted capacity abort the
  connection because headers have already been sent.
- Each pull and each write has its own `requestTimeout` window. For quiet
  event streams send a comment heartbeat before that deadline. Stop
  subscriptions in `onClose`. A successful close means the transport wrote
  the final chunk. It does not acknowledge receipt by the peer.
- HTTP/1.1 uses chunked encoding. HTTP/1.0 receives 505. HEAD skips the
  producer. SSE sets UTF-8, cache and nginx buffering headers. Event IDs
  are optional. Read `Last-Event-ID` in your route and implement replay
  from your own event store when needed.

## Cookies and encrypted sessions

Incoming cookies are available by their case-sensitive names. Values remain
encoded exactly as the client sent them:

```objc
NSString *theme = request.cookies[@"theme"];
```

Return a cookie by adding it to a response. Cookies default to `Secure`,
`HttpOnly`, `SameSite=Strict`, `Path=/`, and host-only scope:

```objc
SKCookie *cookie = [SKCookie cookieWithName:@"preference" value:@"compact"];
return [[SKResponse text:@"saved"] responseBySettingCookie:cookie];
```

Cookie names and values must already use safe RFC 6265 characters; ServerKit
does not silently percent-encode or decode them. Multiple cookies may be added
to one response. Delete a default-path cookie with:

```objc
return [[SKResponse text:@"deleted"]
    responseByDeletingCookieNamed:@"preference"];
```

For Rails-style, database-free sessions, generate a 32-byte secret once and
provide its standard base64 form through the environment:

```sh
openssl rand -base64 32
```

```objc
NSError *error = nil;
NSString *encodedSecret =
    [app.environment requiredVariableForName:@"SERVERKIT_SESSION_SECRET"
                                       error:&error];
if (encodedSecret == nil) {
    NSLog(@"Missing session secret: %@", error.localizedDescription);
    return 1;
}

SKCookieSessionMiddleware *sessions =
    [[SKCookieSessionMiddleware alloc] initWithBase64EncodedSecret:encodedSecret];
[app useMiddleware:sessions];
```

Register it before authentication or other middleware that reads
`request.session`.

Do not commit this secret or generate a new one at process startup. Changing it
invalidates existing sessions. The middleware uses independent encryption and
authentication keys, a fresh random IV for every write, authenticated expiry,
and a versioned encrypted cookie. The default authenticated lifetime is one
hour and the default maximum JSON payload is 2048 bytes.

Routes can then store JSON-compatible values:

```objc
request.session[@"user_id"] = @42;
request.session[@"oauth_state"] = state;

NSString *savedState = request.session[@"oauth_state"];
[request.session removeObjectForKey:@"oauth_state"];
```

Invalidate the complete session on logout:

```objc
[request.session invalidate];
return [SKResponse text:@"signed out"];
```

The defaults intentionally require HTTPS and `SameSite=Strict`. A normal OAuth
authorization-code callback is a cross-site top-level navigation, so an OAuth
flow that keeps its state in this session will usually need an explicit Lax
setting before middleware registration:

```objc
sessions.sameSitePolicy = SKCookieSameSitePolicyLax;
```

Keep `Secure` and `HttpOnly` enabled. For local plain-HTTP development only,
disabling `secure` also requires changing the cookie name so it no longer uses
the `__Host-` prefix. Cookie authentication still requires CSRF defenses for
state-changing routes:

```objc
SKOriginPolicy *originPolicy =
    [SKOriginPolicy policyWithAllowedOrigins:
        [NSSet setWithObject:@"https://app.example.com"]];
[app useMiddleware:[[SKOriginPolicyMiddleware alloc] initWithOriginPolicy:originPolicy]];
[app useMiddleware:[[SKCSRFMiddleware alloc] init]];
```

Do not mutate state from GET handlers; validate OAuth `state`; and validate
`Origin`/`Referer` or use a CSRF token for POST, PUT, PATCH, and DELETE.

Cookie sessions cannot immediately revoke a copied cookie. Store only small
references and short-lived OAuth material, not authoritative permissions,
account balances, or other mutable security state. Use a server-side session
store when immediate revocation or long-lived refresh-token custody is needed.

## Middleware

Middleware can inspect requests, complete early, or call
`next(request, completion)`. Middleware runs in registration order. Define
middleware as a class conforming to `SKMiddleware` or its explicit
`SKAsyncMiddleware` refinement:

```objc
@interface RequestLoggingMiddleware : NSObject <SKMiddleware>
@end

@implementation RequestLoggingMiddleware

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    NSDate *startedAt = [NSDate date];
    next(request, ^(SKResponse *response) {
        NSLog(@"%@ %@ -> %ld", request.method, request.path, (long)response.statusCode);
        completion(response);
    });
}

@end
```

Register an instance globally:

```objc
[app useMiddleware:[[RequestLoggingMiddleware alloc] init]];
```

Middleware can stop the chain by completing without calling `next`:

```objc
@interface AuthenticationMiddleware : NSObject <SKMiddleware>
@end

@implementation AuthenticationMiddleware

- (void)interceptRequest:(SKRequest *)request
               nextAsync:(SKAsyncNext)next
              completion:(SKRouteCompletion)completion {
    NSString *token = request.bearerToken;
    if (token == nil) {
        completion([SKResponse json:@{ @"error": @"Unauthorized" } status:401]);
        return;
    }
    next(request, completion);
}

@end
```

To apply middleware only to a group of routes, register those routes with a
shared path prefix and middleware list:

```objc
AuthenticationMiddleware *auth = [[AuthenticationMiddleware alloc] init];

[app registerRoutesWithPrefix:@"/admin"
                  middleware:@[ auth ]
                      routes:^(SKRouteGroup *admin) {
    [admin get:@"/dashboard" asyncHandler:^(SKRequest *request,
                                              SKRouteCompletion completion) {
        completion([SKResponse text:@"Admin dashboard"]);
    }];
}];
```

The grouped route above is available at `/admin/dashboard`. Middleware
registered with `useMiddleware:` remains global. Middleware can also be scoped
to one route:

```objc
[app post:@"/oauth"
 middleware:@[signatureMiddleware]
 asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    completion([SKResponse json:@{ @"status": @"ok" }]);
 }];
```

ServerKit shares each registered middleware instance across concurrent
requests. Middleware properties that can change must therefore be protected by
a lock, a serial queue, or another thread-safe mechanism.

Built-in fixed-window rate limiter:

```objc
SKRateLimitMiddleware *rateLimiter =
    [[SKRateLimitMiddleware alloc] initWithMaxRequests:120 perTimeInterval:60.0];
[app useMiddleware:rateLimiter];
```

For production, keep rate limiting at the reverse proxy too.

## Static Files

Serve local files from a directory:

```objc
NSString *publicPath = [[[NSFileManager defaultManager] currentDirectoryPath]
    stringByAppendingPathComponent:@"Public"];
[app serveStaticFilesFromDirectory:publicPath atPathPrefix:@"/assets"];
```

Hidden files and path traversal attempts are rejected, including visible symlinks
that resolve to hidden files or hidden directory indexes. Visible in-root
symlinks remain supported. Only regular files are read, and each read is bounded
by `configuration.maxAggregateResponseBytes`; oversized static files return 503.
This per-file bound is separate from the transport's aggregate write budget.

Incoming paths are strictly validated before routing or middleware. Dot segments
(including encoded variants), repeated slashes, backslashes, encoded separators,
malformed escapes, invalid decoded UTF-8, controls and nested `%HH` escapes are
rejected with 400. Valid paths retain their encoded spelling; the router does
not normalize them into different routes. A single trailing slash, ordinary
dotted names, escaped spaces and escaped Unicode remain supported. Query values
are separate from the path policy. `.well-known` is a valid route name, but the
static server's additional hidden-file policy still applies to static trees.

ServerKit also permanently reserves high-confidence secret and diagnostics
paths. Hidden path components other than a root `.well-known`, `.env` and other
environment files, common backup variants, repository/credential metadata,
private-key and configuration filenames, and common diagnostic endpoints such
as `/server-status`, `/actuator/env`, and `/debug/pprof` receive a plain 404.
This happens before middleware, application body processing, route or custom
error handlers, and WebSocket upgrade authorization, for every HTTP method.
Matching is case-insensitive after one percent-decoding pass. Do not register
application routes at these reserved paths; use a more specific application
namespace such as `/api/environment` when environment-related application data
is intentional.

For production apps,
static assets are usually better served by nginx, Caddy, a CDN, or object
storage.

## HTML Rendering With ViewKit

ViewKit is a separate framework with an intentionally small, escaping-first
template language. Import it and create a renderer rooted at your application's
`Views` directory:

```objc
#import <ViewKit/ViewKit.h>

NSString *viewsPath = [[[NSFileManager defaultManager] currentDirectoryPath]
    stringByAppendingPathComponent:@"Views"];
VKFileTemplateRenderer *renderer =
    [[VKFileTemplateRenderer alloc] initWithViewsDirectory:viewsPath];
```

Values are HTML-escaped automatically. Dotted names read nested dictionaries:

```html
<h1>{{pageTitle}}</h1>
<p>Written by {{author.name}}</p>
```

For example, `<Admin & Editor>` renders as
`&lt;Admin &amp; Editor&gt;`. There is no unescaped interpolation directive.

### Loops

`each` iterates an `NSArray`. Dictionary items expose their keys, `this` refers
to the current item, and `@index` is the zero-based index:

```html
<ul>
{{#each posts}}
  <li>{{@index}}: {{title}} by {{author.name}}</li>
{{else}}
  <li>No posts yet.</li>
{{/each}}
</ul>
```

For an array of strings or numbers, use `{{this}}`. A missing or null collection
is treated as empty. A non-array collection is a render error.

### Partials

Use a fixed partial name relative to `Views`. For example:

```html
{{#each posts}}
  {{> shared/post}}
{{/each}}
```

With `Views/shared/post.html`:

```html
<article>
  <h2>{{title}}</h2>
  <p>{{summary}}</p>
</article>
```

Partials inherit the current loop item and the root locals. Partial names cannot
be supplied dynamically. Traversal, hidden paths, symlinks, partial cycles, and
excessive nesting are rejected.

### Browser JavaScript

ViewKit does not run JavaScript on the server. External scripts served from
`Public` execute normally in the user's browser. Inline executable script bodies
are rejected. To provide dynamic data to browser JavaScript, place
`{{json value}}` inside a non-executable `application/json` script element:

```html
<script type="application/json" id="page-data">{{json pageData}}</script>
<script src="/assets/posts.js"></script>
```

Then read it in `Public/posts.js`:

```js
const element = document.getElementById("page-data");
const pageData = JSON.parse(element.textContent);
```

The JSON directive accepts JSON-compatible dictionaries, arrays, strings,
numbers, booleans, and null. ViewKit escapes characters that could terminate the
script element, including a value containing `</script>`.

For security, inline executable scripts and all dynamic directives inside
executable `<script>`, `<style>`, HTML comments, tags, and attributes are
rejected. This means templates such as
`href="{{url}}"`, `onclick="{{code}}"`, and
`<script>const value = {{json value}}</script>` intentionally fail. Keep HTML
structure, attributes, asset URLs, and executable code static in this version.

### Rendering A Response

Pass dictionaries and arrays prepared by the route handler rather than relying
on model method calls. ViewKit performs dictionary lookup only.

```objc
[app get:@"/posts" asyncHandler:^(SKRequest *request, SKRouteCompletion completion) {
    NSDictionary *locals = @{
        @"pageTitle": @"Posts",
        @"posts": @[
            @{ @"title": @"First post", @"summary": @"Hello" },
            @{ @"title": @"Second post", @"summary": @"Welcome" }
        ],
        @"pageData": @{ @"canCreate": @YES }
    };

    NSError *renderError = nil;
    NSString *html = [renderer renderTemplateNamed:@"posts/index"
                                            locals:locals
                                             error:&renderError];
    if (html == nil) {
        NSLog(@"Template render failed: %@", renderError.localizedDescription);
        completion([SKResponse text:@"Internal Server Error" status:500]);
        return;
    }

    completion([SKResponse html:html]);
}];
```

The defaults limit each template file to 256 KiB, completed output to 2 MiB,
aggregate loop iterations to 10,000, and nesting to 16 levels. Applications may
lower these limits with `maximumTemplateBytes`, `maximumRenderedBytes`,
`maximumLoopIterations`, and `maximumNestingDepth`.

## HTTP And Security Settings

New apps bind to `127.0.0.1` by default. Put production apps behind a maintained
reverse proxy for TLS, HTTP/2, request buffering, compression, and edge-level
limits.

Important runtime settings:

```objc
app.configuration.bindAddress = @"127.0.0.1";
app.configuration.maxConcurrentConnections = 64;
app.configuration.maxConcurrentRequests = 8;
app.configuration.maxRequestBodyBytes = 1024 * 1024;
app.configuration.requestHeaderTimeout = 10.0;
app.configuration.requestBodyTimeout = 30.0;
app.configuration.connectionTimeout = 30.0;
app.configuration.enableKeepAlive = YES;
app.configuration.maxKeepAliveRequests = 100;
app.configuration.keepAliveIdleTimeout = 5.0;
app.configuration.rejectMalformedJSONRequests = YES;
```

HTTP/1.1 keep-alive is enabled by default, including in production. Idle
connections count toward the connection limit. Set `enableKeepAlive` to `NO`
to close after each response.

ServerKit decodes query parameters, captures path parameters and parses cookies
on first use. It also defers JSON parsing until a handler reads the JSON body
or its error, unless `rejectMalformedJSONRequests` requires validation before
the handler runs. Request fields remain available after the connection closes.

Production apps should set host and proxy trust explicitly:

```objc
app.configuration.allowedHosts = [NSSet setWithObject:@"example.com"];
app.configuration.trustedProxyAddresses = [NSSet setWithObject:@"127.0.0.1"];
```

If `trustedProxyAddresses` is empty, forwarded headers are ignored. Only trust
addresses for proxies you control.

Request body and header logging are off by default. Enable them only in safe
development contexts or with careful redaction:

```objc
app.configuration.logRequestHeaders = YES;
app.configuration.logRequestBody = YES;
app.configuration.maxLoggedRequestBodyBytes = 4096;
app.configuration.redactedRequestHeaderNames = [NSSet setWithObjects:
    @"authorization", @"cookie", @"set-cookie", nil];
```

## Multiple Worker Processes

One ServerKit process uses every core for request handling, but one process
also means one heap, one set of locks, and one failure domain. Running several
worker processes that share one listening socket is how Puma, Unicorn, and
uvicorn deploy, and ServerKit supports the same model:

```objc
app.configuration.workerCount = 4;   // or SERVERKIT_WORKERS=4 in the environment
app.port = port;
return [app run];
```

With a worker count above 1, `run` calls `listenOnPort:`, which makes the process a
**supervisor**:

1. It runs the `onSupervisorStart:` handlers.
2. It opens the listening socket once (honoring `bindAddress` and
   `listenBacklog`).
3. It starts `workerCount` copies of its own executable, with the same
   arguments and environment. Each copy runs your `main()` again up to its own
   `-listenOnPort:` call, which detects that it is a worker and serves on the
   shared socket instead of opening one. The kernel spreads new connections
   across the workers.
4. It restarts workers that exit, with the usual backoff, and logs each
   worker's output prefixed with its name (`[web.1] ...`).

The supervisor itself serves no requests. `SERVERKIT_WORKERS`, when set,
overrides `workerCount`; valid counts are 1 to 64. With a count of 1 nothing
changes: there is one process, as before. Debug with one worker to attach directly to the process serving requests.

### Per-process setup

Code before `-listenOnPort:` runs in the supervisor and again in every worker.
Keep it to configuration and route registration, and put per-process work in
the lifecycle hooks:

```objc
[app onSupervisorStart:^(SKEnvironment *environment) {
    // Once per deployment, before any worker starts: migrations, warm-up checks.
}];

[app onWorkerStart:^(SKWorker *worker) {
    // In every worker, before it accepts connections.
    PGKConnectionPool *pool = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                                    maximumConnections:8];
    [app manageResource:pool];
    if (worker.isPrimary) {
        // Exactly one process (worker 0): start recurring or singleton work here.
    }
}];
```

Both hooks run before startup is locked, so they may call `manageResource:`
and `onShutdown:`; resources registered in a worker are closed when that worker
stops. With one process both hooks still run, supervisor handlers first, and
the process is worker 0 of 1. `app.worker` returns the current `SKWorker` (index,
count, `isPrimary`, process ID) once the process is serving, and
`app.isSupervisor` is YES in a supervisor. A restarted worker keeps its index,
so worker 0 stays the primary.

### What is per process

Every worker has its own memory. Anything kept in memory is per worker:

- `SKRateLimitMiddleware` counts per worker, so the effective limit is
  `workerCount` times the configured one. ServerKit logs a warning when it is
  installed globally with several workers. Rate limit at the reverse proxy, or
  in shared storage, for one shared limit.
- In-memory caches, counters, and in-process job queues are per worker. Durable
  PostgreSQL jobs are shared, because they live in the database.
- `maxConcurrentConnections`, `maxConcurrentRequests`, and the aggregate body
  and WebSocket budgets apply to each worker. Size them per worker; total
  capacity is `workerCount` times as large.
- Database pools are per worker: size each so that `workerCount` pools fit the
  database's connection limit.
- WebSocket connections live in the worker that accepted them. Broadcasting to
  every connected client needs a shared channel, such as PostgreSQL
  `LISTEN`/`NOTIFY`.

Encrypted cookie sessions need nothing extra; every worker reads the same
secret.

### Signals, rolling restarts, and failures

- `SIGTERM` or `SIGINT` to the supervisor stops every worker gracefully (each
  drains within `gracefulShutdownTimeout`), then runs the supervisor's
  shutdown handlers and returns from `-listenOnPort:`. A process-group signal,
  such as Control-C in a terminal, reaches the workers directly and has the
  same effect.
- `SIGHUP` to the supervisor replaces the workers one at a time: it starts a
  new worker, waits until that worker reports it is serving, then stops the old
  one gracefully. The listening socket stays open throughout, so no connection
  is refused. Because new workers start from the executable path again, this
  is how to deploy a new build without a gap: replace the executable, then `kill -HUP <supervisor pid>`. If a new worker
  fails to start or does not report ready within 30 seconds, the old worker
  keeps serving and the restart stops there. Code that runs in the supervisor
  (the `onSupervisorStart:` handlers and the worker count) only changes on a
  full restart.
- During a rolling restart the old and new worker with the same index run side
  by side for a moment, so two processes can briefly see `isPrimary`. Make
  primary-only work tolerate that, for example with a database lock.
- A worker whose supervisor disappears (even through `SIGKILL`) notices and
  stops gracefully.
- If a worker keeps failing (more than 5 restarts within 60 seconds after
  running less than 30 seconds each time), the supervisor stops all workers
  and exits with status 1, so an outer service manager restarts or alerts
  rather than leaving the app running with missing capacity.

Keep-alive connections held by an old worker are closed as it stops; clients
reconnect, and a request that was in flight on such a connection is answered
before the connection closes.

### Logging

Worker output reaches the supervisor's stdout and stderr, each line prefixed
with the worker name. The supervisor logs `supervisor_started` (with the bound
port), `workers_ready`, rolling restart progress, and worker exits. Each
worker's `app_started` event includes `worker: <index>/<count>`.

### Choosing a worker count

One ServerKit process already uses every core: unlike a Puma or uvicorn
worker, it is multi-threaded. Workers therefore buy isolation (a crash or a
memory leak takes down one worker, and deploys can roll), not throughput on a
machine that one process already keeps busy. Each worker gets an even share of
the cores for its connection queues, but every process still has its own
thread pool, so many workers on few cores mean more threads than cores and
longer tail latency. On an 8-core laptop, 8 workers served about the same
requests per second as one process, with a p99 latency around 100 ms instead of
about 3 ms.

Use 1 worker unless you need the isolation; then start with 2, and measure
before going higher.

## SQLite

use sqlite for a local database on one machine. the sdk links the system sqlite library.
on ubuntu, install `libsqlite3-dev` when building from source. if you link the macos
frameworks by hand, add SQLiteKit, DatabaseKit and `libsqlite3.tbd`.

```sh
serverkit new Todo --modules sqlite
cd Todo
echo 'CREATE TABLE tasks(id INTEGER PRIMARY KEY, title TEXT NOT NULL);' > Database/Migrations/001_tasks.sql
serverkit db:migrate
serverkit db:schema --json
serverkit run
```

the new app sets `app.database` to a lazy connection. the first query opens
`Database/app.sqlite3`. set `SERVERKIT_SQLITE_PATH` to use another local file.
create the parent directory first. keep the database, its wal and its shared
memory file outside public directories and version control.

run `serverkit add sqlite` to link the module in an existing project. if the
entry point has no sqlite setup, import `<SQLiteKit/SQLiteKit.h>` and add this
after creating the app. when both database modules are enabled, choose the
app database in your code and set just one target for cli commands.

```objc
SQLiteConnection *db = [SQLiteConnection connectionFromEnvironment];
app.database = db;
```

use the existing DatabaseKit methods. for example, inside a request handler
with a validated title and a captured connection, insert a task and read its id.

```objc
NSError *error = nil;
DBKResult *result = [db execute:@"INSERT INTO tasks(title) VALUES (?) RETURNING id"
                     parameters:@[title] error:&error];
if (!result) {
    finish([SKResponse internalServerError]);
    return;
}
finish([SKResponse json:result.rows.firstObject.values]);
```

bind strings, numbers, data and `NSNull`. use `?` or consecutive `$1`, `$2`
parameters. send one statement per call. rows contain native numbers, strings,
data and `NSNull`. convert binary data before sending json. write sqlite sql
in migrations and queries. postgres casts, schemas and functions do not carry over.

each connection serializes calls on the calling thread. share one per worker
and open it after worker startup. run queries on the default request executor
or a background queue. keep transactions short. file databases use wal and
foreign keys. sqlite allows one writer at a time across processes. ordinary
queries have a five second deadline. use `RETURNING` to get inserted ids.
the driver clears the previous insert id between independent calls. use a
session or transaction to keep it across statements. connection-wide counters
such as `total_changes()` span requests. use `result.rowsAffected` for one
statement. the deadline overload also bounds the
wait for a lock. long queries check for cancellation during execution.

use `performTransactionWithOptions:deadline:block:error:` with nil options
for a write transaction. it uses `BEGIN IMMEDIATE`. use the supplied handle
only inside its block and on the same thread. use `performSavepoint:error:`
for nested work. a failed statement, exception or NO return rolls back the
current scope. local settings, read-only transactions, repeatable read and
automatic retries are unsupported. use postgres for durable jobs.

`serverkit test` uses a fresh in-memory database per environment connection.
create the test schema in the test itself. to open one explicitly, use
`[[SQLiteConnection alloc] initWithPath:@":memory:"]`.

`db:schema`, `context --with-db` and the development mcp tool `describe_schema`
inspect an existing file read-only. mcp requires `--allow-db`. set
`SERVERKIT_SQLITE_PATH` explicitly outside a generated sqlite project.
`db:migrate` operates on disk. it applies all pending files in one transaction
and waits up to 60 seconds for the batch, including lock waits.

## PostgreSQL Setup

PostgresKit uses PostgreSQL through `libpq`. The project can compile without a
local PostgreSQL server, but running database code needs `libpq` and a reachable
database.

Create a development database:

```sh
createdb myapp_development
```

Use a local database URL:

```sh
export SERVERKIT_DATABASE_URL='postgres:///myapp_development'
```

For remote production PostgreSQL, require TLS verification in the connection
string:

```sh
export SERVERKIT_DATABASE_URL='postgres://user:password@db.example.com/myapp_production?sslmode=verify-full&sslrootcert=/path/to/root.crt'
```

Security defaults currently enforced by PostgresKit include:

- Remote TCP connections require `sslmode=verify-full`.
- Remote TCP connections require `sslrootcert=...`.
- Local Unix-socket and loopback connections are allowed for development/test.
- `service=` connection strings are rejected.
- Implicit libpq endpoint, TLS, and service environment settings are rejected.
- A default `connect_timeout` is added when missing.
- Statement, lock, and idle-transaction timeouts are set on sessions.
- Pooled connections are reset before reuse.
- Unqualified application objects resolve to `public` by default. PostgreSQL
  still searches `pg_catalog` implicitly before the configured application
  schema.

Prefer `PGKConnectionPool` for request handlers:

```objc
PGKConnectionPool *database = [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                                               maximumConnections:5];
database.checkoutTimeout = 1.0;
[app manageResource:database];
```

`manageResource:` closes app-owned resources during graceful shutdown.

To use a schema other than `public`, configure it when creating the connection
or pool. Schema names are validated as identifiers and system schemas cannot be
selected:

```objc
PGKConnectionPool *database =
    [[PGKConnectionPool alloc] initWithConnectionString:databaseURL
                                     maximumConnections:5
                                       applicationSchema:@"myapp"];
```

For production, the application schema must be owned by a trusted role. Revoke
schema creation from unrelated roles; on PostgreSQL versions where `public`
grants creation broadly, provision it with SQL similar to:

```sql
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO myapp;
```

## Running SQL

DatabaseKit is SQL-first. Write SQL yourself and pass user-controlled values as
parameters.

```objc
DBKResult *result = [database execute:@"SELECT id, title FROM posts WHERE id = $1::bigint"
                           parameters:@[ request.params[@"id"] ?: @"" ]
                             deadline:request.deadline
                                error:&error];
```

Do not interpolate request values into SQL strings. Tables in the configured
application schema can use normal unqualified names such as `posts`.

## Transactions

`-execute:` on a pool runs each statement on whichever connection is free, and
the pool rolls back each connection when it is returned. Sending `BEGIN` and
`COMMIT` through `-execute:` therefore does not make a transaction. Use
`-performTransactionWithOptions:deadline:block:error:` instead. It is available
on `PGKConnectionPool` and `PGKConnection` (both conform to
`DBKTransactionalDatabase`).

```objc
NSError *error = nil;
__block NSString *orderID = nil;
BOOL committed =
    [database performTransactionWithOptions:nil
                                   deadline:request.deadline
                                      block:^BOOL(id<DBKTransaction> transaction,
                                                  NSError **blockError) {
    DBKResult *stock =
        [transaction execute:@"SELECT quantity FROM products WHERE id = $1::bigint FOR UPDATE"
                  parameters:@[ productID ]
                       error:blockError];
    if (stock == nil) {
        return NO;
    }
    if ([[stock.rows.firstObject stringForColumn:@"quantity"] integerValue] < 1) {
        *blockError = [NSError errorWithDomain:@"App" code:1 userInfo:nil];
        return NO;
    }
    DBKResult *order =
        [transaction execute:@"INSERT INTO orders (product_id) VALUES ($1::bigint) RETURNING id"
                  parameters:@[ productID ]
                       error:blockError];
    orderID = [order.rows.firstObject stringForColumn:@"id"];
    return order != nil &&
           [transaction execute:@"UPDATE products SET quantity = quantity - 1 WHERE id = $1::bigint"
                     parameters:@[ productID ]
                          error:blockError] != nil;
} error:&error];
```

Rules:

- The transaction commits only when the block returns YES and every statement
  succeeded. It rolls back when the block returns NO, a statement fails, or the
  block raises. The connection is always returned before the method returns,
  and an exception is re-raised after the rollback.
- When the block returns NO with an error, that error is returned unchanged. A
  failed statement with no block error is returned as
  `PGKConnectionErrorTransactionAborted`, with the statement's error as
  `NSUnderlyingErrorKey`.
- Run every statement through the `transaction` handle. Calling the same pool or
  connection inside the block returns `PGKConnectionErrorTransactionMisuse`,
  because that statement would run outside the transaction.
- The handle is valid only inside the block and only on the calling thread.
- Do not send `BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT`, `RELEASE`, `END`, or
  `SET TRANSACTION` through the handle; they are rejected. Use savepoints for
  nested work.
- A transaction holds one pooled connection for the whole block. Keep blocks
  short, and do not make network calls or wait on other work inside them. Size
  the pool for the number of handlers that run transactions at the same time.
- `DBKModelContext` works inside a transaction:
  `[[DBKModelContext alloc] initWithDatabase:transaction]`.

### Transaction options

```objc
DBKTransactionOptions *options = [DBKTransactionOptions defaultOptions];
options.isolationLevel = DBKIsolationLevelSerializable;  // default ReadCommitted
options.readOnly = NO;                                  // default NO
options.maximumAttempts = 3;                            // default 1, at most 10
options.localSettings = @{ @"app.tenant_id": tenantID };
```

- `maximumAttempts` retries only serialization failures (SQLSTATE `40001`) and
  deadlocks (`40P01`), with a short backoff, while the deadline allows. The
  whole block runs again, so it must have no effects outside the database.
  `transaction.attempt` reports the current attempt, starting at 1.
- `localSettings` are applied with `set_config(name, value, true)` right after
  the transaction begins and end with it. Names must have the form
  `namespace.name` (letters, digits, underscores), so built-in settings such as
  `role` and `search_path` cannot be changed this way. Values are bound as
  parameters. Read them in SQL or row-level security policies with
  `current_setting('app.tenant_id', true)`.

### Savepoints

A failed statement aborts the whole transaction. To try something that may fail
and continue, run it in a savepoint:

```objc
NSError *duplicateError = nil;
BOOL inserted = [transaction performSavepoint:^BOOL(id<DBKTransaction> nested,
                                                    NSError **nestedError) {
    return [nested execute:@"INSERT INTO tags (name) VALUES ($1)"
                parameters:@[ name ]
                     error:nestedError] != nil;
} error:&duplicateError];
if (!inserted && !PGKErrorIsUniqueViolation(duplicateError, @"tags_name_key")) {
    *blockError = duplicateError;
    return NO;
}
// The outer transaction is still usable here.
```

When the savepoint block returns NO, raises, or a statement inside it fails,
only the work since the savepoint is rolled back. For idempotent inserts,
`INSERT ... ON CONFLICT DO NOTHING RETURNING ...` followed by a `SELECT` avoids
the error round trip altogether.

### Sessions

Use a session when several statements or transactions must share one
connection, for example to hold a session-level advisory lock:

```objc
BOOL ok = [database performWithSessionDeadline:deadline
                                         block:^BOOL(id<DBKSession> session,
                                                     NSError **blockError) {
    if ([session execute:@"SELECT pg_advisory_lock($1::bigint)"
              parameters:@[ @(lockID) ]
                   error:blockError] == nil) {
        return NO;
    }
    return [session performTransactionWithOptions:nil
                                         deadline:deadline
                                            block:^BOOL(id<DBKTransaction> transaction,
                                                        NSError **transactionError) {
        return [transaction execute:@"UPDATE jobs SET state = 'running' WHERE id = $1::bigint"
                         parameters:@[ jobID ]
                              error:transactionError] != nil;
    } error:blockError];
} error:&error];
```

The session is reset when the block returns (`ROLLBACK`, then `DISCARD ALL`),
which also releases its advisory locks.

### Deadlines

One deadline covers waiting for a connection, `BEGIN`, settings, every
statement, and `COMMIT`. Statements must finish `commitReserve` before the
deadline (0.25 seconds by default, configurable on the pool or connection) so
the commit has time to run. If the deadline passes before `COMMIT` is sent, the
transaction rolls back and returns `PGKConnectionErrorQueryCancelled`.

### Errors

Errors reported by PostgreSQL use `PGKConnectionErrorQueryFailed` and carry:

| `userInfo` key | Value |
|---|---|
| `PGKSQLStateErrorKey` | SQLSTATE, for example `23505` |
| `PGKConstraintNameErrorKey` | Violated constraint, when reported |
| `PGKSchemaNameErrorKey`, `PGKTableNameErrorKey`, `PGKColumnNameErrorKey` | Object names, when reported |

`localizedDescription` is `SEVERITY: primary message`. PostgreSQL's DETAIL text
can contain row values, so it is available only through
`PGKErrorDiagnosticDetail(error)` and prints as `<redacted>` when the error is
logged. Do not log the detail in production.

Helpers look through `NSUnderlyingErrorKey`, so they work on transaction
errors too:

```objc
PGKErrorSQLState(error);                        // @"23505", or nil
PGKErrorIsUniqueViolation(error, @"posts_slug_key");
PGKErrorIsSerializationFailure(error);         // 40001 or 40P01
```

Transaction error codes:

| Code | Meaning |
|---|---|
| `PGKConnectionErrorTransactionAborted` | A statement failed, the block returned NO without an error, or PostgreSQL rejected `COMMIT`. Nothing was committed. |
| `PGKConnectionErrorCommitOutcomeUnknown` | The connection failed while `COMMIT` was in flight. The transaction may or may not have committed. |
| `PGKConnectionErrorTransactionMisuse` | Transaction-control SQL inside a block, a handle used after its block, or a nested call on the same pool or connection. |

`PGKConnectionErrorCommitOutcomeUnknown` is never retried automatically. Make
writes idempotent (for example with a unique request or idempotency key) so a
client can safely repeat the whole request, or check whether the work landed
before trying again.

A server-reported SQL error does not close a healthy connection. If the
connection itself fails during a transaction, later statements in that
transaction fail instead of reconnecting, so nothing runs outside the
transaction.

`SKMockDatabase` does not implement transactions yet. Test transaction code
against a PostgreSQL test database, as the PostgresKit integration tests do.

## Model Mapping

DatabaseKit can map result rows into Objective-C objects. This is separate from
query generation.

```objc
@interface Post : NSObject <DBKModel>
@property (nonatomic, copy) NSString *postID;
@property (nonatomic, copy) NSString *title;
@end

@implementation Post
+ (NSString *)tableName { return @"public.posts"; }
+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{ @"id": @"postID", @"title": @"title" };
}
@end
```

Map one row:

```objc
Post *post = [DBKModelMapper modelOfClass:[Post class]
                                  fromRow:result.rows.firstObject
                                    error:&error];
```

Map many rows:

```objc
NSArray<Post *> *posts = [DBKModelMapper modelsOfClass:[Post class]
                                              fromRows:result.rows
                                                error:&error];
```

## Querying And Mapping Custom Database Results

Use raw, parameterized SQL for every query shape, including joins, aggregates,
CTEs, window functions, and PostgreSQL-specific operators. DatabaseKit does not
limit complex reads to one table or to persistable models.

For a complex result, give every selected value a unique SQL alias and map that
flat row into a purpose-built read model. This is object mapping, not a C-style
cast: `DBKModelMapper` creates the object and assigns the mapped row values to
its Objective-C properties. PostgresKit currently returns each non-NULL column
as an `NSString`; use string properties for direct mapping, or convert values
deliberately in a custom setter or after mapping.

```objc
@interface PostSummary : NSObject <DBKModel>
@property (nonatomic, copy) NSString *postID;
@property (nonatomic, copy) NSString *postTitle;
@property (nonatomic, copy) NSString *authorID;
@property (nonatomic, copy) NSString *authorName;
@property (nonatomic, copy) NSString *commentCount;
@end

@implementation PostSummary
+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{
        @"post_id": @"postID",
        @"post_title": @"postTitle",
        @"author_id": @"authorID",
        @"author_name": @"authorName",
        @"comment_count": @"commentCount"
    };
}
@end
```

```objc
NSString *sql = @
    @"SELECT p.id AS post_id, p.title AS post_title, "
     "a.id AS author_id, a.display_name AS author_name, "
     "COUNT(c.id) AS comment_count "
     "FROM public.posts p "
     "JOIN public.authors a ON a.id = p.author_id "
     "LEFT JOIN public.comments c ON c.post_id = p.id "
     "WHERE p.published_at IS NOT NULL "
     "GROUP BY p.id, a.id "
     "ORDER BY p.published_at DESC "
     "LIMIT $1";

NSError *error = nil;
DBKResult *result = [database execute:sql
                            parameters:@[ @50 ]
                              deadline:request.deadline
                                 error:&error];
NSArray<PostSummary *> *summaries =
    [DBKModelMapper modelsOfClass:[PostSummary class]
                          fromRows:result.rows
                            error:&error];
```

Use `DBKRow` directly when the result has dynamic columns or does not merit a
dedicated class:

```objc
DBKRow *row = result.rows.firstObject;
NSString *title = [row stringForColumn:@"post_title"];
NSInteger count = [[row stringForColumn:@"comment_count"] integerValue];
```

For nested API output, query flat rows and group them into parent and child
objects in application code, or have PostgreSQL return an explicitly designed
JSON aggregate and parse it. `DBKModelMapper` maps one flat row at a time; it
does not infer relationships or build object graphs automatically.

Use `DBKModel` for read-only result objects such as reports, searches, and
joined API responses. Use `DBKPersistableModel` only when the object also needs
opt-in `DBKModelContext` insert, update, and delete support.

## Optional Model Persistence

For apps that want simple saves without writing the same insert/update/delete
code repeatedly, use `DBKModelContext`. This is opt-in. You can still use raw
SQL and `DBKModelMapper` anywhere.

```objc
DBKModelContext *context = [[DBKModelContext alloc] initWithDatabase:database];
```

Persistable models conform to `DBKPersistableModel`:

```objc
@interface Post : NSObject <DBKPersistableModel>
@property (nonatomic, strong) NSNumber *postID;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *message;
@end

@implementation Post
+ (NSString *)tableName { return @"public.posts"; }
+ (NSString *)primaryKeyColumn { return @"id"; }
+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{ @"id": @"postID", @"title": @"title", @"message": @"message" };
}
+ (NSSet<NSString *> *)writableColumns {
    return [NSSet setWithObjects:@"title", @"message", nil];
}
+ (NSSet<NSString *> *)persistenceScopeColumns {
    return [NSSet set];
}
- (BOOL)beforeSave:(NSError **)error { return self.title.length > 0; }
- (void)afterSave { NSLog(@"Saved post %@", self.postID); }
@end
```

Save and delete:

```objc
Post *post = [[Post alloc] init];
post.title = @"Hello";
post.message = @"First post";
[context save:post error:&error];
[context deleteModel:post error:&error];
```

If the primary key property is nil, `save:` inserts. If the primary key property
has a value, `save:` updates. Database-generated returned values are mapped back
onto the same object when possible.

Every persistable model must explicitly implement `writableColumns` and
`persistenceScopeColumns`. `writableColumns` is the allowlist used for inserts
and updates. `persistenceScopeColumns` adds ownership or tenant values to every
update and delete predicate. Return an empty set only when primary-key-only
persistence is intentional.

For example, a tenant-owned model should map `tenant_id` and return it from
`persistenceScopeColumns`. Saving or deleting then requires both `id` and
`tenant_id` to match; nil scope values fail closed.

Request-bound persistence can carry the request deadline into PostgreSQL:

```objc
[context save:post deadline:request.deadline error:&error];
[context deleteModel:post deadline:request.deadline error:&error];
```

A finite deadline is rejected when the configured database does not implement
deadline-aware execution.

Supported callbacks:

- `beforeSave:`
- `afterSave`
- `afterSaveFailedWithError:`
- `beforeDelete:`
- `afterDelete`
- `afterDeleteFailedWithError:`

## SQL Migrations

migrations are raw sql files in `Database/Migrations`. SQLiteKit and PostgresKit
provide the tracking table queries through `DBKMigrationStorage`. custom
drivers must implement that protocol to apply migrations. file loading,
version checks and checksums are shared.

Example layout:

```text
Database/Migrations/
  202609040001_create_posts.sql
  202609040002_add_post_indexes.sql
```

Each filename must start with a numeric version. Files run in sorted filename
order.

Example migration:

```sql
CREATE TABLE IF NOT EXISTS public.posts (
    id BIGSERIAL PRIMARY KEY,
    title TEXT NOT NULL,
    message TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
```

Do not include `BEGIN`, `COMMIT`, or `ROLLBACK` in migration files. The migrator
uses one transaction per file on postgres and one per pending batch on sqlite.

Run migrations from the app root:

```sh
serverkit db:migrate
```

Override the migration directory:

```sh
SERVERKIT_MIGRATIONS_PATH='/absolute/path/to/Database/Migrations' \
SERVERKIT_DATABASE_URL='postgres:///myapp_development' \
serverkit db:migrate
```

Migration behavior:

- Creates `serverkit.serverkit_schema_migrations` on postgres or `main.serverkit_schema_migrations` on sqlite.
- Tracks version, filename, checksum, and applied time.
- Applies only pending migrations.
- Rejects duplicate migration versions.
- Rejects changed migration files after they have been applied.
- Uses a non-blocking PostgreSQL advisory lock when supported.
- On sqlite, takes a write lock before reading the migration table.

Run migrations as a setup/deploy step, similar to `rails db:migrate`. They are
not run automatically for every request.

## Background Jobs

ServerKit has an in-process job queue for simple background work and a durable
PostgreSQL-backed job store for jobs that must survive process restarts.

Register durable job handlers in application code:

```objc
SKJobRegistry *registry = [[SKJobRegistry alloc] init];
[registry registerJobNamed:@"email.send" handler:^(NSDictionary<NSString *, id> *arguments) {
    NSLog(@"Send email to %@", arguments[@"to"]);
}];
```

Job names must be unique in the registry. Registering the same name twice raises
an error so accidental duplicate handlers are caught early.

Durable PostgreSQL job storage creates framework-owned tables in the `serverkit`
schema, including:

- `serverkit_jobs`
- `serverkit_job_definitions`
- `serverkit_scheduled_executions`
- `serverkit_successful_runs`
- `serverkit_failed_runs`

## Recurring Jobs

Recurring jobs are declared in JSON at `Config/recurring.json`, grouped by
environment:

```json
{
  "development": {
    "heartbeat": {
      "job_name": "demo.log",
      "schedule": "1,12 * * * * *",
      "queue": "default",
      "priority": 0,
      "max_attempts": 3,
      "active": true,
      "arguments": {
        "message": "hello from recurring.json"
      }
    }
  },
  "test": {},
  "production": {}
}
```

The top-level key inside the environment, such as `heartbeat`, is the recurring
job definition key. It must be unique. `job_name` is the handler name registered
in application code. The schedule uses six-field cron syntax with seconds:

```text
second minute hour day-of-month month day-of-week
```

Examples:

```text
1 * * * * *        every minute at second 1
1,12 * * * * *     every minute at seconds 1 and 12
0 0 12 * * *       every day at 12:00:00
```

The scheduler reads `Config/recurring.json` for the current `SERVERKIT_ENV`,
stores definitions, creates concrete scheduled executions, and enqueues runnable
jobs. Successful and failed terminal runs are copied into separate history
tables for audit.

## Outbound HTTP Requests

`SKHTTPClient` makes blocking HTTP and HTTPS calls to other services. It loads
libcurl at runtime, as PostgresKit loads libpq, so nothing extra is linked;
install `libcurl4` on Linux (macOS ships libcurl). Set `SERVERKIT_LIBCURL_PATH`
to use a specific library.

```objc
SKHTTPClient *client = [[SKHTTPClient alloc] init];
client.timeout = 10;
NSError *error = nil;
SKHTTPClientResponse *response =
    [client sendRequestWithMethod:@"POST"
                              URL:[NSURL URLWithString:@"https://billing.example.com/v1/accounts"]
                          headers:@{ @"Authorization": token, @"Content-Type": @"application/json" }
                             body:jsonData
                            error:&error];
if (response == nil) {
    // No complete response: DNS, TLS, connection, timeout or size limit.
} else if (response.statusCode >= 400) {
    // The service answered with an error status.
}
```

- Only `http` and `https`; redirects are not followed; TLS peers are always verified.
- HTTP/2 is used over TLS when both ends support it (APNs requires it).
- `timeout` (default 30 s), `connectTimeout` (10 s) and `maximumResponseBytes`
  (16 MiB) bound every call. Response header names are lowercased.
- The call blocks its thread. Keep timeouts short in request handlers, and do
  not call it inside a database transaction.

## Graceful Shutdown

The generated app installs `SIGINT` and `SIGTERM` handlers and calls
`[app stop]`. App-owned resources registered with `manageResource:` are closed
during shutdown. Use this for database pools and other long-lived resources.

```objc
[app manageResource:database];
```

Configure the shutdown wait:

```objc
app.configuration.gracefulShutdownTimeout = 5.0;
```

Shutdown stops new HTTP work, waits for in-flight work up to the configured
limit, closes established WebSockets with code `1012`, drains the in-process
job queue within the remaining deadline, and closes managed resources in
reverse registration order. A process manager may enforce a longer outer
deadline and send `SIGKILL` if the application does not finish.

With [several worker processes](#multiple-worker-processes) each worker shuts
down this way on its own; the supervisor waits for all of them, then runs its
own shutdown handlers. Supervisors and workers install their own `SIGINT` and
`SIGTERM` handlers, so the generated handlers are harmless duplicates there.

Register custom cleanup before startup when an object does not implement one of
the managed resource methods:

```objc
[app onShutdown:^(NSTimeInterval timeout) {
    [customClient closeWithin:timeout];
}];
```

## Linux deployment

Run `serverkit build` and stage `build/app` and required resources under
`/srv/serverkit/current`. Install the runtime dependencies on the host.
Review the example `serverkit-app.service` shipped with the SDK. It runs
under a dedicated account and uses `/etc/serverkit/app.env`. Set the
allowed hostname, loopback port and worker count there. Run migrations
separately before starting the service.

## Very Important Production Security Checklist

Before every production deployment, verify all of the following:

- ServerKit listens only on `127.0.0.1` and receives traffic through a patched
  HTTPS reverse proxy.
- The proxy rejects unknown hostnames, overwrites forwarded headers, and applies
  rate, connection, body-size, header, and timeout limits.
- `SERVERKIT_ENV` is exactly `production`; production secrets are supplied by
  the host or secret manager and no `.env` file is used.
- `allowedHosts` contains each public API hostname. This does not restrict client
  IPs or make the API private; authentication and authorization remain required.
- `trustedProxyAddresses` contains only the direct proxy addresses, never public
  client addresses or an unrestricted wildcard.
- Every protected route has the required authorization middleware, including
  more specific routes that overlap parameterized paths.
- PostgreSQL and libpq are patched; remote connections verify TLS; the runtime
  role is least-privileged; pooling is bounded; migrations and backups are part
  of deployment.
- Handlers and database calls honor request deadlines, and multiple supervised
  workers plus external health/saturation monitoring are enabled.
- Production request bodies and secret headers are not logged, and integration
  test or destructive migration tooling is never pointed at production.
- ViewKit values appear only in HTML text or through `{{json value}}` in an
  `application/json` data block; dynamic attributes, URLs, CSS, and executable
  JavaScript are not used, and executable JavaScript lives in external files.
- WebSocket upgrades authenticate before acceptance, message completions release
  inbound backpressure exactly once, send backpressure is handled, and clients
  reconnect after close code `1012` with bounded backoff.
- Access to the service environment file is restricted. The executable
  and working directory are not group or world writable.

Treat a failed item as a deployment blocker, not as an optional optimization.

ServerKit currently supports HTTP/1.1, WebSocket upgrades, synchronous and
asynchronous routes and middleware, strict raw-cookie helpers, encrypted
cookie-backed sessions, PostgreSQL, SQL migrations, ViewKit templates, and
bounded background jobs. HTTP/2 and a larger ecosystem of production
integrations are not part of the current application surface.
