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

[Run your first app](#run-your-first-app) or choose a specific release by replacing `| bash` with `| bash -s -- --version 0.6.0`. To install manually, follow the [macOS](#install-on-macos) or [Ubuntu](#install-on-ubuntu) instructions below.

## Manual installation

### Install on macOS

ServerKit 0.6.0 supports macOS 13 or later on Apple silicon and Intel. You'll need Apple's Command Line Tools and CMake 3.25 or newer. If needed, run `xcode-select --install` and finish the installer. With Homebrew, run `brew install cmake` to install CMake.

From the [0.6.0 release assets](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.6.0), download `serverkit-0.6.0-macOS-XCFrameworks.zip` and its matching `.zip.sha256` file into Downloads. Verify the ZIP and extract the SDK.

```sh
cd "$HOME/Downloads"
archive=serverkit-0.6.0-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.6.0"
```

After the checksum reports `OK` and extraction finishes, add the CLI to your current shell.

```sh
export PATH="$HOME/.local/serverkit/0.6.0/serverkit/bin:$PATH"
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

## Benchmarks

### Framework comparison at 200 connections

In our original Hetzner tests, ServerKit handled **14% more plaintext requests and 16% more JSON requests per second than Swift Vapor**. Vapor led by 8% on the route with a path parameter. ServerKit handled 2.0–2.5 times as many requests per second as FastAPI and 7–8 times as many as Rails across the three routes. Go handled 3.5–4.7 times as many requests per second as ServerKit, and Rust Axum led on all three routes.

Each cell shows **requests per second** averaged over two 10-second runs. This comparison used an earlier ServerKit build with one worker and keep-alive enabled. Only ServerKit was rerun for 0.5.0.

| Server | Plaintext `/` | JSON `/json` | Path parameter `/hello/bench` |
|---|---:|---:|---:|
| Rust Axum | 52,867 | 49,143 | 47,034 |
| Go net/http | 29,189 | 27,818 | 29,661 |
| **ServerKit (Objective-C)** | **8,370** | **7,074** | **6,252** |
| Swift Vapor | 7,365 | 6,122 | 6,782 |
| FastAPI / Uvicorn | 3,407 | 3,206 | 3,118 |
| Rails / Puma | 1,051 | 960 | 881 |

The server and `wrk` shared one logical CPU on a shared VM over loopback, without TLS or a database. Rails and Vapor logged requests while ServerKit and Uvicorn had request logging disabled. See the [full comparison](docs/benchmarks-2026-12-19.md) for 50-connection results, p99 latency, versions and settings.

### ServerKit 0.5.0 rerun

ServerKit 0.5.0 handled **7,489 plaintext requests per second** at 200 connections on a shared Hetzner VM. The latest request processing changes improved throughput by 9.8–10.7% at that concurrency compared with the immediately preceding build. Both builds used one worker and HTTP keep-alive.

| GET route | Req/s at 50 connections | p99 at 50 | Req/s at 200 connections | p99 at 200 | Throughput change at 200 |
|---|---:|---:|---:|---:|---:|
| `/` (plaintext) | 8,536 | 11.53 ms | 7,489 | 41.58 ms | +10.7% |
| `/json` | 7,507 | 14.18 ms | 6,567 | 44.07 ms | +9.9% |
| `/hello/bench` (route parameter) | 6,580 | 15.66 ms | 5,878 | 49.41 ms | +9.8% |

Host conditions varied between sessions. The same baseline build handled 6,991 plaintext requests per second in the framework comparison and 5,783 in the rerun at 200 connections. The percentage changes above compare builds within the rerun. The table averages two 10-second runs per setting, including the per-run p99 latencies. All 60 measurements across five ServerKit configurations completed without reported HTTP or socket errors. See the [full results and methodology](docs/serverkit-rerun-2026-12-19.md) for individual rounds and comparisons with four workers and keep-alive disabled.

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

Linux apps built from this source can run with native `epoll` for HTTP, streaming uploads and WebSockets. Run `SERVERKIT_HTTP_TRANSPORT=epoll serverkit run` to try it. The default is libdispatch on Linux and macOS. See [transport configuration and testing](docs/http-transport.md#selecting-the-connection-event-loop).

### Deploy on Linux

to deploy, run these commands from your app folder on linux:

```sh
serverkit test
serverkit build
SERVERKIT_ENV=production SERVERKIT_ALLOWED_HOST=example.com ./build/app
```

replace `example.com` with your domain. keep the app on loopback and put a reverse proxy in front of it to handle https and replace forwarded headers. see the [systemd example](Deployment/Linux/serverkit-app.service) to run it as a service.

for more examples, see the [developer guide](developer_documentation.md). you can also read the [security log](security_log.md).
