# request processing on hetzner · 20 december 2026 utc

at 200 connections, the updated build handled 29.7% more plain text requests, 42.4% more json requests and 55.6% more requests with a named path parameter per second than serverkit 0.6.0. both runs of the updated build beat both runs of 0.6.0 in all eight tests.

at 50 connections, average p99 latency fell on every route. at 200 connections, it rose by 4.44 ms on the fixed json route and 2.39 ms on the route with a parameter. both returned the same data. the updated build handled more requests during the test. a fixed-rate test would show how the two builds compare at the same load.

## http throughput and latency

the candidate is the updated build. each row shows the average requests per second and the average p99 latency from two runs.

| `GET` path | connections | 0.6.0 req/s | candidate req/s | change | 0.6.0 p99 ms | candidate p99 ms |
|---|---:|---:|---:|---:|---:|---:|
| `/` | 50 | 10,757 | 13,846 | +28.7% | 9.87 | 8.16 |
| `/` | 200 | 9,700 | 12,579 | +29.7% | 45.83 | 43.58 |
| `/json` | 50 | 9,219 | 12,555 | +36.2% | 11.25 | 8.59 |
| `/json` | 200 | 7,872 | 11,210 | +42.4% | 47.98 | 46.09 |
| `/fixed/bench` | 50 | 8,672 | 12,519 | +44.4% | 11.81 | 8.68 |
| `/fixed/bench` | 200 | 7,803 | 11,323 | +45.1% | 43.61 | 48.05 |
| `/hello/bench` | 50 | 8,052 | 12,070 | +49.9% | 12.96 | 9.33 |
| `/hello/bench` | 200 | 6,954 | 10,818 | +55.6% | 49.39 | 51.78 |

## isolated public api checks

after the http tests, each build ran the [parameter](../../Tests/Benchmarks/parameters.m) and [route lookup](../../Tests/Benchmarks/routes.m) tests twice. the second pass reversed the build order. the same resource limits applied.

the table shows median cpu time per operation on the calling thread. each test ran 14 rounds of 32,768 operations. the [raw results](isolation.csv) also include elapsed times for lookups with 10 to 10,000 routes.

| operation | parameters | 0.6.0 µs | candidate µs | change |
|---|---:|---:|---:|---:|
| match and lookup | 1 | 1.897 | 1.980 | +4.3% |
| match and lookup | 2 | 2.482 | 2.501 | +0.8% |
| first read | 1 | 2.424 | 2.448 | +1.0% |
| first read | 2 | 2.787 | 2.802 | +0.5% |

the public router still validates strings from the caller. matching and looking up one parameter took 0.083 µs longer. first reads changed by at most 1%. neither test uses the shortcut for paths the http parser has already checked. these results give no evidence that faster parameter extraction explains the http gains.

## what changed

### paths

the parser still checks methods, message framing, header limits, target syntax and percent encoding. after those checks, each buffered request stores a short path in its own 128-byte array. the router matches those bytes directly.

simple ascii paths use a shorter check for the same reserved names and debug paths. encoded paths, longer paths, other punctuation and custom transports still go through the full checks.

### request fields

common methods and schemes use scalar values. the app stores start times and deadlines as numbers. it creates the date object for a buffered request’s deadline on the first read.

if the app has no streaming routes, the built-in server can skip the separate header snapshot for requests without a body. response construction and serialization stayed the same.

### connection reuse

each keep-alive connection resets its parser only after a complete message. the reset clears callbacks, header references, message state and stored target bytes. it releases target buffers larger than 4 KiB. an immutable snapshot takes ownership of the headers.

the server never pools request objects or body storage. each request object takes more space, and an idle connection can keep up to 4 KiB of target storage.

## method

the original build used the serverkit 0.6.0 amd64 sdk (`f7f2fea`). the candidate used the same source with the changes above. both used the [same http app](../../Tests/Benchmarks/path-http.m), clang 18.1.3 release builds and the 0.6.0 gnustep runtime. each ran one worker with production defaults, keep-alive, 256 handlers and 512 connections. request logging was off.

the server and four `wrk` threads used ipv4 loopback on a shared hetzner vm. both processes ran on logical cpu 1 at nice 15. together they had a one-cpu quota, 1,450 MiB of memory and a limit of 128 tasks. we checked the cpu assignment for both processes and discarded an earlier partial run that used only a quota.

the [test script](../../Tests/Benchmarks/path-http.py) started a new process for each sample and checked the status and body before and after load. it warmed up for two seconds and measured for ten. the builds took turns running first. the second round reversed each pair.

all 32 measurements and their warm-ups finished without reported http or socket errors. all response checks passed. the [http results](http.csv) include both rounds.

to repeat the test, build the same test app with each sdk and put `wrk` on your path.

```sh
python3 Tests/Benchmarks/path-http.py ./original ./optimized --serverkit-only
```

two rounds on a shared cpu give limited precision, especially for p99. the test used no tls or database. it measured the request changes together. it did not compare other frameworks or measure memory use.

## request isolation checks

- macos passed all 39 ctest checks, including postgresql. linux arm64 passed all 35 checks run without postgresql.
- nine macos checks passed with the address and undefined behavior sanitizers. the run limited the allocator’s quarantine to 8 MiB so it would fit within the streaming test’s memory limit.
- the linux parser processed 3,803,164 generated inputs under both sanitizers. the test compared a fresh parser with one that had already handled an authenticated request.
- a separate test used 96 persistent connections and 24 concurrent clients on each platform. each sequence saved an authenticated request, sent a reserved path and a blocked host, then read the saved request alongside an anonymous one.
- each platform completed 15,360 requests with 3,840 delayed reads. the checks covered the method, route parameters, query, all headers, cookies, authorization, forwarded host, scheme, client address and body. all values matched.

regression tests also cover parser resets, saved snapshots, malformed second requests, streamed and buffered bodies on one connection, late callbacks and concurrent first reads of a deadline. the close test now waits until the server enters the lingering state before counting available slots. it could previously start counting too early on either build.
