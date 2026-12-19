# Path parameters on Hetzner · 19 December 2026 UTC

**The time saved in extraction was under one microsecond per request.** The first lazy read used 19.7% less CPU time for one parameter and 24.5% less for two. The smaller cost of extraction did not translate into a comparable increase in HTTP throughput.

At 200 connections, optimized ServerKit served 4.8% fewer requests per second than Vapor on the parameterized route and 5.4% fewer on the fixed route with the same JSON. At 50 connections, it served 9.7% more on the parameterized route. The results depend on load. They give little support to the idea that extracting the parameter explains Vapor's lead at 200 connections.

## What changed

ServerKit now records the distance across literal segments when registering a route. On `/hello/:name`, the first read of `request.pathParameters` uses the known start and end of the value and creates a single immutable dictionary. It avoids converting the entire path to UTF-8 again, walking the pattern and copying a temporary mutable dictionary.

For multiple parameters the extractor searches for the separators after all but the last value. It skips fixed segments and infers the final boundary from the suffix. Two distinct names also get a directly constructed immutable dictionary. Three or more parameters and repeated names use an ordered sequence of insertions followed by a copy, so the last value still wins. The public router continues to fill caller-supplied mutable dictionaries with its existing C callback. The capture block holds no handler or middleware. Requests still defer extraction until first access and synchronize that first read.

## Isolated CPU time

The [initial ServerKit baseline](micro-before.csv) recorded 3.02 µs for one parameter and 3.49 µs for two before changing the extractor. For the [paired comparison](isolation.csv), each of the six possible build orders ran once. Each pass used one warm-up and seven measured rounds of 32,768 operations per pattern. Times are medians of 42 per-round means in microseconds from the calling thread's CPU clock. Negative changes mean less time spent.

| Operation | Parameters | Original | Optimized | Change | Vapor |
|---|---:|---:|---:|---:|---:|
| First read | 1 | 3.067 | 2.462 | −19.7% | — |
| First read | 2 | 3.632 | 2.743 | −24.5% | — |
| Match and lookup | 1 | 1.918 | 1.904 | −0.7% | 2.673 |
| Match and lookup | 2 | 2.345 | 2.498 | +6.5% | 4.257 |

The single-parameter route was `/hello/:name` with `bench`. The two-parameter route was `/users/:id/items/:name` with `42` and `bench`.

The [ServerKit fixture](../../Tests/Benchmarks/parameters.m) times two different operations.

- **First read** starts with 128 fresh, prepared requests per batch. It times the first access to each parameter dictionary, including synchronization and storing the result. Matching, request construction, checking the values and releasing the results happen outside the timer.
- **Match and lookup** starts from a path string. ServerKit uses a frozen router and a fresh mutable dictionary. The [Vapor fixture](../../Tests/Benchmarks/vapor-bench/Sources/BenchVapor/main.swift) mirrors Vapor's path splitting, then passes the method and segments to RoutingKit with fresh parameters. Both look up and verify `name`. Each test has one registered route. ServerKit also validates the path, and the timed loop includes an autorelease pool per lookup.

Vapor populates its parameters during routing, so a subsequent dictionary lookup would measure a different operation from ServerKit's first lazy read. The public ServerKit router can fill a caller's mutable dictionary directly. Its timing and the lazy read timing describe separate paths and should not be added together.

The two-parameter mutable lookup took 6.5% longer in the combined fixture. That measurement follows the one-parameter lazy-read workload in the same process. A [separate router-only check](router.csv) skipped lazy requests entirely, alternating the two ServerKit builds for six passes. Median times went from 1.919 to 1.891 µs for one parameter and from 2.397 to 2.310 µs for two. The sign reversed for the second case, so the combined result does not establish a slowdown in the unchanged mutable lookup code.

## HTTP results

The [HTTP harness](../../Tests/Benchmarks/path-http.py) starts a fresh server for each sample and verifies status 200 and the expected body before and after load. It compares JSON by value. The two paths `/fixed/bench` and `/hello/bench` have equal length and return the same JSON object with `hello` set to `bench`. The fixed handler uses a constant. The dynamic handler reads a named parameter. Their difference includes both routing and handler work.

Each row summarizes two rounds of wrk 4.1.0 with four threads, a two-second warm-up, then ten measured seconds. Connection counts are the `-c` settings. The order rotates across the three binaries and reverses for each corresponding case in round two. Throughput and p99 are arithmetic means of the two per-run values. The p99 columns are in milliseconds. The percentage change compares ServerKit throughput with its own baseline.

| Connections | GET | Original req/s | Optimized req/s | Vapor req/s | Change | Original p99 | Optimized p99 | Vapor p99 |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 50 | `/` | 10,234 | 10,254 | 9,356 | +0.2% | 10.93 | 10.71 | 8.11 |
| 50 | `/json` | 9,107 | 9,076 | 7,882 | −0.3% | 11.81 | 11.50 | 9.34 |
| 50 | `/fixed/bench` | 8,235 | 8,752 | 7,741 | +6.3% | 13.36 | 11.98 | 9.49 |
| 50 | `/hello/bench` | 8,187 | 8,239 | 7,508 | +0.6% | 12.95 | 12.54 | 9.86 |
| 200 | `/` | 9,300 | 9,128 | 9,100 | −1.8% | 48.09 | 38.17 | 39.06 |
| 200 | `/json` | 7,907 | 7,808 | 7,654 | −1.3% | 45.84 | 42.17 | 47.14 |
| 200 | `/fixed/bench` | 7,023 | 7,197 | 7,611 | +2.5% | 47.57 | 44.52 | 46.54 |
| 200 | `/hello/bench` | 6,707 | 6,780 | 7,122 | +1.1% | 47.69 | 46.72 | 49.98 |

In the [48 individual samples](http.csv), the ServerKit throughput change for the fixed control at 200 connections went from +12.6% to −6.5% between rounds. Small differences on a shared VM are difficult to attribute to the code change. The table covers the final implementation. Earlier experiments sharing the same extractor with the mutable router were excluded.

### Additional ServerKit pairs

Four [additional paired rounds](confirm.csv) on `/hello/bench` alternated which ServerKit build ran first. Across all six pairs at each connection count, throughput changes were small and changed direction between runs. The standalone change in extraction time is clear. The full HTTP results do not establish a consistent throughput gain.

| Connections | Original req/s | Optimized req/s | Change | Per-pair range | Original p99 ms | Optimized p99 ms |
|---:|---:|---:|---:|---:|---:|---:|
| 50 | 8,127 | 8,100 | −0.33% | −4.7% to +3.0% | 13.20 | 12.97 |
| 200 | 6,853 | 6,904 | +0.75% | −4.5% to +4.9% | 46.26 | 46.80 |

All 64 final samples had zero reported HTTP or socket errors. HTTP errors include responses outside 2xx and 3xx. Socket errors include connect, read, write and timeout failures.

## Environment and checks

- Shared Hetzner VM running Ubuntu 26.04.1 on two virtual CPUs. All timed work, including wrk, shared one pinned logical CPU at reduced priority under a combined 1,450 MiB memory cap and a 160-task limit. The VM's other services stayed live. Only IPv4 loopback was used. No TLS or database work was involved.
- ServerKit at `22726b7` and the modified checkout used the same [HTTP fixture](../../Tests/Benchmarks/path-http.m), CMake Release, Clang 21, GNUstep Base 1.31.1, libobjc2 2.2.1 and Swift 6.0.3 libdispatch. Both used one worker and production defaults with explicit limits of 256 concurrent handlers and 512 connections, matching the [earlier comparison](../benchmarks-2026-12-19.md). Keep-alive was enabled with a 100-request limit and a five-second idle timeout.
- Swift 6.3.2 built Vapor 4.122.4 and RoutingKit 4.9.3 in release mode with the [locked packages](../../Tests/Benchmarks/vapor-bench/Package.resolved). Request logging was disabled in both frameworks. The previous benchmark used different logging and compiler settings, so compare only within this run.
- All 34 non-PostgreSQL test suites passed with the same CPU quota and the scheduler free to choose either core. Pinning tests to one CPU reproduced a timeout in `testSaturatedHandlerPoolReturns503WithoutQueueGrowth` on both builds. The HTTP and isolation measurements remained pinned.

## Running the comparison

Use the same CMake Release configuration and benchmark fixtures for both builds. To reproduce the original, apply the benchmark targets and fixtures to `22726b7` while leaving its framework sources untouched. Run the following in a suitably resource-limited environment with wrk on the path. The example assumes CMake build directories named `original` and `optimized`.

```sh
for build in original optimized
do
    cmake --build "$build" --target parameters-benchmark path-http-benchmark
    "$build/parameters-benchmark"
    SK_BENCH_ROUTER_ONLY=1 "$build/parameters-benchmark"
done

bench=Tests/Benchmarks
swift build --package-path "$bench/vapor-bench" -c release --jobs 1 \
    --disable-index-store -Xswiftc -num-threads -Xswiftc 1 -Xswiftc -gnone
vapor="$bench/vapor-bench/.build/release/BenchVapor"
"$vapor" --parameters
python3 "$bench/path-http.py" original/path-http-benchmark optimized/path-http-benchmark "$vapor"
python3 "$bench/path-http.py" original/path-http-benchmark optimized/path-http-benchmark "$vapor" --confirm
```

The isolation commands above run one pass. Use each permutation of the three binaries for the six-pass comparison. For the router-only check, alternate the two ServerKit builds' order on successive passes.
