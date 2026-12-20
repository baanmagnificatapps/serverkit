# Building ServerKit on Linux

For application development on Ubuntu 24.04 AMD64 or ARM64, [install ServerKit with APT](../README.md#install-on-ubuntu). The CLI is in `/usr/bin`. The SDK and its private runtime are in `/opt/serverkit`. Use `apt-cache policy serverkit` to check the installed and available versions.

The instructions below reproduce the CI environment for building ServerKit from source.

## Build and test

Run from the root of this repository. Docker builds the toolchain separately from the source checkout. The example uses an isolated disposable PostgreSQL 16 database on a Docker network. The database job creates and drops fixtures and terminates test connections. Do not supply application credentials or point it at an existing application database.

```sh
docker build -f toolchain/Dockerfile -t serverkit-toolchain .
```

To test just the compiler, runtime and offline suites, run the following command.

```sh
docker run --rm -v "$PWD:/src:ro" serverkit-toolchain bash -ec '
  cmake -S . -B /tmp/sk -G Ninja -DCMAKE_BUILD_TYPE=Debug
  cmake --build /tmp/sk --target runtime-probe
  ctest --test-dir /tmp/sk -R "^runtime-probe$" --output-on-failure
  cmake --build /tmp/sk --parallel 3
  ctest --test-dir /tmp/sk -LE "network|postgres" --output-on-failure
'
```

For the full Linux job, run this block in Bash on a host with Docker. The test container shares the database container’s loopback interface. No ports are published.

```bash
(
  set -eu
  db=$(docker run -d --rm --network none \
    -e POSTGRES_DB=serverkit_integration_test -e POSTGRES_PASSWORD=ci-only postgres:16)
  trap 'docker stop "$db" >/dev/null' EXIT
  for i in {1..30}; do
    docker exec "$db" pg_isready -h 127.0.0.1 -U postgres && break
    sleep 1
  done
  docker run --rm --network "container:$db" -v "$PWD:/src:ro" \
    -e SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL=postgresql://postgres:ci-only@127.0.0.1:5432/serverkit_integration_test \
    serverkit-toolchain bash scripts/test-linux.sh
)
```

The integration job fails on a missing URL or skipped database case. The test driver also builds a generated app from a relocated archive, runs its tests, starts two workers, exercises SIGHUP replacement, checks graceful shutdown and verifies a deliberately failing test is reported. Set `SERVERKIT_RESTART_CYCLES=100` in the container for the longer worker test.

## Build an application

Inside the toolchain image, keep the source mounted read-only and work in a writable directory. Use the same architecture and runtime for the SDK and its consumer.

```sh
cmake -S /src -B /tmp/sk -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build /tmp/sk --parallel 3
cmake --install /tmp/sk --prefix /opt/serverkit
export PATH=/opt/serverkit/bin:$PATH
cd /tmp
serverkit new Example --modules postgres
cd Example
serverkit test
serverkit build
SERVERKIT_PORT=3000 serverkit run
```

The installed SDK supplies static archives. Omit `--modules` for a core app
or select a comma-separated subset of `postgres,mcp,viewkit`. The CLI records
the selection in `modules.cmake`. From the project root, run `serverkit modules`
to list it, `serverkit add postgres viewkit` to add libraries or
`serverkit remove viewkit` to remove one. These commands refresh the module
selection in an existing build. GNUstep and other system dependencies are still required.

The loopback routes are `GET /`, `GET /hello/:name` and `POST /echo` with a JSON object. The CLI reads the process environment directly. It does not source dotfiles. `serverkit db:migrate` explicitly invokes SQL migrations under `Database/Migrations` using `SERVERKIT_DATABASE_URL`. No migration is run on startup. New targets use `find_package(ServerKit CONFIG REQUIRED)` and link `ServerKit::ServerKit`. For an existing project, set `ServerKit_DIR` to the installed `lib/cmake/ServerKit` directory.

Run `bash scripts/package-cmake-sdk.sh /tmp/sk` from the source root to create the SDK and SHA-256 sidecar in `/tmp/sk/packages`. Verify the checksum against a trusted copy before expanding an archive. The SDK contains headers, static archives, CMake targets, test support, templates and documentation. It depends on the toolchain's system libraries. The archive is not a standalone runtime. Rebuild a consumer after relocating the SDK.

## Runtime differences

- The synchronous connection, asynchronous connection and durable job store look for libpq through their existing overrides before trying `libpq.so.5` and `libpq.so`.
- The sample systemd unit is installed under `share/serverkit`. It assumes a dedicated serverkit account, an app built at `/srv/serverkit/current/build/app`, and a protected `/etc/serverkit/app.env`. Set `SERVERKIT_ALLOWED_HOST` to the public hostname, `SERVERKIT_PORT` to the upstream loopback port and `SERVERKIT_WORKERS` to the desired process count. Terminate TLS at the reverse proxy. Check the bind address, host filtering and forwarded headers before routing traffic.
