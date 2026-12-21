# serverkit on hetzner · 19 december 2026

the test compared three `GET` routes at 50 and 200 connections. it ran each of nine server setups twice. all 108 runs finished without reported http or socket errors. a [later test](serverkit-rerun-2026-12-19.md) compared only serverkit builds.

## what changed

at 200 connections, both serverkit builds used keep-alive and the same limits and logging settings. the updated build served 19.7% more plain text requests, 13.7% more json requests and 7.5% more requests with a path parameter per second. the test measured lazy request processing and atomic operations together.

on the updated build, turning on keep-alive raised plain text throughput from 4,646 to 8,370 requests per second. average p99 latency fell from 99.1 to 38.4 ms. four workers sharing one cpu handled 7,097 requests per second with a p99 of 102 ms.

at 200 connections, go handled 3.5 to 4.7 times as many requests per second as the updated serverkit default. go also had higher p99 latency in this test. the client and server competed for one cpu. comparing latency at the same request rate on separate machines could give a different result.

## `GET /`

| server | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | http errors | socket errors |
|---|---:|---:|---:|---:|---:|---:|
| serverkit before, keep-alive on | 8,024 | 6,991 | 12.71 | 44.42 | 0 | 0 |
| serverkit now, default keep-alive | 9,407 | 8,370 | 10.71 | 38.38 | 0 | 0 |
| serverkit now, 4 workers | 8,872 | 7,097 | 16.16 | 102.03 | 0 | 0 |
| serverkit now, keep-alive off | 5,711 | 4,646 | 21.29 | 99.11 | 0 | 0 |
| go net/http | 32,034 | 29,189 | 43.74 | 124.71 | 0 | 0 |
| rust axum | 50,615 | 52,867 | 1.85 | 7.31 | 0 | 0 |
| swift vapor | 7,544 | 7,365 | 9.62 | 48.78 | 0 | 0 |
| fastapi / uvicorn | 3,662 | 3,407 | 18.29 | 77.34 | 0 | 0 |
| rails / puma | 1,092 | 1,051 | 57.70 | 226.69 | 0 | 0 |

## `GET /json`

| server | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | http errors | socket errors |
|---|---:|---:|---:|---:|---:|---:|
| serverkit before, keep-alive on | 6,977 | 6,220 | 15.51 | 47.63 | 0 | 0 |
| serverkit now, default keep-alive | 8,175 | 7,074 | 13.37 | 44.95 | 0 | 0 |
| serverkit now, 4 workers | 7,321 | 6,576 | 22.44 | 117.85 | 0 | 0 |
| serverkit now, keep-alive off | 5,236 | 4,259 | 23.13 | 110.17 | 0 | 0 |
| go net/http | 26,552 | 27,818 | 57.00 | 169.42 | 0 | 0 |
| rust axum | 48,134 | 49,143 | 1.90 | 7.41 | 0 | 0 |
| swift vapor | 6,224 | 6,122 | 11.75 | 51.04 | 0 | 0 |
| fastapi / uvicorn | 3,293 | 3,206 | 19.54 | 77.06 | 0 | 0 |
| rails / puma | 1,071 | 960 | 55.55 | 256.65 | 0 | 0 |

## `GET /hello/bench`

| server | req/s at 50 | req/s at 200 | p99 ms at 50 | p99 ms at 200 | http errors | socket errors |
|---|---:|---:|---:|---:|---:|---:|
| serverkit before, keep-alive on | 6,555 | 5,813 | 15.67 | 50.32 | 0 | 0 |
| serverkit now, default keep-alive | 7,250 | 6,252 | 14.34 | 49.28 | 0 | 0 |
| serverkit now, 4 workers | 5,993 | 5,838 | 30.13 | 124.38 | 0 | 0 |
| serverkit now, keep-alive off | 4,738 | 3,779 | 26.59 | 138.91 | 0 | 0 |
| go net/http | 29,095 | 29,661 | 51.88 | 140.19 | 0 | 0 |
| rust axum | 46,897 | 47,034 | 1.94 | 8.20 | 0 | 0 |
| swift vapor | 7,002 | 6,782 | 10.63 | 51.56 | 0 | 0 |
| fastapi / uvicorn | 3,144 | 3,118 | 20.62 | 81.41 | 0 | 0 |
| rails / puma | 1,023 | 881 | 60.45 | 278.78 | 0 | 0 |

## how to read the results

`req/s` means completed requests per second, including http error responses. p99 is the time by which 99% of requests finished. each table shows the average rate and average p99 from two runs. the calculation keeps each run’s p99 separate before averaging.

error counts include both rounds at both connection counts for the route. `wrk` counts responses outside 2xx and 3xx as http errors. socket errors include connection, read, write and timeout failures.

## environment and method

the shared hetzner vm ran ubuntu 26.04.1 lts on kvm. it had two amd epyc rome virtual cpus and 3.7 GiB of ram. the server and load generator shared one logical cpu at low priority. other services stayed up.

`wrk` 4.1.0 used four threads over ipv4 loopback. each round had a two-second warm-up and ten seconds of measurements. the test checked the status and body of each route before and after the run. it used no tls or database.

both serverkit builds used the same cmake release settings, clang 17, gnustep base 1.31.1, `libobjc2` 2.2.1 and swift 6.0.3 libdispatch. the earlier build used the http and app sources from `e02aa71`. both ran in production mode with request and operational logs off. the limits were 256 concurrent requests and 512 connections. keep-alive allowed 100 requests per connection and five seconds of idle time.

| server | versions and settings |
|---|---|
| go | 1.26.8 with `net/http` |
| rust | 1.100.1 with axum 0.8.9 |
| swift | 6.3.2 with vapor 4.122.4 |
| python | 3.14.4 with fastapi 0.128.8 and uvicorn 0.39.0 |
| ruby | 3.3.14 with rails 8.1.4.1 and puma 8.2.0, three threads |

these servers used the original benchmark handlers with linux dependencies. rails and vapor logged requests. serverkit and uvicorn did not. cpu placement, logging, background traffic and runtime versions all affect the results. this test did not measure scaling across cores.

## compiler check

the vm first used clang 21. both serverkit builds exceeded the 64 MiB memory growth limit in the concurrent upload test. rebuilding only the transport connection file with clang 17 reduced growth to 4.7 MiB in a separate check.

the tables use clang 17 for both builds. all 34 suites that run without postgresql passed. a [later investigation](linux-profiling-2026-12-19.md) found and fixed a leak in the linux dispatch wrapper under clang 21. these results predate that fix.
