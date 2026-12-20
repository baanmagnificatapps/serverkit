# ServerKit request processing on Hetzner · 20 December 2026 UTC

At 200 connections the candidate served **29.7% more plaintext requests, 42.4% more JSON requests and 55.6% more requests with a named path parameter** than 0.6.0. Across all eight conditions, both candidate runs had higher throughput than either baseline run.

At 50 connections mean p99 improved on every route. At 200 connections it rose by 4.44 ms for the fixed JSON control and 2.39 ms for the parameterized route. Both produce the same payload. These measurements were taken at saturation, where the faster build handled substantially more requests. An equal-rate test would help determine the latency cost at a fixed workload.

## HTTP throughput and latency

| GET path | Connections | 0.6.0 req/s | Candidate req/s | Change | 0.6.0 p99 ms | Candidate p99 ms |
|---|---:|---:|---:|---:|---:|---:|
| `/` | 50 | 10,757 | 13,846 | +28.7% | 9.87 | 8.16 |
| `/` | 200 | 9,700 | 12,579 | +29.7% | 45.83 | 43.58 |
| `/json` | 50 | 9,219 | 12,555 | +36.2% | 11.25 | 8.59 |
| `/json` | 200 | 7,872 | 11,210 | +42.4% | 47.98 | 46.09 |
| `/fixed/bench` | 50 | 8,672 | 12,519 | +44.4% | 11.81 | 8.68 |
| `/fixed/bench` | 200 | 7,803 | 11,323 | +45.1% | 43.61 | 48.05 |
| `/hello/bench` | 50 | 8,052 | 12,070 | +49.9% | 12.96 | 9.33 |
| `/hello/bench` | 200 | 6,954 | 10,818 | +55.6% | 49.39 | 51.78 |

## Isolated public API checks

After HTTP load finished, each build ran [parameter extraction](../../Tests/Benchmarks/parameters.m) and [route lookup](../../Tests/Benchmarks/routes.m) twice in opposite orders under the same limits. The table reports median thread CPU time across 14 measured rounds of 32,768 operations each, in microseconds per operation. Lower is better. The [raw measurements](isolation.csv) also include wall-clock lookup times for 10 to 10,000 routes.

| Operation | Parameters | 0.6.0 µs | Candidate µs | Change |
|---|---:|---:|---:|---:|
| Match and lookup | 1 | 1.897 | 1.980 | +4.3% |
| Match and lookup | 2 | 2.482 | 2.501 | +0.8% |
| First read | 1 | 2.424 | 2.448 | +1.0% |
| First read | 2 | 2.787 | 2.802 | +0.5% |

The public router still checks caller-supplied strings. Its one-parameter match and lookup cost 0.083 µs more here. The separate first-read measurements changed by 1% or less. Neither measurement uses the new shortcut for paths that the wire parser already checked. The HTTP gain cannot be attributed to faster parameter extraction.

## What changed

The wire parser still checks method policy, framing, header limits, target syntax and percent encoding. After validation, a buffered request stores a short path in its own 128-byte array. The router can match those bytes directly. Simple paths use an ASCII reserved-path check with the same exact names and debug subtree as the full policy. Encoded paths, longer paths and custom transports keep the full validation path. Punctuation outside the simple alphabet still goes through the full reserved-path check.

Common methods and schemes use scalar values. The application records start and deadline times as numbers and creates the buffered request’s deadline date on first access. The built-in application can skip the headers-only snapshot for bodyless requests when no streaming routes exist. Response construction and serialization stayed unchanged.

Each keep-alive connection can reset its own parser only after a complete message. The reset clears callbacks, header references and message state. It clears retained target storage and releases allocations above 4 KiB. Header ownership transfers to an immutable snapshot. Request objects and body storage never enter a reuse pool. The tradeoff is a larger request object and up to 4 KiB of retained target capacity per idle connection.

## Method

The baseline used the ServerKit 0.6.0 amd64 SDK (`f7f2fea`). The candidate used the same tree with these request changes. Both used the same [HTTP fixture](../../Tests/Benchmarks/path-http.m), Clang 18.1.3 release builds and the 0.6.0 GNUstep runtime. Both used a single worker, production defaults, keep-alive, a 256-handler limit and a 512-connection limit. Request logging was disabled.

The server and four wrk threads ran on IPv4 loopback on a shared Hetzner VM. Both were pinned to logical CPU 1 at nice 15 under a combined one-CPU quota, 1,450 MiB memory cap and 128-task limit. We verified the CPU affinity on both processes. A partial run with quota alone was discarded before starting this comparison. The published runs used the same affinity throughout.

The [harness](../../Tests/Benchmarks/path-http.py) started a fresh process for every sample, checked the status and payload before and after load, warmed up for two seconds and measured for ten seconds. It alternated build order across conditions and reversed each pair in round two. Each throughput value is the arithmetic mean of two runs. The latency columns average two per-run p99s. The [raw HTTP results](http.csv) include both rounds. All 32 measurements and their warmups had zero reported HTTP or socket errors. All payload checks passed.

Run the comparison with the same fixture built against each SDK and wrk on the path.

```sh
python3 Tests/Benchmarks/path-http.py ./original ./optimized --serverkit-only
```

Two rounds give limited precision, especially for tail latency on a shared CPU. This test excludes TLS and database queries. It measures the combined changes and does not establish a current ratio to other frameworks or a change in memory consumption.

## Request isolation checks

- macOS passed all 39 CTest entries including PostgreSQL. Linux arm64 passed all 35 entries run without PostgreSQL. Nine macOS checks passed with AddressSanitizer and UndefinedBehaviorSanitizer. The sanitizer run used an 8 MiB quarantine so the allocator's default quarantine would not invalidate the streaming memory test.
- The Linux parser fuzz target completed 3,803,164 inputs under both sanitizers. It compares parsing after a previous authenticated request with parsing from a fresh state.
- A separate loopback stress check ran 96 persistent connections with 24 concurrent clients on each platform. Each client sequence saved an authenticated request, sent a reserved path and a disallowed host, then retrieved the saved request alongside an unauthenticated request. Each platform completed 15,360 requests with 3,840 delayed reads. The comparison checked method, route parameters, query, enumerated headers, cookies, authorization, forwarded host, scheme, client address and body. No mismatches were observed.
- Regression tests cover parser reset boundaries, retained snapshots, malformed second requests, streaming and buffered bodies on one connection, late completions and concurrent first access to a deadline. The lingering-close test now observes the server entering that state before measuring available slots. Both builds could previously start that measurement too early.
