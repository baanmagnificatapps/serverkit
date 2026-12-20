# ServerKit

serverkit is an Objective-C web framework for building websites and JSON APIs. You can develop on a Mac or Ubuntu and deploy to Linux. iOS and macOS developers have loved Objective-C for decades now. With serverkit, the joy of Objective-C programming is being brought to the server as well. 

## Installation

On macOS 13 or later, install Apple's Command Line Tools and CMake 3.25 or newer first. On Ubuntu 24.04 LTS, enable Universe and install `curl` and `ca-certificates`. Run the same command on either platform.

```sh
curl -fsSL https://serverkit.baanmagnificatapps.com/install.sh | bash
```

On macOS, the [installer](install.sh) verifies the latest stable SDK, installs it under `~/.local/serverkit` and updates your zsh or Bash login profile. Open a new terminal or run the printed `export` command. On Ubuntu, it uses sudo to register the signed repository and install ServerKit and its dependencies with APT.

[Run your first app](#run-your-first-app) or choose a specific release by replacing `| bash` with `| bash -s -- --version 0.5.1`. To install manually, follow the [macOS](#install-on-macos) or [Ubuntu](#install-on-ubuntu) instructions below.

## Manual installation

### Install on macOS

ServerKit 0.5.1 supports macOS 13 or later on Apple silicon and Intel. You'll need Apple's Command Line Tools and CMake 3.25 or newer. If needed, run `xcode-select --install` and finish the installer. With Homebrew, run `brew install cmake` to install CMake.

From the [0.5.1 release assets](https://github.com/baanmagnificatapps/serverkit/releases/tag/v0.5.1), download `serverkit-0.5.1-macOS-XCFrameworks.zip` and its matching `.zip.sha256` file into Downloads. Verify the ZIP and extract the SDK.

```sh
cd "$HOME/Downloads"
archive=serverkit-0.5.1-macOS-XCFrameworks.zip
shasum -a 256 -c "$archive.sha256" &&
  ditto -x -k "$archive" "$HOME/.local/serverkit/0.5.1"
```

After the checksum reports `OK` and extraction finishes, add the CLI to your current shell.

```sh
export PATH="$HOME/.local/serverkit/0.5.1/serverkit/bin:$PATH"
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

## Basic routing setup

Open `Sources/Routes.m` in your app and find the greeting inside `RegisterRoutes`.

```objc
[app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
    finish([SKResponse json:@{@"hello": request.pathParameters[@"name"]}]);
}];
```

The `:name` segment captures the last part of the URL. Change `@"hello"` to `@"welcome"`, save the file and run `serverkit run` again. Refresh the greeting to see `{"welcome":"sam"}`. Restore the original key before continuing.

## basic controllers

when you have a few related routes, you can put them in a seperate controller. here's the same greeting in a controller.

put this above `RegisterRoutes` in `Sources/Routes.m`:

```objc
@interface HelloController : NSObject <SKRouteBuilder>
@end

@implementation HelloController

- (SKResponse *)hello:(SKRequest *)request {
    return [SKResponse json:@{@"hello": request.pathParameters[@"name"]}];
}

- (void)registerRoutesOnApplication:(SKApplication *)app {
    [app get:@"/hello/:name" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
        finish([self hello:request]);
    }];
}

@end
```

inside `RegisterRoutes`, replace the old `/hello/:name` block with this line. leave the other routes alone.

```objc
[app registerRoutesFromBuilder:[HelloController new]];
```

try the same curl command again. you'll get the same reply.

## how model objects work

a model is an ordinary objective-c object. if a row in your database has a column called `display_name`, you can read it as `user.name`.

here's a small model you can put in `Sources/User.m`:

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

you can try it without a database. add this function below the model:

```objc
User *exampleUser(void) {
    DBKRow *row = [[DBKRow alloc] initWithValues:@{@"display_name": @"sam"}];
    return [DBKModelMapper modelOfClass:[User class] fromRow:row error:NULL];
}
```

`exampleUser().name` gives you `@"sam"`. when you [query a database](developer_documentation.md#running-sql), pass a row from the result to the same mapper.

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

### Deploy on Linux

to deploy, run these commands from your app folder on linux:

```sh
serverkit test
serverkit build
SERVERKIT_ENV=production SERVERKIT_ALLOWED_HOST=example.com ./build/app
```

replace `example.com` with your domain. keep the app on loopback and put a reverse proxy in front of it to handle https and replace forwarded headers. see the [systemd example](Deployment/Linux/serverkit-app.service) to run it as a service.

for more examples, see the [developer guide](developer_documentation.md). you can also read the [security log](security_log.md).
