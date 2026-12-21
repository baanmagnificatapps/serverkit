# path parameters on hetzner · 19 december 2026 utc

the first read of a path parameter used 19.7% less cpu time with one parameter and 24.5% less with two. both savings were under one microsecond per request. the full http tests showed no consistent increase in requests per second.

at 200 connections, the updated serverkit build handled 4.8% fewer requests per second than vapor on the route with a parameter. on a fixed route that returned the same json, it handled 5.4% fewer. at 50 connections, serverkit handled 9.7% more on the route with a parameter. the similar gap on the fixed route at 200 connections suggests other work accounted for much of the difference.

## what changed

when the app registers a route, serverkit records the lengths of the fixed parts of the path. on `/hello/:name`, the first read of `request.pathParameters` uses those lengths to find the name. it builds one immutable dictionary. it no longer converts the whole path to utf-8 again, walks the pattern a second time or copies a temporary dictionary.

for several parameters, the code looks for the separator after each value except the last. it skips fixed parts and uses the suffix to find the end of the last value.

- one name or two distinct names go straight into an immutable dictionary.
- for three or more parameters or repeated names, the code inserts values in order, then copies the dictionary. the last value for a repeated name wins.
- the public router still uses its c callback to fill a mutable dictionary supplied by the caller.

the request waits until the first read to extract values. it synchronizes that read across threads. the block that captures the parameters holds no reference to handlers or middleware.

## isolated cpu time

the [first measurements](micro-before.csv) took 3.02 µs for one parameter and 3.49 µs for two. the [paired tests](isolation.csv) ran three builds in all six possible orders. each pass had a warm-up and seven rounds of 32,768 operations per pattern.

the table shows microseconds per operation on the calling thread. each value is the median of 42 round averages. a negative change means less cpu time.

| operation | parameters | original | optimized | change | vapor |
|---|---:|---:|---:|---:|---:|
| first read | 1 | 3.067 | 2.462 | −19.7% | — |
| first read | 2 | 3.632 | 2.743 | −24.5% | — |
| match and lookup | 1 | 1.918 | 1.904 | −0.7% | 2.673 |
| match and lookup | 2 | 2.345 | 2.498 | +6.5% | 4.257 |

the tests used `/hello/:name` with `bench` and `/users/:id/items/:name` with `42` and `bench`.

the [serverkit test](../../Tests/Benchmarks/parameters.m) timed two operations.

- **first read.** each batch started with 128 new requests. the timer covered the first dictionary read, synchronization and storage of the result. route matching, request creation, checking the values and releasing them happened outside the timer.
- **match and lookup.** serverkit started with a path string, a frozen router and an empty mutable dictionary. it also checked the path and used an autorelease pool for each lookup. the [vapor test](../../Tests/Benchmarks/vapor-bench/Sources/BenchVapor/main.swift) split the path the same way vapor does and passed the method and segments to routingkit with new parameters. both tests registered one route and checked the value of `name`.

vapor fills in parameters when it matches the route. timing a later read would measure only a dictionary lookup. serverkit uses separate code paths for the public router and the first read. do not add their times together.

the two-parameter lookup took 6.5% longer in the combined test. it ran in the same process after the one-parameter first-read test. a [router-only test](router.csv) alternated the two serverkit builds over six passes. the median fell from 1.919 to 1.891 µs for one parameter and from 2.397 to 2.310 µs for two. the two tests gave opposite results for two parameters. the mutable lookup code stayed the same.

## http results

the [http test](../../Tests/Benchmarks/path-http.py) started a new server for each sample. it checked status `200` and the response body before and after load. it compared decoded json values.

`/fixed/bench` and `/hello/bench` have the same length and return `{"hello":"bench"}`. the first handler uses a constant. the second reads the name from the path. the time difference includes both routing and handler work.

`wrk` 4.1.0 used four threads, a two-second warm-up and ten seconds of measurements. the connection counts are the `-c` settings. the three builds took turns running first. the second round reversed the order for each case.

the table averages the two rates and the two p99 times in milliseconds. the change column compares each serverkit rate with its original rate.

| connections | `GET` path | original req/s | optimized req/s | vapor req/s | change | original p99 | optimized p99 | vapor p99 |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 50 | `/` | 10,234 | 10,254 | 9,356 | +0.2% | 10.93 | 10.71 | 8.11 |
| 50 | `/json` | 9,107 | 9,076 | 7,882 | −0.3% | 11.81 | 11.50 | 9.34 |
| 50 | `/fixed/bench` | 8,235 | 8,752 | 7,741 | +6.3% | 13.36 | 11.98 | 9.49 |
| 50 | `/hello/bench` | 8,187 | 8,239 | 7,508 | +0.6% | 12.95 | 12.54 | 9.86 |
| 200 | `/` | 9,300 | 9,128 | 9,100 | −1.8% | 48.09 | 38.17 | 39.06 |
| 200 | `/json` | 7,907 | 7,808 | 7,654 | −1.3% | 45.84 | 42.17 | 47.14 |
| 200 | `/fixed/bench` | 7,023 | 7,197 | 7,611 | +2.5% | 47.57 | 44.52 | 46.54 |
| 200 | `/hello/bench` | 6,707 | 6,780 | 7,122 | +1.1% | 47.69 | 46.72 | 49.98 |

the [48 samples](http.csv) show how much the results varied. on `/fixed/bench` at 200 connections, the change went from +12.6% in one round to −6.5% in the other. small differences are hard to explain on a shared vm. the table excludes earlier trials that used the same extraction code for the mutable router.

### additional serverkit pairs

[four more rounds](confirm.csv) alternated which serverkit build ran first on `/hello/bench`. with all six pairs included, the average rate changed by less than 1% at both connection counts. individual runs went in both directions.

| connections | original req/s | optimized req/s | change | per-pair range | original p99 ms | optimized p99 ms |
|---:|---:|---:|---:|---:|---:|---:|
| 50 | 8,127 | 8,100 | −0.33% | −4.7% to +3.0% | 13.20 | 12.97 |
| 200 | 6,853 | 6,904 | +0.75% | −4.5% to +4.9% | 46.26 | 46.80 |

all 64 samples finished without reported http or socket errors. http errors count responses outside 2xx and 3xx. socket errors include connection, read, write and timeout failures.

## environment and checks

- the shared hetzner vm ran ubuntu 26.04.1 on two virtual cpus. all timed work, including `wrk`, shared one logical cpu at low priority, 1,450 MiB of memory and a limit of 160 tasks. other services stayed up. the test used ipv4 loopback without tls or a database.
- both `22726b7` and the updated build used the same [http app](../../Tests/Benchmarks/path-http.m), cmake release mode, clang 21, gnustep base 1.31.1, `libobjc2` 2.2.1 and swift 6.0.3 libdispatch. each used one worker, production defaults, 256 concurrent handlers and 512 connections. keep-alive allowed 100 requests and five idle seconds per connection.
- swift 6.3.2 built vapor 4.122.4 and routingkit 4.9.3 in release mode with the [locked packages](../../Tests/Benchmarks/vapor-bench/Package.resolved). request logging was off for both frameworks. the [earlier comparison](../benchmarks-2026-12-19.md) used different logging and compiler settings.
- all 34 suites without postgresql passed with the same cpu quota when the scheduler could use either core. pinning the tests to one cpu caused `testSaturatedHandlerPoolReturns503WithoutQueueGrowth` to time out on both builds. the benchmarks stayed on one cpu.

## running the comparison

use the same cmake release settings and benchmark files for both builds. for the original, add only the benchmark targets and test files to `22726b7`. keep its framework source unchanged.

the commands assume build directories named `original` and `optimized`. set resource limits first and put `wrk` on your path.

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

the isolated tests above run one pass. for the six-pass comparison, run the three binaries in each possible order. for the router-only check, alternate the two serverkit builds.
