# serverkit request changes on hetzner · 19 december 2026

the updated default handled 9.8–10.7% more requests per second at 200 connections and 7.6–12.4% more at 50 connections. on all three routes at both loads, both updated runs beat both previous runs. average p99 latency fell in all six comparisons.

the 60 measurements covered 3,581,942 requests. the load generator reported no http or socket errors. all status and response checks passed.

## how to compare the builds

the tables use three versions of serverkit.

- **previous** came from the saved source and edit scripts. it already had keep-alive by default, lazy request fields, atomic request ids and completion handling, and the linux block ownership fix.
- **current** means the updated build tested on 19 december. only `SKApplication.m` and `SKHTTPWirePolicy.m` changed from the previous build. the changes reduced message dispatch and reused host and header values. the test measured these changes together. response construction and serialization stayed the same.
- **original baseline** used `e02aa71` with keep-alive turned on. the current build handled 29.5% more plain text requests per second at 200 connections than this baseline. that figure includes the earlier changes.

only serverkit ran again. the original baseline handled 5,783 plain text requests per second at 200 connections in this run and 6,991 in the [framework comparison](benchmarks-2026-12-19.md). use results from the same run when comparing builds.

the updated default used one worker. the four-worker and keep-alive-off tests each changed one setting in the same binary. the default had the highest throughput and lowest average p99 on every route at both loads.

at 200 connections, turning off keep-alive reduced the plain text rate from 7,489 to 4,415 requests per second. four workers sharing the same cpu handled 6,816 requests per second. their average p99 rose from 41.58 to 121.28 ms.

## effect of the latest request changes

| route | connections | previous req/s | current req/s | change | previous p99 (ms) | current p99 (ms) |
|---|---:|---:|---:|---:|---:|---:|
| `/` | 50 | 7,934 | 8,536 | +7.6% | 12.14 | 11.53 |
| `/` | 200 | 6,763 | 7,489 | +10.7% | 45.75 | 41.58 |
| `/json` | 50 | 6,678 | 7,507 | +12.4% | 14.65 | 14.18 |
| `/json` | 200 | 5,977 | 6,567 | +9.9% | 48.70 | 44.07 |
| `/hello/bench` | 50 | 5,883 | 6,580 | +11.9% | 16.05 | 15.66 |
| `/hello/bench` | 200 | 5,354 | 5,878 | +9.8% | 51.64 | 49.41 |

## all serverkit configurations

### `GET /`

| configuration | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | http errors | socket errors |
|---|---:|---:|---:|---:|---:|---:|
| before request optimizations | 7,934 | 6,763 | 12.14 | 45.75 | 0 | 0 |
| current default | 8,536 | 7,489 | 11.53 | 41.58 | 0 | 0 |
| original baseline with keep-alive | 6,531 | 5,783 | 15.62 | 48.23 | 0 | 0 |
| current with four workers | 8,079 | 6,816 | 21.07 | 121.28 | 0 | 0 |
| current with keep-alive off | 5,372 | 4,415 | 22.62 | 105.31 | 0 | 0 |

### `GET /json`

| configuration | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | http errors | socket errors |
|---|---:|---:|---:|---:|---:|---:|
| before request optimizations | 6,678 | 5,977 | 14.65 | 48.70 | 0 | 0 |
| current default | 7,507 | 6,567 | 14.18 | 44.07 | 0 | 0 |
| original baseline with keep-alive | 5,594 | 5,095 | 19.81 | 56.29 | 0 | 0 |
| current with four workers | 7,008 | 5,755 | 20.69 | 130.50 | 0 | 0 |
| current with keep-alive off | 4,550 | 3,875 | 26.20 | 124.66 | 0 | 0 |

### `GET /hello/bench`

| configuration | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | http errors | socket errors |
|---|---:|---:|---:|---:|---:|---:|
| before request optimizations | 5,883 | 5,354 | 16.05 | 51.64 | 0 | 0 |
| current default | 6,580 | 5,878 | 15.66 | 49.41 | 0 | 0 |
| original baseline with keep-alive | 5,197 | 4,753 | 23.99 | 58.81 | 0 | 0 |
| current with four workers | 5,043 | 5,196 | 39.09 | 144.02 | 0 | 0 |
| current with keep-alive off | 4,444 | 3,606 | 27.04 | 126.06 | 0 | 0 |

## individual rounds

| build | route | connections | round 1 req/s | round 2 req/s | round 1 p99 (ms) | round 2 p99 (ms) |
|---|---|---:|---:|---:|---:|---:|
| before request optimizations | `/` | 50 | 7,751 | 8,117 | 12.35 | 11.93 |
| before request optimizations | `/` | 200 | 6,753 | 6,774 | 46.98 | 44.52 |
| before request optimizations | `/json` | 50 | 6,832 | 6,524 | 14.35 | 14.95 |
| before request optimizations | `/json` | 200 | 6,046 | 5,908 | 48.68 | 48.71 |
| before request optimizations | `/hello/bench` | 50 | 5,799 | 5,966 | 16.45 | 15.64 |
| before request optimizations | `/hello/bench` | 200 | 5,404 | 5,304 | 50.27 | 53.00 |
| current default | `/` | 50 | 8,679 | 8,394 | 10.97 | 12.09 |
| current default | `/` | 200 | 7,499 | 7,479 | 41.49 | 41.67 |
| current default | `/json` | 50 | 7,562 | 7,451 | 13.84 | 14.51 |
| current default | `/json` | 200 | 6,547 | 6,586 | 43.36 | 44.78 |
| current default | `/hello/bench` | 50 | 6,597 | 6,563 | 15.85 | 15.47 |
| current default | `/hello/bench` | 200 | 5,903 | 5,854 | 49.59 | 49.22 |
| original baseline with keep-alive | `/` | 50 | 6,442 | 6,620 | 15.86 | 15.38 |
| original baseline with keep-alive | `/` | 200 | 5,744 | 5,822 | 48.37 | 48.10 |
| original baseline with keep-alive | `/json` | 50 | 5,561 | 5,627 | 20.75 | 18.87 |
| original baseline with keep-alive | `/json` | 200 | 5,178 | 5,012 | 50.40 | 62.18 |
| original baseline with keep-alive | `/hello/bench` | 50 | 5,154 | 5,241 | 24.52 | 23.47 |
| original baseline with keep-alive | `/hello/bench` | 200 | 4,675 | 4,831 | 58.40 | 59.22 |
| current with four workers | `/` | 50 | 8,100 | 8,058 | 20.15 | 21.99 |
| current with four workers | `/` | 200 | 6,997 | 6,635 | 109.66 | 132.90 |
| current with four workers | `/json` | 50 | 7,107 | 6,909 | 19.94 | 21.43 |
| current with four workers | `/json` | 200 | 5,599 | 5,911 | 136.63 | 124.36 |
| current with four workers | `/hello/bench` | 50 | 4,945 | 5,141 | 39.14 | 39.04 |
| current with four workers | `/hello/bench` | 200 | 5,247 | 5,145 | 138.06 | 149.98 |
| current with keep-alive off | `/` | 50 | 5,453 | 5,292 | 21.41 | 23.83 |
| current with keep-alive off | `/` | 200 | 4,369 | 4,462 | 105.99 | 104.63 |
| current with keep-alive off | `/json` | 50 | 4,634 | 4,466 | 25.78 | 26.62 |
| current with keep-alive off | `/json` | 200 | 3,720 | 4,030 | 132.76 | 116.57 |
| current with keep-alive off | `/hello/bench` | 50 | 4,434 | 4,454 | 26.94 | 27.14 |
| current with keep-alive off | `/hello/bench` | 200 | 3,649 | 3,562 | 127.12 | 125.01 |

## method and limitations

the shared hetzner vm ran ubuntu 26.04.1 on two amd epyc rome virtual cpus with 3.7 GiB of ram. the server and `wrk` shared one logical cpu at low priority. together they had 1,450 MiB of memory and a limit of 160 tasks. other services stayed up.

the build used clang 17, cmake release mode, gnustep base 1.31.1, `libobjc2` 2.2.1 and swift 6.0.3 libdispatch. the app used production defaults with request and operational logs off, 256 concurrent requests and 512 connections.

`wrk` 4.1.0 ran four threads at 50 and 200 connections. each run had a two-second warm-up and ten seconds of measurements. the test checked the status and body of each route before and after load.

the order was previous build, current default, original baseline, four workers, then keep-alive off. each setup ran twice per route and connection count. the summary tables average the unrounded rates and the two p99 values. the error columns add both rounds at both connection counts. http errors count responses outside 2xx and 3xx. socket errors include connection, read, write and timeout failures.

all requests used loopback without tls or a database. the fixed order and shared cpu affect the results. the latency measurements include time competing with the client for the cpu. the four-worker test cannot predict how workers scale across cores.
