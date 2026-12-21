# ServerKit reliability testing

The suite checks **who receives each response** and **what the server retains after the request**. The load generator starts its own server on loopback, creates synthetic identities and checks every response. It accepts a test binary and a transport, with no option to target a running service.

[2026-12-21 results and traces · Ubuntu ARM64 and macOS](2026-12-21/README.md)

## Quick checks

Run from the repository root with CMake 3.25+, Clang, Python 3.9+ and the framework build dependencies. On Linux see the [toolchain instructions](../linux.md). A normal CMake test build includes the fixtures. They are excluded from the installed SDK.

```sh
cmake -S . -B build/reliability -DCMAKE_BUILD_TYPE=Release
cmake --build build/reliability --parallel 3
ctest --test-dir build/reliability --no-tests=error --output-on-failure \
  -R '^(SKIsolationTests|reliability-.*)$'
```

The quick tests run on dispatch on macOS and on both epoll and dispatch on Linux. To repeat only the live workloads against a prebuilt directory, run `bash scripts/test-reliability.sh build/reliability quick`.

| Coverage | What the test checks |
|---|---|
| [Object isolation](../../Tests/ServerKitTests/SKIsolationTests.m) | Concurrent first reads of lazy fields, mutable header and body snapshots, cookie responses derived from a shared template, reverse-order session completion and job capture release |
| [HTTP and sessions](../../Tests/Reliability/fixture.py) | Alternate private and anonymous requests over one socket. Compare method, parameters, JSON, body length, bearer token, headers, cookies and forwarded identity. Replay a session, then omit it. Reject unexpected fields, duplicate JSON keys, wrong owners and stale response bytes. |
| [Lifecycle](../../Tests/Reliability/lifecycle.py) | Check 400, 408, 413, 500, 503 and 504 responses, late callbacks, disconnects, a stalled reader, healthy follow-up requests, MCP identity changes and shutdown during active requests. |
| [WebSockets](../../Tests/Reliability/websockets.py) | Verify a different binary payload per client and message, interleave early disconnects and require a healthy final client. |
| [Application lifetime](../../Tests/ServerKitTests/SKApplicationIntegrationTests.m) | Check that completed uploads and session requests are released before the application stops. |
| [PostgreSQL](../../Tests/ServerKitTests/PGKTransactionPostgresIntegrationTests.m) | Force a rollback in a one-connection pool. Verify the next borrower sees neither the previous transaction’s local tenant setting nor its inserted row. |

## Full integration run

Use a non-root account with curl, OpenSSL, libpq and PostgreSQL server tools available. Set `PG_BINDIR` if `pg_config --bindir` does not locate `initdb` and `pg_ctl`. The [database helper](../../scripts/test-disposable-postgres.sh) creates an isolated cluster with a random password and loopback port. It overrides the integration URL and removes the cluster after the run. No application database is needed.

```sh
SK_TEST_DRAIN=200 bash scripts/test-reliability.sh build/reliability full
```

This runs the runtime and parser checks, verifies Objective-C test discovery, runs every Objective-C suite including database cases and repeats the live application, HTTP security and WebSocket tests per transport. It adds transport smoke checks, WebSocket conformance and the quick workloads. Linux also cycles two workers through ten rolling restarts under traffic. The default drain test uses 16 clients. The full command excludes the long load profiles and sanitizers.

For a separate 200-client check on Linux, run the following commands in Bash. Each client completes 40 requests. The rate is a target across all clients for each transport.

```bash
set -e
for mode in epoll dispatch; do
  python3 -B Tests/Reliability/soak.py build/reliability/reliability-server "$mode" \
    --profile quick --clients 200 --rate 500
done
```

## Sanitizers

Use separate build directories. Run the address checks on Linux and the thread checks on macOS.

```sh
bash scripts/test-reliability-sanitizers.sh build/asan address
bash scripts/test-reliability-sanitizers.sh build/tsan thread
```

AddressSanitizer and UndefinedBehaviorSanitizer cover selected unit suites, C transport tests and live workloads. A second Linux pass runs LeakSanitizer on the HTTP and WebSocket fixtures in fresh processes. The [one suppression](../../Tests/Reliability/lsan.supp) matches a libobjc2 class iterator seen during GNUstep bundle initialization. Inspect unsuppressed reports again when changing runtimes. ThreadSanitizer covers the full non-PostgreSQL CTest suite.

The [reliability workflow](../../.github/workflows/reliability.yml) is configured for manual runs and a daily 03:23 UTC schedule. It runs the sanitizer checks and one hour of mixed traffic on each Linux transport. JSONL measurements are retained for 14 days. Run the eight-hour profile separately.

## Sustained traffic

Each profile keeps a server process alive for its entire run. A mismatch, missing response, unexpected connection close, timeout or abnormal exit fails the run. The mixed cycle includes an intentional 401, private and anonymous snapshots, login, session replay, anonymous access, streaming upload, a queued job, a static file and a handler that calls its completion twice.

| Profile | Duration | Traffic |
|---|---:|---|
| `quick` | 40 requests per client | Mixed cycle |
| `jobs` | 2 min | Every HTTP request submits a background job. Verify the response contains only that job’s identifier. |
| `steady` | 30 min | Alternating private and guest snapshots on reused sockets |
| `mixed` | 60 min | Mixed cycle on reused sockets |
| `burst` | 30 min | Five seconds of mixed requests, then five seconds idle with clients closed |
| `churn` | 30 min | A fresh connection for every snapshot |
| `endurance` | 8 h | Steady, mixed, burst and churn in order, then another 5 h 30 min of mixed traffic |

For one profile, use `bash scripts/test-reliability.sh build/reliability mixed`. This runs transports sequentially. The default target is 110 requests/s per active transport across 12 clients. Override with `SK_TEST_RATE` and `SK_TEST_CLIENTS`. A rate of zero removes pacing. Use a dedicated test host for unpaced runs.

To investigate job-related memory growth separately, run the following on a Linux test host. Compare samples after warmup, then check the recovery record. Repeat with `dispatch` for the other transport.

```sh
python3 -B Tests/Reliability/soak.py build/reliability/reliability-server epoll \
  --profile jobs --clients 12 --rate 720 --interval 10
```

For a paired Linux report, use Bash on a test machine. The two processes run concurrently. If running on a shared host, first isolate the job and set CPU, memory and time limits appropriate for that host. The RSS threshold only checks sampled server memory. It does not cap the job.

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

Linux samples server RSS, open descriptors, threads and cumulative user plus system CPU seconds from `/proc` every 30 seconds. After timed tests, the fixture checks a fresh request after seven seconds idle. Descriptors must return to within eight of startup and threads to within 32. Review memory trends as well as absolute thresholds. RSS can include allocator caches and a stable value alone cannot rule out a leak.

The [report tool](../../Tests/Reliability/report.py) requires both transports, matching client settings, five complete phases, a recovery record and consistent response totals. An abbreviated rehearsal with `--seconds 10` exercises the phase transitions but cannot produce a passing endurance report. Archive the generated CSV with a dated summary, the source revision or build fingerprint, resource limits, failures and any suppressions. Keep raw diagnostic logs private.
