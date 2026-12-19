# ServerKit on Hetzner · 19 December 2026

The [ServerKit-only rerun](serverkit-rerun-2026-12-19.md) measures the later request optimizations against freshly built ServerKit baselines. The original comparison below is unchanged.

The benchmark covers three GET endpoints, two connection counts and two rounds for each of nine configurations. The extra configuration runs the pre-change code with keep-alive enabled. The before and after rows use the same concurrency limits and logging settings.

## What changed

With keep-alive enabled on both builds, the new code handled 19.7% more
plaintext requests, 13.7% more JSON requests and 7.5% more requests with a
route parameter at 200 connections. The smaller gain on the dynamic route
is consistent with the handler actually using the path parameter. These
measurements combine lazy request processing and atomic operations. They
cannot separate the effect of each change.

On the new build, enabling keep-alive raised plaintext throughput from 4,646
to 8,370 requests per second at 200 connections. Mean p99 fell from 99.1 to
38.4 ms. With four workers, throughput fell to 7,097 and p99 rose to 102 ms.
All four workers shared the same CPU.

Go handled 3.5–4.7 times as many requests per second at 200 connections.
Its p99 was higher in this run. The client and server competed for a single
CPU at saturation, so the latency ranking may change on separate machines
or at a fixed request rate. Test at equal offered load before drawing
conclusions about production latency.

All 108 measured runs completed with zero reported HTTP or socket errors.

## GET /

| Server | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | HTTP errors | Socket errors |
|---|---:|---:|---:|---:|---:|---:|
| ServerKit before, keep-alive on | 8,024 | 6,991 | 12.71 | 44.42 | 0 | 0 |
| ServerKit now, default keep-alive | 9,407 | 8,370 | 10.71 | 38.38 | 0 | 0 |
| ServerKit now, 4 workers | 8,872 | 7,097 | 16.16 | 102.03 | 0 | 0 |
| ServerKit now, keep-alive off | 5,711 | 4,646 | 21.29 | 99.11 | 0 | 0 |
| Go net/http | 32,034 | 29,189 | 43.74 | 124.71 | 0 | 0 |
| Rust Axum | 50,615 | 52,867 | 1.85 | 7.31 | 0 | 0 |
| Swift Vapor | 7,544 | 7,365 | 9.62 | 48.78 | 0 | 0 |
| FastAPI / Uvicorn | 3,662 | 3,407 | 18.29 | 77.34 | 0 | 0 |
| Rails / Puma | 1,092 | 1,051 | 57.70 | 226.69 | 0 | 0 |

## GET /json

| Server | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | HTTP errors | Socket errors |
|---|---:|---:|---:|---:|---:|---:|
| ServerKit before, keep-alive on | 6,977 | 6,220 | 15.51 | 47.63 | 0 | 0 |
| ServerKit now, default keep-alive | 8,175 | 7,074 | 13.37 | 44.95 | 0 | 0 |
| ServerKit now, 4 workers | 7,321 | 6,576 | 22.44 | 117.85 | 0 | 0 |
| ServerKit now, keep-alive off | 5,236 | 4,259 | 23.13 | 110.17 | 0 | 0 |
| Go net/http | 26,552 | 27,818 | 57.00 | 169.42 | 0 | 0 |
| Rust Axum | 48,134 | 49,143 | 1.90 | 7.41 | 0 | 0 |
| Swift Vapor | 6,224 | 6,122 | 11.75 | 51.04 | 0 | 0 |
| FastAPI / Uvicorn | 3,293 | 3,206 | 19.54 | 77.06 | 0 | 0 |
| Rails / Puma | 1,071 | 960 | 55.55 | 256.65 | 0 | 0 |

## GET /hello/bench

| Server | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | HTTP errors | Socket errors |
|---|---:|---:|---:|---:|---:|---:|
| ServerKit before, keep-alive on | 6,555 | 5,813 | 15.67 | 50.32 | 0 | 0 |
| ServerKit now, default keep-alive | 7,250 | 6,252 | 14.34 | 49.28 | 0 | 0 |
| ServerKit now, 4 workers | 5,993 | 5,838 | 30.13 | 124.38 | 0 | 0 |
| ServerKit now, keep-alive off | 4,738 | 3,779 | 26.59 | 138.91 | 0 | 0 |
| Go net/http | 29,095 | 29,661 | 51.88 | 140.19 | 0 | 0 |
| Rust Axum | 46,897 | 47,034 | 1.94 | 8.20 | 0 | 0 |
| Swift Vapor | 7,002 | 6,782 | 10.63 | 51.56 | 0 | 0 |
| FastAPI / Uvicorn | 3,144 | 3,118 | 20.62 | 81.41 | 0 | 0 |
| Rails / Puma | 1,023 | 881 | 60.45 | 278.78 | 0 | 0 |

## How to read the results

Throughput and p99 are arithmetic means of two runs. A mean of p99s differs from a percentile computed over combined request samples. The error columns sum both rounds and both connection counts for each endpoint. HTTP errors are wrk responses outside 2xx and 3xx. Socket errors include connection, read, write and timeout counts. Throughput includes completed HTTP error responses. See the individual runs before comparing noisy cells.

## Environment and method

- Ubuntu 26.04.1 LTS on a shared 2-vCPU AMD EPYC Rome KVM host with 3.7 GiB RAM. All benchmark processes including the load generator shared one logical CPU at reduced scheduling priority. Other services remained live.
- wrk 4.1.0 on IPv4 loopback with four threads, 50 or 200 connections, a two-second warm-up and ten measured seconds per round. Each server returned the expected status and payload for all three routes before load. The harness checked responses again after load.
- ServerKit was built in CMake Release mode using Clang 17, GNUstep Base 1.31.1, libobjc2 2.2.1 and the Swift 6.0.3 libdispatch. The baseline uses the pre-edit HTTP and application sources from the local checkout at `e02aa71`. Both builds shared the same working-tree build configuration. Both use production configuration with request and operational logging off, 256 concurrent requests and 512 connections. Keep-alive uses the existing 100-request limit and five-second idle timeout.
- The other servers use the original benchmark handlers with Linux dependencies. Go 1.26.8, Rust 1.100.1 with Axum 0.8.9, Swift 6.3.2 with Vapor 4.122.4, FastAPI 0.128.8 with Uvicorn 0.39.0, Ruby 3.3.14 with Rails 8.1.4.1 and Puma 8.2.0. Puma used three threads. Rails and Vapor logged requests, while ServerKit and Uvicorn had request logging disabled. Python was 3.14.4.
- This measures short, local HTTP requests with no database or TLS. CPU placement, runtime versions, background traffic and same-host load generation limit cross-machine comparisons. No claim of dedicated-server capacity or multi-core scaling is intended.

## Compiler check

The VM initially used Clang 21. The concurrent upload memory test exceeded its 64 MiB growth limit with both the pre-change and modified transport. Rebuilding only the transport connection file with Clang 17 reduced measured growth to 4.7 MiB in a diagnostic run. The final comparison uses Clang 17 throughout both ServerKit builds. All 34 non-PostgreSQL suites passed on the VM with Clang 17. A [follow-up profile](linux-profiling-2026-12-19.md) identified and fixed a leak in the Linux dispatch wrapper under Clang 21. The benchmark tables above predate that fix.
