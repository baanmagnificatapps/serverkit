# ServerKit request optimizations on Hetzner · 19 December 2026

The current default handled **9.8–10.7% more requests per second at 200 connections** than the build immediately before the changes to message dispatch, host processing and header reuse. At 50 connections the gains ranged from 7.6% to 12.4%. On every route at both connection counts, both current runs beat both previous runs in throughput.

Mean p99 improved in all six comparisons. The 60 measurements covered 3,581,942 requests with no reported HTTP or socket errors. All status and payload checks passed. These measurements cover the changes together. They cannot separate the contribution of individual optimizations.

## How to compare the builds

- **Previous** was reconstructed from the saved ServerKit sources and edit scripts. It includes default keep-alive, lazy request fields, atomic request IDs and completion handling, and the Linux block ownership fix. Only `SKApplication.m` and `SKHTTPWirePolicy.m` differ between this build and the current default.
- **Current** is the working tree with the new request processing. The default uses one worker. The four-worker and keep-alive-off variants use the same executable with one setting changed. Response construction and serialization were unchanged.
- **Original baseline** uses the saved pre-optimization sources at `e02aa71` with keep-alive explicitly enabled. At 200 connections, current plaintext throughput was 29.5% higher than this baseline. That comparison includes the earlier changes.

Only ServerKit was rerun. The [original framework comparison](benchmarks-2026-12-19.md) remains a historical result. The original baseline itself delivered 5,783 plaintext requests/s at 200 connections this time, compared with 6,991 in that report. Compare builds within this run to limit the effect of changing host conditions.

The default had the highest throughput and lowest mean p99 for every route at both connection counts. At 200 connections, disabling keep-alive reduced plaintext throughput from 7,489 to 4,415 requests/s. Four workers on the same CPU delivered 6,816 requests/s and increased mean p99 from 41.58 to 121.28 ms.

## Effect of the latest request changes

| Route | Connections | Previous req/s | Current req/s | Change | Previous p99 (ms) | Current p99 (ms) |
|---|---:|---:|---:|---:|---:|---:|
| `/` | 50 | 7,934 | 8,536 | +7.6% | 12.14 | 11.53 |
| `/` | 200 | 6,763 | 7,489 | +10.7% | 45.75 | 41.58 |
| `/json` | 50 | 6,678 | 7,507 | +12.4% | 14.65 | 14.18 |
| `/json` | 200 | 5,977 | 6,567 | +9.9% | 48.70 | 44.07 |
| `/hello/bench` | 50 | 5,883 | 6,580 | +11.9% | 16.05 | 15.66 |
| `/hello/bench` | 200 | 5,354 | 5,878 | +9.8% | 51.64 | 49.41 |

## All ServerKit configurations

### GET `/`

| Configuration | Req/s at 50 | Req/s at 200 | p99 ms at 50 | p99 ms at 200 | HTTP errors | Socket errors |
|---|---:|---:|---:|---:|---:|---:|
| Before request optimizations | 7,934 | 6,763 | 12.14 | 45.75 | 0 | 0 |
| Current default | 8,536 | 7,489 | 11.53 | 41.58 | 0 | 0 |
| Original baseline with keep-alive | 6,531 | 5,783 | 15.62 | 48.23 | 0 | 0 |
| Current with four workers | 8,079 | 6,816 | 21.07 | 121.28 | 0 | 0 |
| Current with keep-alive off | 5,372 | 4,415 | 22.62 | 105.31 | 0 | 0 |

### GET `/json`

| Configuration | Req/s at 50 | Req/s at 200 | p99 ms at 50 | p99 ms at 200 | HTTP errors | Socket errors |
|---|---:|---:|---:|---:|---:|---:|
| Before request optimizations | 6,678 | 5,977 | 14.65 | 48.70 | 0 | 0 |
| Current default | 7,507 | 6,567 | 14.18 | 44.07 | 0 | 0 |
| Original baseline with keep-alive | 5,594 | 5,095 | 19.81 | 56.29 | 0 | 0 |
| Current with four workers | 7,008 | 5,755 | 20.69 | 130.50 | 0 | 0 |
| Current with keep-alive off | 4,550 | 3,875 | 26.20 | 124.66 | 0 | 0 |

### GET `/hello/bench`

| Configuration | Req/s at 50 | Req/s at 200 | p99 ms at 50 | p99 ms at 200 | HTTP errors | Socket errors |
|---|---:|---:|---:|---:|---:|---:|
| Before request optimizations | 5,883 | 5,354 | 16.05 | 51.64 | 0 | 0 |
| Current default | 6,580 | 5,878 | 15.66 | 49.41 | 0 | 0 |
| Original baseline with keep-alive | 5,197 | 4,753 | 23.99 | 58.81 | 0 | 0 |
| Current with four workers | 5,043 | 5,196 | 39.09 | 144.02 | 0 | 0 |
| Current with keep-alive off | 4,444 | 3,606 | 27.04 | 126.06 | 0 | 0 |

## Individual rounds

| Build | Route | Connections | Round 1 req/s | Round 2 req/s | Round 1 p99 (ms) | Round 2 p99 (ms) |
|---|---|---:|---:|---:|---:|---:|
| Before request optimizations | `/` | 50 | 7,751 | 8,117 | 12.35 | 11.93 |
| Before request optimizations | `/` | 200 | 6,753 | 6,774 | 46.98 | 44.52 |
| Before request optimizations | `/json` | 50 | 6,832 | 6,524 | 14.35 | 14.95 |
| Before request optimizations | `/json` | 200 | 6,046 | 5,908 | 48.68 | 48.71 |
| Before request optimizations | `/hello/bench` | 50 | 5,799 | 5,966 | 16.45 | 15.64 |
| Before request optimizations | `/hello/bench` | 200 | 5,404 | 5,304 | 50.27 | 53.00 |
| Current default | `/` | 50 | 8,679 | 8,394 | 10.97 | 12.09 |
| Current default | `/` | 200 | 7,499 | 7,479 | 41.49 | 41.67 |
| Current default | `/json` | 50 | 7,562 | 7,451 | 13.84 | 14.51 |
| Current default | `/json` | 200 | 6,547 | 6,586 | 43.36 | 44.78 |
| Current default | `/hello/bench` | 50 | 6,597 | 6,563 | 15.85 | 15.47 |
| Current default | `/hello/bench` | 200 | 5,903 | 5,854 | 49.59 | 49.22 |
| Original baseline with keep-alive | `/` | 50 | 6,442 | 6,620 | 15.86 | 15.38 |
| Original baseline with keep-alive | `/` | 200 | 5,744 | 5,822 | 48.37 | 48.10 |
| Original baseline with keep-alive | `/json` | 50 | 5,561 | 5,627 | 20.75 | 18.87 |
| Original baseline with keep-alive | `/json` | 200 | 5,178 | 5,012 | 50.40 | 62.18 |
| Original baseline with keep-alive | `/hello/bench` | 50 | 5,154 | 5,241 | 24.52 | 23.47 |
| Original baseline with keep-alive | `/hello/bench` | 200 | 4,675 | 4,831 | 58.40 | 59.22 |
| Current with four workers | `/` | 50 | 8,100 | 8,058 | 20.15 | 21.99 |
| Current with four workers | `/` | 200 | 6,997 | 6,635 | 109.66 | 132.90 |
| Current with four workers | `/json` | 50 | 7,107 | 6,909 | 19.94 | 21.43 |
| Current with four workers | `/json` | 200 | 5,599 | 5,911 | 136.63 | 124.36 |
| Current with four workers | `/hello/bench` | 50 | 4,945 | 5,141 | 39.14 | 39.04 |
| Current with four workers | `/hello/bench` | 200 | 5,247 | 5,145 | 138.06 | 149.98 |
| Current with keep-alive off | `/` | 50 | 5,453 | 5,292 | 21.41 | 23.83 |
| Current with keep-alive off | `/` | 200 | 4,369 | 4,462 | 105.99 | 104.63 |
| Current with keep-alive off | `/json` | 50 | 4,634 | 4,466 | 25.78 | 26.62 |
| Current with keep-alive off | `/json` | 200 | 3,720 | 4,030 | 132.76 | 116.57 |
| Current with keep-alive off | `/hello/bench` | 50 | 4,434 | 4,454 | 26.94 | 27.14 |
| Current with keep-alive off | `/hello/bench` | 200 | 3,649 | 3,562 | 127.12 | 125.01 |

## Method and limitations

The shared Hetzner VM ran Ubuntu 26.04.1 on two AMD EPYC Rome virtual CPUs with 3.7 GiB RAM. The benchmark server and wrk shared one logical CPU at reduced priority, with 1,450 MiB combined memory and a 160-task limit. Other services remained live. Only loopback traffic was used. The four-worker result describes contention on one CPU and cannot predict scaling across cores.

The private toolchain used Clang 17 in CMake Release mode, GNUstep Base 1.31.1, libobjc2 2.2.1 and Swift 6.0.3 libdispatch. The application used production defaults with request and operational logging disabled, 256 concurrent requests and 512 connections. The harness checked HTTP status and response bodies on each route before and after load.

wrk 4.1.0 ran four threads at 50 and 200 connections. Each measurement followed a two-second warm-up and lasted ten seconds. The harness measured the previous build, current default, original baseline, four workers and keep-alive off in sequence. Each configuration ran two rounds per route and connection count. The tables use arithmetic means of unrounded throughput and per-run p99. A mean of p99s differs from a pooled percentile. Error columns sum both rounds at both connection counts. HTTP errors count responses outside 2xx and 3xx. Socket errors include connect, read, write and timeout counts.

The measured gains are estimates from two rounds in a fixed order on a shared host. The test did not use TLS or a database. The same CPU generated and served requests, so measured latency includes competition with the load generator.
