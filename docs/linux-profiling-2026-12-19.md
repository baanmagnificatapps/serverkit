# serverkit on linux · 19 december 2026

## upload memory regression

two simultaneous uploads of 200,000,000 bytes each increased resident memory by 392.7 MiB before the fix and 5.5 MiB after it. both runs used clang 21 on hetzner. the test allows 64 MiB of growth. the upload buffers held at most 512 KiB in either run. the fixed build with clang 17 grew by 4.5 MiB.

the linux dispatch wrapper used a second block to drain an autorelease pool on the worker queue. that block captured the work block. with clang 21 and `libobjc2` 2.2.1, the runtime copied the work block to the heap. the generated code lost the reference to that copy. the copy kept uploaded chunks and other objects alive.

the fix stores the work block in a strong local variable with a block type. arc then copies it explicitly. the worker still runs asynchronously and drains the same autorelease pool.

the runtime test checks that the wrapper releases a captured object once the serial queue drains. the old clang 21 build failed this check. the fixed build passed.

all 34 suites that run without postgresql passed on hetzner with clang 17 and 21, on arm64 linux with clang 21 and on macos. a separate test now waits up to one second for cancellation after a `413` response and checks that the callback runs exactly once.

## measurement conditions

this test followed the [framework comparison](benchmarks-2026-12-19.md). other services stayed up on the shared hetzner vm. the server and `wrk` shared one logical cpu at low priority and a 1,450 MiB memory limit. all traffic used loopback. sharing a cpu affected the latency readings, especially p99.

each sample started a fresh server, checked the response body and warmed up for one second. `wrk` then ran four threads with 200 connections for four seconds. the order varied over three rounds.

the tables show the median of the three runs for each measure, including the latency percentiles. cpu time per request includes user and system time. rss is resident memory at the end of the sample.

- the default build used clang 17, gnustep base 1.31.1, `libobjc2` 2.2.1 and swift 6.0.3 libdispatch. the app used production defaults with logging off, 256 concurrent requests and 512 connections.
- only the benchmark server loaded the alternative memory allocators. go used `net/http` with `GOMAXPROCS=1`.
- the http-only delegate returned text directly, skipping the app router and executor. the small c server used `ServerKitCore` and a `poll` loop. it omitted app logic, timeouts and general request handling. these two tests also changed how the server scheduled work.

## results

all 57 runs finished without reported http or socket errors.

### `GET /`

| server or allocator | requests/s | cpu µs/request | p50 ms | p99 ms | rss MiB |
|---|---:|---:|---:|---:|---:|
| before fix, clang 17 | 6,793 | 133.1 | 28.93 | 44.11 | 30.9 |
| glibc | 6,955 | 129.8 | 28.21 | 46.22 | 30.5 |
| glibc, clang 21 | 6,864 | 131.1 | 28.49 | 41.62 | 30.5 |
| jemalloc | 6,783 | 133.5 | 28.86 | 44.34 | 31.6 |
| mimalloc | 6,620 | 136.7 | 29.46 | 46.27 | 32.4 |
| tcmalloc | 6,880 | 131.5 | 28.62 | 41.51 | 34.3 |
| http only | 10,558 | 82.0 | 18.85 | 29.27 | 29.0 |
| minimal c | 71,971 | 6.8 | 2.78 | 5.27 | 4.1 |
| go | 29,979 | 23.4 | 7.34 | 143.95 | 16.2 |

### `GET /json`

| server or allocator | requests/s | cpu µs/request | p50 ms | p99 ms | rss MiB |
|---|---:|---:|---:|---:|---:|
| glibc | 5,838 | 156.5 | 33.64 | 46.95 | 30.4 |
| jemalloc | 5,793 | 157.3 | 33.76 | 48.86 | 31.6 |
| mimalloc | 6,151 | 148.1 | 31.96 | 48.09 | 32.6 |
| tcmalloc | 6,098 | 149.0 | 32.35 | 46.16 | 34.4 |
| go | 27,215 | 26.3 | 7.98 | 172.24 | 16.3 |

### `GET /hello/bench`

| server or allocator | requests/s | cpu µs/request | p50 ms | p99 ms | rss MiB |
|---|---:|---:|---:|---:|---:|
| glibc | 5,328 | 173.0 | 36.87 | 55.60 | 30.8 |
| jemalloc | 5,123 | 180.0 | 37.86 | 52.79 | 32.0 |
| mimalloc | 5,156 | 178.9 | 37.82 | 54.83 | 32.2 |
| tcmalloc | 5,543 | 165.9 | 35.59 | 48.71 | 34.5 |
| go | 28,940 | 24.2 | 7.60 | 175.23 | 16.4 |

## allocation counts

after warm-up, a separate three-second run counted `malloc`, `calloc` and `realloc` calls in the glibc build. the table shows approximate calls per completed request. the library columns identify the immediate caller. gnustep often asks `libobjc2` to allocate objects, so the caller may differ from the code that needed the object.

requested bytes include temporary allocations and the sizes passed to `realloc`. they do not show how much memory the process kept.

| workload | all calls | gnustep base | libobjc2 | libdispatch | requested bytes |
|---|---:|---:|---:|---:|---:|
| plaintext | 121.4 | 44.4 | 60.7 | 6.2 | 5,716 |
| json | 140.8 | 51.5 | 68.9 | 6.2 | 7,132 |
| named route | 155.4 | 61.4 | 76.7 | 6.2 | 13,395 |
| http only | 71.8 | 23.1 | 33.4 | 5.2 | 3,962 |
| minimal c | 5.0 | 0 | 0 | 0 | 861 |

gnustep base and `libobjc2` made 87% of the allocation calls on the plain text route. the cpu samples below measure where the server spent its time.

## cpu and allocation sites

`gperftools` sampled each route at 500 samples per second for ten seconds. each run produced 4,564–4,621 samples. on the plain text route, 37.2% were in `libobjc2`, 17.2% in gnustep base and 35.9% in `libc`.

objective-c message dispatch accounted for about 18% of all samples. `objc_release`, `objc_retain` and `objc_retainAutoreleasedReturnValue` together accounted for another 11%. some `libc` addresses could not be matched to functions, so the allocator’s exact share is unknown.

the cpu columns show how often a function appeared on the call stack. a separate five-second run sampled about one in 512 allocation calls and recorded 7,515–7,957 stacks per route. several functions can appear on the same stack, so the percentages overlap.

| function | plaintext cpu | json cpu | named route cpu | named route allocation calls |
|---|---:|---:|---:|---:|
| `SKPathIsUniversallyReserved` | 4.0% | 9.5% | 10.9% | 15.5% |
| `SKNormalizedHostForAuthorization` | 4.1% | 2.9% | 3.1% | 3.3% |
| `SKHTTPResponse` initializer | 5.9% | 5.7% | 5.1% | 16.8% |
| `SKHTTPResponseSerializer` header generation | 6.6% | 6.1% | 5.1% | 5.5% |
| `SKRequest.pathParameters` | unused | unused | 3.7% | 12.0% |

## recommended experiments

1. **create fewer temporary strings when checking reserved paths.** start with `/` and common ascii paths in `SKApplication.m`. keep the same rules for encoded paths and unicode. compare access decisions for hidden files, mixed case, backup suffixes, repeated separators and custom transports.
2. **reuse host and header values within a request.** count repeated conversions to `NSString` and repeated host checks first. reuse a result only when the proxy and trust settings are the same. caching every header would cost memory on routes that read few headers.
3. **measure the first read of a path parameter.** try creating an immutable dictionary directly for one parameter. keep the public dictionary type, wait until the first read and protect concurrent access. avoid retaining the whole input buffer for one value.
4. **keep glibc as the default.** mimalloc improved median json throughput by 5.4% and reduced plain text throughput by 4.8%. tcmalloc improved json and named routes by about 4% each and used about 4 MiB more memory. three short runs on a shared vm gave no clear winner. changing allocators also affects the app’s other native libraries.
5. **leave response construction and serialization in place.** the two response functions appeared in about one eighth of the plain text cpu samples. even the http-only delegate reached just 35% of go’s plain text throughput.

test each change separately with a dedicated server and a separate load generator. this investigation left public response types, headers, cookies, serialization and the default allocator unchanged.
