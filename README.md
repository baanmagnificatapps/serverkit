# ServerKit

ServerKit is an Objective-C web framework for macOS and Ubuntu. Create an application, register asynchronous routes and send the app a `run` message.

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

## Installation

On macOS 13 or later, install Apple's Command Line Tools and CMake 3.25 or newer first. On Ubuntu 24.04 LTS, enable Universe and install `curl` and `ca-certificates`. Run the same command on either platform.

```sh
curl -fsSL https://serverkit.baanmagnificatapps.com/install.sh | bash
```

On macOS, the [installer](install.sh) verifies the latest stable SDK, installs it under `~/.local/serverkit` and updates your zsh or Bash login profile. Open a new terminal or run the printed `export` command. On Ubuntu, it uses sudo to register the signed repository and install ServerKit and its dependencies with APT.

[Run your first app](#run-your-first-app) or choose a specific release by replacing `| bash` with `| bash -s -- --version 0.7.1`. To install manually, follow the [macOS](#install-on-macos) or [Ubuntu](#install-on-ubuntu) instructions below.

## Manual installation

### Install on macOS

ServerKit 0.7.1 supports macOS 13 or later on Apple silicon and Intel. You'll need Apple's Command Line Tools and CMake 3.25 or newer. If needed, run `xcode-select --install` and finish the installer. With Homebrew, run `brew install cmake` to install CMake.

From the [0.7.1 release assets](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.7.1), download `serverkit-0.7.1-macOS-XCFrameworks.zip` and its matching `.zip.sha256` file into Downloads. Verify the ZIP and extract the SDK.

```sh
cd "$HOME/Downloads"
archive=serverkit-0.7.1-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.7.1"
```

After the checksum reports `OK` and extraction finishes, add the CLI to your current shell.

```sh
export PATH="$HOME/.local/serverkit/0.7.1/serverkit/bin:$PATH"
```

For new Terminal windows, add that same `export` line to `~/.zshrc` if you use zsh. The ZIP also includes [XCFrameworks for Xcode projects](docs/releases.md#macos-13-or-later).

### Install on Ubuntu

On Ubuntu 24.04 LTS (AMD64 or ARM64), enable Universe and make sure `curl` and `ca-certificates` are installed. Add the [ServerKit repository](https://serverkit.baanmagnificatapps.com/) once per machine. The source file includes the repository signing key.

```sh
curl -fsSLo serverkit.sources https://serverkit.baanmagnificatapps.com/serverkit.sources &&
  echo 'b6a2386a87469a5da56110c321d82de0342d46ece87045a680cc0631fc366bbe  serverkit.sources' | sha256sum -c - &&
  sudo install -m 0644 serverkit.sources /etc/apt/sources.list.d/serverkit.sources
```

Once the checksum passes and the file is installed, APT handles the compiler, SDK and GNUstep dependencies.

```sh
sudo apt update
sudo apt install serverkit
```

### Run your first app

On either platform, check the CLI version, create `~/myApp` and start the server. `serverkit run` compiles the app automatically.

```sh
cd "$HOME"
serverkit --version
serverkit new myApp
cd myApp
serverkit run
```

Open [the greeting](http://127.0.0.1:3000/hello/sam) or run this in a second terminal.

```sh
curl http://127.0.0.1:3000/hello/sam
```

You should see `{"hello":"sam"}`. Try changing `sam` in the URL. Then press Ctrl+C in the server terminal and run these commands from the app directory to list routes and run the generated tests.

```sh
serverkit routes
serverkit test
```

## Developer tools

You can change optional modules from your project root at any time.

```sh
serverkit add postgres viewkit
serverkit remove viewkit
serverkit modules
```

Commit `modules.cmake` to share the selection. See [managing modules](developer_documentation.md#change-modules-in-an-existing-app).

New projects include an `AGENTS.md` guide for coding assistants. Use
`serverkit docs routing` for offline examples and `serverkit context --json`
to inspect a trusted app’s routes, middleware, modules, migrations and MCP
tools. Use `serverkit db:schema --json` for PostgreSQL column metadata.

Run `serverkit mcp` to connect an editor over stdio. Its default tools read
SDK docs and list migration filenames. See [developer tools](developer_documentation.md#developer-tools)
for the optional permissions and CLI examples.

## Basic routing setup

Open `main.m` and find the greeting shown above. The starter also includes `GET /` and `POST /echo`. Change the JSON key from `@"hello"` to `@"welcome"` and restart with `serverkit run`. Restore the original key before running the generated tests.

## Controllers and dependency injection

Move the greeting into a controller when you want to group related routes. Add these two files under `Sources/`. Both the application and its tests compile that directory automatically.

**HelloController.h**

```objc
#import <ServerKit/ServerKit.h>

@interface HelloController : NSObject <SKController>
- (instancetype)initWithGreeting:(NSString *)greeting;
@end
```

**HelloController.m**

```objc
#import "HelloController.h"

@implementation HelloController {
    NSString *_greeting;
}

- (instancetype)initWithGreeting:(NSString *)greeting
{
    self = [super init];
    if (self) {
        _greeting = [greeting copy];
    }
    return self;
}

- (void)registerRoutes:(SKApplication *)app
{
    [app get:@"/hello/:name" target:self action:@selector(show:completion:)];
}

- (void)show:(SKRequest *)request completion:(SKRouteCompletion)finish
{
    finish([SKResponse json:@{_greeting: request.params[@"name"]}]);
}

@end
```

Import `"HelloController.h"` at the top of `main.m`. Replace only the existing greeting route with these lines.

```objc
HelloController *controller = [[HelloController alloc] initWithGreeting:@"hello"];
[app registerController:controller];
```

Run `serverkit routes` to see the controller name, then `serverkit test`. The generated tests use `[SKApplication testApplication]` to exercise your actual configuration without opening a port. Both blocks and target actions call their completion exactly once. You can inject a database pool or a service through the same initializer pattern. See [setting up routes](developer_documentation.md#setting-up-routes).

## Model objects

A model is an ordinary Objective-C object. This example maps the `display_name` column to the `name` property.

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

Inside a method that imports your model, try mapping a row without a database.

```objc
DBKRow *row = [[DBKRow alloc] initWithValues:@{@"display_name": @"Sam"}];
NSError *error = nil;
User *user = [DBKModelMapper modelOfClass:User.class fromRow:row error:&error];
NSLog(@"%@", user.name);
```

The result is `Sam`. When you [query a database](developer_documentation.md#running-sql), pass a row from the result to the same mapper.

## Reliability

ServerKit’s [reliability suite](docs/reliability/README.md) checks that credentials, cookies, session data and response bodies stay with the right request as clients reuse connections. It also exercises timeouts, disconnects, WebSockets, database rollbacks and graceful shutdown. The [Linux ARM64 test report](docs/reliability/2026-12-21/README.md) includes resource measurements for epoll and libdispatch.

## Benchmarks

### Linux ARM64 at 200 connections

ServerKit’s native Linux `epoll` loop handled **12.7–13.3% more requests per second** than libdispatch across these four routes. Its p99 latency was **52.2–59.5% lower**. With epoll, ServerKit handled 41.6–70.8% more requests per second than Vapor and reached 31.9–40.9% of Go’s throughput.

| Framework | Plaintext `GET /` | `GET /json` | `GET /hello/bench` | `POST /echo` |
|---|---:|---:|---:|---:|
| Rust Axum | 253,172 | 223,173 | 214,851 | 152,679 |
| Go net/http | 115,329 | 97,062 | 113,516 | 83,681 |
| **ServerKit (epoll)** | 41,851 | 39,666 | 36,202 | 30,318 |
| **ServerKit (libdispatch)** | 37,046 | 35,025 | 32,128 | 26,881 |
| Swift Vapor | 27,984 | 23,224 | 25,561 | 19,362 |
| FastAPI / Uvicorn | 11,714 | 10,987 | 10,427 | 8,971 |
| Rails / Puma | 7,121 | 6,667 | 6,724 | 7,260 |

Figures are **requests per second**, averaged over two five-second runs on an Ubuntu ARM64 VM on a Mac mini. The server and load generator each used one vCPU. Tests used HTTP keep-alive over loopback without TLS or a database. All 34,389,363 measured requests completed without reported HTTP or socket errors.

See the [full comparison](docs/benchmarks-2026-12-21/README.md) for route definitions, results at 50 connections, latency, CPU time, memory and [individual runs](docs/benchmarks-2026-12-21/runs.csv). The [tested source build](https://github.com/baanmagnificatapps/serverkit/commit/985b4940cd715b0d602fadfb40d0c4126e70dad1) used the same binary for both ServerKit rows.

Earlier results include the [Hetzner framework comparison](docs/benchmarks-2026-12-19.md) and [ServerKit 0.5.0 rerun](docs/serverkit-rerun-2026-12-19.md). The machines and CPU assignments differed between tests.

## deployment and build

If you installed the macOS SDK or Ubuntu package above, skip to [deploy on Linux](#deploy-on-linux).

on a mac, install the apple command line tools and cmake 3.25 or newer. on linux, follow the [linux setup guide](docs/linux.md) first.

from the serverkit folder, build and install the tools:

```sh
cmake -S . -B build/sdk-build -DCMAKE_BUILD_TYPE=Release
cmake --build build/sdk-build --parallel
cmake --install build/sdk-build --prefix "$PWD/build/sdk"
export PATH="$PWD/build/sdk/bin:$PATH"
```

Once the CLI is on your path, [run your first app](#run-your-first-app).

### Linux event loop

Starting with ServerKit 0.7.0, Linux apps use native `epoll` by default for HTTP, streaming uploads and WebSockets. macOS continues to use libdispatch. Rebuild existing apps with the new SDK to pick up the change.

To run a Linux app with libdispatch, use `SERVERKIT_HTTP_TRANSPORT=dispatch serverkit run` or set `app.configuration.useEpoll = NO;` before startup. See [transport configuration and testing](docs/http-transport.md#selecting-the-connection-event-loop).

### Deploy on Linux

to deploy, run these commands from your app folder on linux:

```sh
serverkit test
serverkit build
SERVERKIT_ENV=production SERVERKIT_ALLOWED_HOST=example.com ./build/app
```

replace `example.com` with your domain. keep the app on loopback and put a reverse proxy in front of it to handle https and replace forwarded headers. see the [systemd example](Deployment/Linux/serverkit-app.service) to run it as a service.

for more examples, see the [developer guide](developer_documentation.md). you can also read the [security log](security_log.md).
