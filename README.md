# serverkit

serverkit is an objective-c web framework for macos and ubuntu. this app reads a name from the url and returns it as json.

```objc
#import <ServerKit/ServerKit.h>

int main(void) {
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

## new in 0.7.3

[serverkit 0.7.3](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.7.3) adds sqlite on macos and ubuntu. use a local file for your app and a fresh in-memory database for tests. sqlite and postgresql share the DatabaseKit query and migration APIs. see the [release notes](docs/releases/0.7.3.md) for upgrade steps and the change for custom database drivers.

## installation

| system | what you need |
|---|---|
| macos 13 or later, apple silicon or intel | apple command line tools and cmake 3.25 or later |
| ubuntu 24.04 lts, amd64 or arm64 | the universe repository, `curl` and `ca-certificates` |

run this command on either system.

```sh
curl -fsSL https://serverkit.baanmagnificatapps.com/install.sh | bash
```

on macos, the [installer](install.sh) verifies the sdk checksum, installs the latest stable release in `~/.local/serverkit` and updates your zsh or bash profile. open a new terminal or run the `export` command it prints.

on ubuntu, the installer uses `sudo` to add the signed apt repository and install serverkit and its dependencies.

to install a specific version, replace `| bash` with `| bash -s -- --version 0.7.7`.

for manual setup, see the instructions for [macos](#install-on-macos) or [ubuntu](#install-on-ubuntu).

## run your first app

the same commands work on both systems. `serverkit run` builds the app and starts the server.

```sh
cd "$HOME"
serverkit --version
serverkit new myApp
cd myApp
serverkit run
```

open [the greeting](http://127.0.0.1:3000/hello/sam) in a browser or run this command in a second terminal.

```sh
curl http://127.0.0.1:3000/hello/sam
```

the server returns `{"hello":"sam"}`. change `sam` in the url to see how the route uses the name.

press `ctrl+c` in the server terminal. from the app directory, list the routes and run the tests.

```sh
serverkit routes
serverkit test
```

## start with sqlite

create an app, add a table and check its columns.

```sh
serverkit new Todo --modules sqlite
cd Todo
echo 'CREATE TABLE tasks (id INTEGER PRIMARY KEY, title TEXT NOT NULL);' > Database/Migrations/001_tasks.sql
serverkit db:migrate
serverkit db:schema
```

the starter app uses `Database/app.sqlite3`. set `SERVERKIT_SQLITE_PATH` to choose another file. `serverkit test` uses a fresh in-memory database.

to add sqlite to an existing app, run `serverkit add sqlite`, import `<SQLiteKit/SQLiteKit.h>` and set `app.database = [SQLiteConnection connectionFromEnvironment];` after creating the app. see the [sqlite guide](developer_documentation.md#sqlite) for queries, transactions and migration rules.

## manual installation

### install on macos

run `xcode-select --install` if you need the command line tools. if you use homebrew, run `brew install cmake`.

download `serverkit-0.7.7-macOS-XCFrameworks.zip` and its `.sha256` file from [release 0.7.7](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.7.7). save both files in `Downloads`. these commands unpack the sdk only if the checksum matches.

```sh
cd "$HOME/Downloads"
archive=serverkit-0.7.7-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.7.7"
```

when the check prints `OK` and the files finish unpacking, add the tools to your path.

```sh
export PATH="$HOME/.local/serverkit/0.7.7/serverkit/bin:$PATH"
```

if you use zsh, add the same line to `~/.zshrc` for future terminal sessions. the zip also contains [frameworks for xcode](docs/releases.md#macos-13-or-later).

### install on ubuntu

add the [serverkit repository](https://serverkit.baanmagnificatapps.com/) once per machine. the source file includes the signing key.

```sh
curl -fsSLo serverkit.sources https://serverkit.baanmagnificatapps.com/serverkit.sources &&
  echo 'b6a2386a87469a5da56110c321d82de0342d46ece87045a680cc0631fc366bbe  serverkit.sources' | sha256sum -c - &&
  sudo install -m 0644 serverkit.sources /etc/apt/sources.list.d/serverkit.sources
```

after the checksum passes and the file is in place, install serverkit. apt also installs the compiler, sdk and gnustep libraries.

```sh
sudo apt update
sudo apt install serverkit
```

## developer tools

add or remove modules from the project directory.

```sh
serverkit add postgres viewkit
serverkit remove viewkit
serverkit modules
```

commit `modules.cmake` so other developers use the same [modules](developer_documentation.md#change-modules-in-an-existing-app).

each new app includes `AGENTS.md` with project instructions for coding assistants.

| command | what it does |
|---|---|
| `serverkit docs routing` | shows routing examples offline |
| `serverkit openapi --json` | exports [OpenAPI 3.1 and typed JSON schemas](developer_documentation.md#api-contracts) |
| `serverkit context --json` | lists routes, middleware, modules, migrations and mcp tools in a trusted app |
| `serverkit db:schema --json` | lists sqlite or postgresql tables and columns |
| `serverkit mcp` | starts a local mcp server for your editor over standard input and output |

by default, the local mcp server can read sdk docs and list migration filenames. see [developer tools](developer_documentation.md#developer-tools) for other permissions and examples.

## basic routing setup

`main.m` defines `GET /`, `GET /hello/:name` and `POST /echo`. to change the greeting, replace `@"hello"` with `@"welcome"` and restart the app with `serverkit run`. the generated tests expect `@"hello"`, so change it back before you run them.

see [streaming responses](developer_documentation.md#streaming-responses) to send server-sent events or binary chunks from an async route.

## controllers and dependency injection

a controller groups related routes. to move the greeting into a controller, add these files under `Sources/`. the app and its tests both compile the files in that directory.

**`HelloController.h`**

```objc
#import <ServerKit/ServerKit.h>

@interface HelloController : NSObject <SKController>
- (instancetype)initWithGreeting:(NSString *)greeting;
@end
```

**`HelloController.m`**

```objc
#import "HelloController.h"

@implementation HelloController {
    NSString *_greeting;
}

- (instancetype)initWithGreeting:(NSString *)greeting {
    self = [super init];
    if (self) {
        _greeting = [greeting copy];
    }
    return self;
}

- (void)registerRoutes:(SKApplication *)app {
    [app get:@"/hello/:name" target:self action:@selector(show:completion:)];
}

- (void)show:(SKRequest *)request completion:(SKRouteCompletion)finish {
    finish([SKResponse json:@{_greeting: request.params[@"name"]}]);
}

@end
```

add `#import "HelloController.h"` at the top of `main.m`. replace the greeting route with these two lines.

```objc
HelloController *controller = [[HelloController alloc] initWithGreeting:@"hello"];
[app registerController:controller];
```

run `serverkit routes` to check the controller name. then run `serverkit test`. the tests call `[SKApplication testApplication]` to load the app configuration without opening a port.

each handler must call its completion once. this applies to blocks and controller methods. here the controller takes a greeting as an argument. it can take a database pool or a service the same way. see [setting up routes](developer_documentation.md#setting-up-routes).

## model objects

a model is an objective-c object. this one maps the database column `display_name` to the property `name`.

```objc
#import <DatabaseKit/DatabaseKit.h>

@interface User : NSObject <DBKModel>
@property (nonatomic, copy) NSString *name;
@end

@implementation User

+ (NSDictionary<NSString *, NSString *> *)columnMappings {
    return @{@"display_name": @"name"};
}

@end
```

this example creates a row in memory. run it inside a method that can use `User`.

```objc
DBKRow *row = [[DBKRow alloc] initWithValues:@{@"display_name": @"sam"}];
NSError *error = nil;
User *user = [DBKModelMapper modelOfClass:User.class fromRow:row error:&error];
NSLog(@"%@", user.name);
```

the example prints `sam`. when you [run a sql query](developer_documentation.md#running-sql), pass a row from the result to the same mapper.

## reliability

the [reliability tests](docs/reliability/README.md) check that one request cannot see another request’s credentials, cookies, session data or response body. they also cover timeouts, disconnects, websockets, database rollbacks and shutdown.

serverkit 0.7.2 fixes memory growth when background jobs finish on linux. in a [test of 64,000 jobs after warm-up](docs/reliability/2026-12-21-x86_64/README.md#http-regression-test), resident memory grew by 176 KiB on epoll, down from 4,504 KiB in 0.7.1. on libdispatch it grew by 332 KiB, down from 5,604 KiB.

the [eight-hour to-do test](docs/reliability/2026-12-21-x86_64/README.md#eight-hour-to-do-test) used epoll, postgresql and https. the clients checked 41,503,033 responses and 3,456,946 background reports. all matched. memory use peaked at 42.03 MiB and grew by 16 KiB over the final two hours.

the [earlier arm64 test](docs/reliability/2026-12-21/README.md) checked 5,946,175 responses on epoll and libdispatch. it used a different workload and ran before the job queue fix.

## benchmarks

### linux arm64 at 200 connections

the table shows requests per second. each value is the average of two five-second runs.

| framework | plaintext `GET /` | `GET /json` | `GET /hello/bench` | `POST /echo` |
|---|---:|---:|---:|---:|
| rust axum | 253,172 | 223,173 | 214,851 | 152,679 |
| go net/http | 115,329 | 97,062 | 113,516 | 83,681 |
| **serverkit (epoll)** | 41,851 | 39,666 | 36,202 | 30,318 |
| **serverkit (libdispatch)** | 37,046 | 35,025 | 32,128 | 26,881 |
| swift vapor | 27,984 | 23,224 | 25,561 | 19,362 |
| fastapi / uvicorn | 11,714 | 10,987 | 10,427 | 8,971 |
| rails / puma | 7,121 | 6,667 | 6,724 | 7,260 |

switching from libdispatch to epoll increased serverkit’s request rate by 12.7–13.3%. p99 latency fell by 52.2–59.5%. with epoll, serverkit handled 41.6–70.8% more requests per second than vapor and reached 31.9–40.9% of go’s throughput.

an arm64 virtual machine on a mac mini ran ubuntu. the server and load generator each had one virtual cpu. requests used local http connections with keep-alive. the test used no tls or database. the load generator reported no http or socket errors in 34,389,363 requests.

the [full comparison](docs/benchmarks-2026-12-21/README.md) covers the routes, results at 50 connections, latency, cpu time and memory. both serverkit rows used the [same build](https://github.com/baanmagnificatapps/serverkit/commit/985b4940cd715b0d602fadfb40d0c4126e70dad1). see the [individual runs](docs/benchmarks-2026-12-21/runs.csv) for the measurements.

the earlier [hetzner comparison](docs/benchmarks-2026-12-19.md) and [serverkit rerun](docs/serverkit-rerun-2026-12-19.md) used different hardware and cpu settings.

## deployment and build

if you installed the sdk or the ubuntu package, skip to [deploy on linux](#deploy-on-linux).

to build from source on a mac, install the apple command line tools, cmake 3.25 or later and [objcpm](https://github.com/baanmagnificatapps/objcpm). on linux, follow the [linux setup guide](docs/linux.md).

run these commands from the serverkit repository.

```sh
objcpm install --locked
cmake -S . -B build/sdk-build -DCMAKE_BUILD_TYPE=Release
cmake --build build/sdk-build --parallel
cmake --install build/sdk-build --prefix "$PWD/build/sdk"
export PATH="$PWD/build/sdk/bin:$PATH"
```

you can now [run your first app](#run-your-first-app).

### linux event loop

since 0.7.0, linux apps use `epoll` by default for http, streaming uploads and websockets. macos uses libdispatch. rebuild older apps with the new sdk to use the new default.

to use libdispatch on linux, run `SERVERKIT_HTTP_TRANSPORT=dispatch serverkit run` or set `app.configuration.useEpoll = NO;` before startup. see [event loop settings](docs/http-transport.md#selecting-the-connection-event-loop).

### deploy on linux

replace `example.com` with your domain. run these commands from the app directory on linux.

```sh
serverkit test
serverkit build
SERVERKIT_ENV=production SERVERKIT_ALLOWED_HOST=example.com ./build/app
```

keep the app on loopback. use a reverse proxy to handle https and replace forwarded headers. the [systemd example](Deployment/Linux/serverkit-app.service) shows how to run the app as a service.

see the [developer guide](developer_documentation.md) for more examples and the [security log](security_log.md) for past fixes.
