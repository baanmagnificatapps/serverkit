# serverkit reliability tests

the tests check that each client gets its own response and that the server releases request data after use. the test program starts a local server, creates test identities and checks every response. it takes a test binary and a transport. it has no option to target a running service.

[arm64 endurance results](2026-12-21/README.md) · [x86_64 job queue and eight-hour to-do tests](2026-12-21-x86_64/README.md)

## quick checks

run these commands from the repository root. you need cmake 3.25 or later, clang, python 3.9 or later and the framework’s build dependencies. see the [linux setup](../linux.md) for the docker image.

```sh
objcpm install --locked
cmake -S . -B build/reliability -DCMAKE_BUILD_TYPE=Release
cmake --build build/reliability --parallel 3
ctest --test-dir build/reliability --no-tests=error --output-on-failure \
  -R '^(SKIsolationTests|reliability-.*)$'
```

the test build includes the sample servers. the installed sdk leaves them out. macos tests use dispatch. linux tests use both epoll and dispatch.

if you already built the tests, run `bash scripts/test-reliability.sh build/reliability quick` to repeat the local network tests.

| test | what it checks |
|---|---|
| [object isolation](../../Tests/ServerKitTests/SKIsolationTests.m) | several threads read the same request fields for the first time. the test also changes a header and body after creating a response, sets cookies on copies of a response, finishes sessions in reverse order and checks that jobs release the objects they use. |
| [http and sessions](../../Tests/Reliability/fixture.py) | the client switches between signed-in and anonymous requests on one socket. it sends a session cookie, then leaves it out. it checks the method, parameters, json, body length, token, headers, cookies and forwarded identity. unexpected fields, duplicate json keys and data from earlier responses fail the test. |
| [connections](../../Tests/Reliability/lifecycle.py) | the client checks `400`, `408`, `413`, `500`, `503` and `504` responses. it tests late callbacks, disconnects, a slow reader, recovery, changing mcp users and shutdown with requests in progress. |
| [websockets](../../Tests/Reliability/websockets.py) | each message has different binary data. some clients disconnect early. a final client checks that the server still works. |
| [request lifetime](../../Tests/ServerKitTests/SKApplicationIntegrationTests.m) | completed uploads and session requests must leave memory before the app stops. |
| [postgresql](../../Tests/ServerKitTests/PGKTransactionPostgresIntegrationTests.m) | the test forces a rollback in a pool with one connection. the next user must see neither the previous tenant setting nor the inserted row. |

## sqlite

the [sqlite tests](../../Tests/ServerKitTests/SQLiteConnectionTests.m) run with ctest. they check parameter binding, foreign keys, rollback, savepoints, deadlines, concurrent requests and migration checksums.

the [two-process test](../../Tests/Reliability/sqlite.py) creates a temporary app and database. two processes try to apply the same migration. the test then writes each task through one server and reads it through the other. it checks the responses, row counts and database integrity. it needs python 3 with sqlite support.

```sh
cmake --install build/reliability --prefix "$PWD/build/sqlite-test-sdk"
python3 Tests/Reliability/sqlite.py build/sqlite-test-sdk/bin/serverkit
python3 Tests/Reliability/sqlite.py build/sqlite-test-sdk/bin/serverkit --clients 16 --rounds 250 --handlers 32
```

the first command uses 12 clients and the app's default limit of 16 concurrent handlers. the second leaves room for handlers to finish after sending a response. `--handlers` only affects the temporary app. a 503 with `request executor busy` means the server rejected the request before the database call. the test fails on any unexpected response and does not retry it.

by default the client reuses connections. add `--close` to open a new tcp connection for every request. repeated runs can fill the container’s connection tracking table. if connects time out, check `nf_conntrack_count`, `nf_conntrack_max` and the kernel log.

### local sqlite results, 22 december 2026

the macos and ubuntu 24.04 arm64 tests used two local server processes and one sqlite file. with 16 clients and 32 handler slots per process, each run checked 4,000 writes and 4,000 reads. the keep-alive test passed once on macos and three times on ubuntu. the ubuntu test with `--close` passed three times in a fresh container network. each run checked the migration table and ended with `PRAGMA integrity_check`.

two limits showed up during earlier ubuntu runs. with 16 clients and the default 16 handler slots, the server sometimes returned 503 before running the route. the default settings passed with 12 clients. repeated runs with new connections also filled all 65,536 connection tracking entries. the kernel logged dropped packets and clients timed out during tcp connect. the reruns used a fresh network with the same limit. these were short correctness tests on local machines.

## full integration run

use a non-root account with curl, openssl, `libpq` and the postgresql server tools. if `pg_config --bindir` cannot find `initdb` and `pg_ctl`, set `PG_BINDIR` to their directory.

the [database script](../../scripts/test-disposable-postgres.sh) creates a temporary cluster with a random password and a local port. it overrides the test database url and removes the cluster when it finishes. you do not need an app database.

```sh
SK_TEST_DRAIN=200 bash scripts/test-reliability.sh build/reliability full
```

the full run checks the runtime, parser and list of objective-c tests. it runs every objective-c suite, including the database tests. it repeats the app, http security and websocket tests on each transport. it also runs the quick checks and tests the transport and websocket protocol.

on linux, the test replaces two workers ten times while requests are in progress. the shutdown test normally uses 16 clients. the command above uses 200. run the longer traffic tests and sanitizers separately.

to check 200 clients on linux outside the shutdown test, run this block in bash. each client sends 40 requests. the target of 500 requests per second applies to all clients together on each transport.

```bash
set -e
for mode in epoll dispatch; do
  python3 -B Tests/Reliability/soak.py build/reliability/reliability-server "$mode" \
    --profile quick --clients 200 --rate 500
done
```

## sanitizers

use separate build directories. run the first command on linux and the second on macos.

```sh
bash scripts/test-reliability-sanitizers.sh build/asan address
bash scripts/test-reliability-sanitizers.sh build/tsan thread
```

the linux run checks memory access and undefined behavior in selected unit tests, c transport tests and network tests. a second pass checks for leaks in fresh http and websocket processes.

the [only suppression](../../Tests/Reliability/lsan.supp) covers a `libobjc2` class iterator seen when gnustep loads a bundle. check the report without the suppression when the runtime changes.

the macos thread sanitizer checks all ctest suites except postgresql.

the [github workflow](../../.github/workflows/reliability.yml) runs daily at 03:23 utc. you can also start it by hand. it runs the sanitizer checks and one hour of mixed traffic per linux transport. github keeps the jsonl files for 14 days. run the eight-hour test separately.

## sustained traffic

each profile uses the same server process from start to finish. a wrong or missing response, an unexpected disconnect, a timeout or an abnormal exit fails the run.

a mixed cycle starts with a private request and a guest request. it then checks a deliberate `401`, login, session reuse and anonymous access. the last four requests test a streaming upload, a queued job, a static file and a handler that calls its completion twice.

| profile | duration | requests |
|---|---:|---|
| `quick` | 40 requests per client | four mixed cycles |
| `jobs` | 2 min | each request queues one job. its response must contain only that job’s id. |
| `steady` | 30 min | alternate private and guest requests on the same socket |
| `mixed` | 60 min | repeat the mixed cycle on reused sockets |
| `burst` | 30 min | send mixed requests for five seconds, then close the sockets and wait five seconds |
| `churn` | 30 min | open a new connection for each private or guest request |
| `endurance` | 8 h | run steady, mixed, burst and churn in order, then repeat mixed for 5 h 30 min |

`bash scripts/test-reliability.sh build/reliability mixed` runs one transport at a time. the default target is 110 requests per second across 12 clients. set `SK_TEST_RATE` and `SK_TEST_CLIENTS` to change these values. a rate of zero removes the limit. use a dedicated machine for that test.

### background jobs

run this on a linux test host to measure memory use while handling jobs. compare the samples after warm-up with the final recovery reading. repeat with `dispatch` to check the other transport.

```sh
python3 -B Tests/Reliability/soak.py build/reliability/reliability-server epoll \
  --profile jobs --clients 12 --rate 720 --interval 10
```

### eight-hour comparison

run this block in bash on a linux test host. it runs both transports at once. on a shared machine, isolate the job and set cpu, memory and time limits first. `--max-rss-mib` checks the server’s memory at each sample. it cannot limit the memory used between samples or by the clients.

```bash
set -e
results=$(mktemp -d)
echo "$results"
pids=()
for mode in epoll dispatch; do
  python3 -B Tests/Reliability/soak.py build/reliability/reliability-server "$mode" \
    --profile endurance --rate 110 --clients 12 --max-rss-mib 155 \
    > "$results/$mode.jsonl" &
  pids+=("$!")
done
failed=0
for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
if (( failed )); then exit 1; fi
python3 -B Tests/Reliability/report.py "$results" "$results/samples.csv"
```

### reading the results

every 30 seconds the test reads `/proc` for resident memory (rss), open file descriptors, threads and total user and system cpu time. after seven seconds idle, it sends a new request. the server can have at most eight more descriptors and 32 more threads than at startup.

check how memory changes over time. rss includes memory the allocator may reuse. a flat reading alone cannot rule out a leak.

the [report script](../../Tests/Reliability/report.py) requires matching client settings, five complete phases on both transports, a recovery record and matching response totals. use `--seconds 10` to check the transitions. that short run cannot pass as an eight-hour test.

save the csv with the date, source revision or build checksum, resource limits, failures and sanitizer suppressions. keep the raw diagnostic logs private.
