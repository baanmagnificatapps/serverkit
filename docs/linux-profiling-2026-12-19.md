# ServerKit on Linux · 19 December 2026

## Upload memory regression

Two simultaneous 200,000,000-byte uploads grew the process’s resident memory by **392.7 MiB before the fix and 5.5 MiB after it** on Hetzner with Clang 21. The test allows 64 MiB of growth. Logical buffering stayed at or below 512 KiB in both runs. The corrected Clang 17 build grew by 4.5 MiB.

The Linux dispatch wrapper captured a stack block inside another block to drain an autorelease pool on the worker queue. With Clang 21 and libobjc2 2.2.1, the generated retain produced a heap copy whose return value was discarded. That copy kept callback captures alive, including uploaded chunks. Giving the work block a strong, block-typed local before capturing it makes ARC copy the block explicitly. The autorelease pool and asynchronous execution are unchanged.

The runtime probe now runs through the framework wrapper and checks that a captured object expires after the serial queue drains. It failed on the old Clang 21 build and passed after the fix. All 34 non-PostgreSQL suites passed on Hetzner with Clang 17 and 21, on ARM64 Linux with Clang 21, and on macOS. A separate test now allows up to one second for asynchronous cancellation after a 413 response before asserting exactly one callback.

## Measurement conditions

This is a focused follow-up to the [full framework comparison](benchmarks-2026-12-19.md). The shared Hetzner VM continued to run its normal services. The server and wrk shared a single logical CPU at reduced priority with a combined 1,450 MiB memory limit. All traffic used loopback. This setup measures contention with the load generator too, especially at p99.

Each configuration started a fresh server, checked the route payload, warmed up for one second and ran wrk with four threads and 200 connections for four seconds. The order varied across three rounds. Figures are medians of the three runs, including medians of the reported latency percentiles. CPU time uses the server process’s user and system ticks per completed request. RSS is resident memory at the end of the measured interval.

The default build used Clang 17, GNUstep Base 1.31.1, libobjc2 2.2.1 and Swift 6.0.3 libdispatch. ServerKit used production defaults, logging off, 256 concurrent requests and 512 connections. Alternate allocators were preloaded only into the benchmark server. Go used net/http with GOMAXPROCS=1. The HTTP-only delegate served text inline without the application router or executor. The minimal C control used ServerKitCore with a poll loop and omitted application logic, timeouts and general request handling. The differences between these controls include changes to scheduling and functionality.

## Results

All 57 measured runs completed without reported HTTP or socket errors.

### GET `/`

| Server or allocator | Requests/s | CPU µs/request | p50 ms | p99 ms | RSS MiB |
|---|---:|---:|---:|---:|---:|
| Before fix, Clang 17 | 6,793 | 133.1 | 28.93 | 44.11 | 30.9 |
| glibc | 6,955 | 129.8 | 28.21 | 46.22 | 30.5 |
| glibc, Clang 21 | 6,864 | 131.1 | 28.49 | 41.62 | 30.5 |
| jemalloc | 6,783 | 133.5 | 28.86 | 44.34 | 31.6 |
| mimalloc | 6,620 | 136.7 | 29.46 | 46.27 | 32.4 |
| tcmalloc | 6,880 | 131.5 | 28.62 | 41.51 | 34.3 |
| HTTP only | 10,558 | 82.0 | 18.85 | 29.27 | 29.0 |
| Minimal C | 71,971 | 6.8 | 2.78 | 5.27 | 4.1 |
| Go | 29,979 | 23.4 | 7.34 | 143.95 | 16.2 |

### GET `/json`

| Server or allocator | Requests/s | CPU µs/request | p50 ms | p99 ms | RSS MiB |
|---|---:|---:|---:|---:|---:|
| glibc | 5,838 | 156.5 | 33.64 | 46.95 | 30.4 |
| jemalloc | 5,793 | 157.3 | 33.76 | 48.86 | 31.6 |
| mimalloc | 6,151 | 148.1 | 31.96 | 48.09 | 32.6 |
| tcmalloc | 6,098 | 149.0 | 32.35 | 46.16 | 34.4 |
| Go | 27,215 | 26.3 | 7.98 | 172.24 | 16.3 |

### GET `/hello/bench`

| Server or allocator | Requests/s | CPU µs/request | p50 ms | p99 ms | RSS MiB |
|---|---:|---:|---:|---:|---:|
| glibc | 5,328 | 173.0 | 36.87 | 55.60 | 30.8 |
| jemalloc | 5,123 | 180.0 | 37.86 | 52.79 | 32.0 |
| mimalloc | 5,156 | 178.9 | 37.82 | 54.83 | 32.2 |
| tcmalloc | 5,543 | 165.9 | 35.59 | 48.71 | 34.5 |
| Go | 28,940 | 24.2 | 7.60 | 175.23 | 16.4 |

## Allocation counts

A separate three-second run per workload intercepted malloc, calloc and realloc in the glibc build after warm-up. The table shows approximate calls per completed request by immediate caller. GNUstep often allocates objects through libobjc2, so the library columns describe where the calls originated, without identifying who requested the object. Requested bytes include realloc sizes and transient allocations. They do not measure retained memory.

| Workload | All calls | GNUstep Base | libobjc2 | libdispatch | Requested bytes |
|---|---:|---:|---:|---:|---:|
| Plaintext | 121.4 | 44.4 | 60.7 | 6.2 | 5,716 |
| JSON | 140.8 | 51.5 | 68.9 | 6.2 | 7,132 |
| Named route | 155.4 | 61.4 | 76.7 | 6.2 | 13,395 |
| HTTP only | 71.8 | 23.1 | 33.4 | 5.2 | 3,962 |
| Minimal C | 5.0 | 0 | 0 | 0 | 861 |

GNUstep Base and libobjc2 together accounted for 87% of intercepted plaintext allocation calls. This percentage describes call volume. CPU sampling is needed to estimate how much time those allocations cost.

## CPU and allocation sites

Separate ten-second gperftools samples at 500 Hz yielded 4,564–4,621 samples per route. On plaintext, 37.2% landed in libobjc2, 17.2% in GNUstep Base and 35.9% in libc. Matching instruction addresses against the local symbols put about 18% of total samples in Objective-C message dispatch and another 11% in objc_release, objc_retain and objc_retainAutoreleasedReturnValue combined. Some libc symbols could not be resolved, so the allocator’s exact CPU share is unknown.

The table shows the percentage of CPU stacks that included each function. A separate five-second run per route sampled about one in 512 allocation calls, yielding 7,515–7,957 stacks per route. These inclusive percentages can overlap. Removing allocations would only save part of the time spent in each function.

| Function | Plaintext CPU | JSON CPU | Named route CPU | Named route allocation calls |
|---|---:|---:|---:|---:|
| SKPathIsUniversallyReserved | 4.0% | 9.5% | 10.9% | 15.5% |
| SKNormalizedHostForAuthorization | 4.1% | 2.9% | 3.1% | 3.3% |
| SKHTTPResponse initializer | 5.9% | 5.7% | 5.1% | 16.8% |
| SKHTTPResponseSerializer header generation | 6.6% | 6.1% | 5.1% | 5.5% |
| SKRequest pathParameters | Unused | Unused | 3.7% | 12.0% |

## Recommended experiments

1. **Reduce temporary strings in reserved-path checks.** Start with the root path and common ASCII paths in SKApplication.m. Reuse the existing reserved-name rules. Keep the existing normalization for encoded or Unicode paths. Compare old and new decisions for custom transports, hidden files, mixed case, backup suffixes and repeated separators. Duplicating policy logic risks different access decisions.
2. **Reuse request-local host and header values.** Measure how often the same header is converted to an NSString or the same host is normalized. Reuse a result only within the same request and trust context. Preserve proxy handling, host authorization and custom transport behavior. Caching every header would raise memory use for workloads that read few headers.
3. **Reduce work on first access to path parameters.** Test building an immutable result directly for a single capture. Keep lazy evaluation, thread safety and the public dictionary contract. Avoid keeping the entire input buffer alive for one parameter.
4. **Keep glibc as the default.** Mimalloc improved median JSON throughput by 5.4% but lost 4.8% on plaintext. Tcmalloc improved JSON and the named route by about 4% each and used about 4 MiB more RSS. Three short runs on a shared VM cannot establish a reliable winner. Allocator changes also affect the application’s other native dependencies.
5. **Leave response construction and serialization alone.** They have measurable costs, but the two listed response functions together cover only about an eighth of plaintext CPU samples. Even the stripped-down HTTP delegate reached just 35% of Go’s plaintext throughput. Matching Go would require broader changes. Compare each experiment separately on a dedicated host with a separate load generator before making deployment decisions.

No public response types, header or cookie behavior, serialization code, or allocator defaults changed in this follow-up.
