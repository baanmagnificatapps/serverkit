# building serverkit on linux

if you want to build an app on ubuntu 24.04, [install serverkit with apt](../README.md#install-on-ubuntu). packages are available for amd64 and arm64. apt puts the command line tool in `/usr/bin` and the sdk and its runtime in `/opt/serverkit`. run `apt-cache policy serverkit` to check which versions are installed and available.

the steps below build serverkit itself with the same tools the linux tests use.

## build and test

install [objcpm](https://github.com/baanmagnificatapps/objcpm) on the host. resolve the locked dependencies before mounting the checkout read-only in docker.

```sh
objcpm install --locked
docker build -f toolchain/Dockerfile -t serverkit-toolchain .
```

to check the compiler and runtime and run the offline tests, use this command.

```sh
docker run --rm -v "$PWD:/src:ro" serverkit-toolchain bash -ec '
  cmake -S . -B /tmp/sk -G Ninja -DCMAKE_BUILD_TYPE=Debug
  cmake --build /tmp/sk --target runtime-probe
  ctest --test-dir /tmp/sk -R "^runtime-probe$" --output-on-failure
  cmake --build /tmp/sk --parallel 3
  ctest --test-dir /tmp/sk -LE "network|postgres" --output-on-failure
'
```

the full test run needs a temporary postgresql 16 database. **use a separate test database.** the tests create and drop tables and close connections. keep your app’s database and credentials out of this test.

run this block in bash. the containers share a loopback interface. docker does not expose any ports on the host. the test needs internet access because it creates an app that installs MCPKit from github.

```bash
(
  set -eu
  db=$(docker run -d --rm \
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

the full run fails if the database url is missing or a database test skips. it also checks that the sdk still works after you move it. the test creates an app, builds it, runs its tests and checks that a deliberate failure shows up.

the worker test starts two workers, replaces them with `SIGHUP` and checks that they shut down cleanly. set `SERVERKIT_RESTART_CYCLES=100` in the test container for a longer run.

## build an application

start a shell in the image from the repository root.

```sh
docker run --rm -it -v "$PWD:/src:ro" serverkit-toolchain bash
```

run the following commands inside the container. the source in `/src` is read-only, so the build and example app go in `/tmp`. use the same architecture and runtime for the app and sdk.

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

the example listens on loopback. try `GET /` or `GET /hello/:name`. send a json object to `POST /echo`.

### modules

omit `--modules` for a basic app. for more than one module, use a comma-separated list such as `postgres,mcp,viewkit`. the cli saves your choices in `modules.cmake`.

| command | result |
|---|---|
| `serverkit modules` | lists the modules in the project |
| `serverkit add sqlite` | links sqlitekit and the system sqlite library |
| `serverkit add postgres viewkit` | adds both modules |
| `serverkit remove viewkit` | removes viewkit |

the `mcp` module also needs [objcpm](https://github.com/baanmagnificatapps/objcpm), which installs MCPKit in the app. see [mcp](mcp.md#add-mcp-to-an-existing-app).

run these commands from the app directory. adding or removing a module also updates an existing build.

### database

the cli reads environment variables from the process that started it. it does not load shell profiles or `.env` files. run `serverkit db:migrate` to apply the sql files in `Database/Migrations`. starting the app leaves migrations alone.

for sqlite, use `serverkit new Todo --modules sqlite`. the default file is `Database/app.sqlite3`. set `SERVERKIT_SQLITE_PATH` for another path. keep the database on a local disk in a directory the app can write to. use `libsqlite3-dev` when building the sdk or linking sqlite apps on ubuntu. see [sqlite](../developer_documentation.md#sqlite) for queries and transactions.

for postgres, set `SERVERKIT_DATABASE_URL`. if both modules are enabled, set only the variable for the database you want to migrate.

the synchronous and asynchronous postgresql clients and the durable job store check the configured library path first. they then try `libpq.so.5` and `libpq.so`.

## package the sdk

from the source root, run `bash scripts/package-cmake-sdk.sh /tmp/sk`. it writes the archive and a sha-256 checksum to `/tmp/sk/packages`. check the archive against a trusted checksum before you unpack it.

the sdk includes headers, static libraries, cmake targets, test tools, templates and docs. the app still needs gnustep and the other system libraries from the build image. rebuild the app if you move the sdk.

new apps specify the exact sdk version in `find_package` and link `ServerKit::ServerKit`. for an existing app, set `ServerKit_DIR` to the installed `lib/cmake/ServerKit` directory.

## runtime differences

the example systemd service in `share/serverkit` uses a dedicated `serverkit` account. it expects the app at `/srv/serverkit/current/build/app` and reads settings from `/etc/serverkit/app.env`. restrict access to that file.

| variable | value |
|---|---|
| `SERVERKIT_ALLOWED_HOST` | public hostname |
| `SERVERKIT_PORT` | local port the reverse proxy connects to |
| `SERVERKIT_WORKERS` | number of worker processes |

handle tls at the reverse proxy. check the listening address, allowed hosts and forwarded headers before you send traffic to the app.
