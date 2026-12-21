# http benchmarks on linux arm64 · 21 december 2026

at 200 connections, serverkit handled 12.7–13.3% more requests per second with epoll than with libdispatch. p99 latency fell by 52.2–59.5%. epoll reached 31.9–40.9% of go’s throughput on the same routes.

the load generator reported no http or socket errors across 34,389,363 requests in 112 timed runs. the [individual runs](runs.csv) include request counts, latency, server memory and cpu use on both sides of the connection.

## throughput

the tables show requests per second, averaged over two five-second runs. rows are sorted by the rate for `GET /`.

### 200 connections

| framework | plaintext `GET /` | `GET /json` | `GET /hello/bench` | `POST /echo` |
|---|---:|---:|---:|---:|
| rust axum | 253,172 | 223,173 | 214,851 | 152,679 |
| go net/http | 115,329 | 97,062 | 113,516 | 83,681 |
| **serverkit (epoll)** | 41,851 | 39,666 | 36,202 | 30,318 |
| **serverkit (libdispatch)** | 37,046 | 35,025 | 32,128 | 26,881 |
| swift vapor | 27,984 | 23,224 | 25,561 | 19,362 |
| fastapi / uvicorn | 11,714 | 10,987 | 10,427 | 8,971 |
| rails / puma | 7,121 | 6,667 | 6,724 | 7,260 |

### 50 connections

| framework | plaintext `GET /` | `GET /json` | `GET /hello/bench` | `POST /echo` |
|---|---:|---:|---:|---:|
| rust axum | 240,420 | 221,163 | 210,294 | 154,094 |
| go net/http | 122,633 | 104,816 | 121,276 | 89,355 |
| **serverkit (epoll)** | 42,496 | 40,082 | 36,654 | 30,223 |
| **serverkit (libdispatch)** | 37,243 | 35,055 | 31,758 | 26,606 |
| swift vapor | 27,964 | 23,275 | 25,482 | 19,321 |
| fastapi / uvicorn | 11,915 | 11,126 | 10,642 | 9,116 |
| rails / puma | 7,167 | 6,814 | 6,856 | 7,370 |

## serverkit at 200 connections

each row compares the averages for one route. the first three percentages refer to requests per second. a negative value in the last column means p99 latency fell.

| route | epoll vs libdispatch | epoll vs vapor | epoll as % of go | epoll p99 change vs libdispatch |
|---|---:|---:|---:|---:|
| plaintext | +13.0% | +49.6% | 36.3% | -59.5% |
| json | +13.3% | +70.8% | 40.9% | -58.3% |
| path parameter | +12.7% | +41.6% | 31.9% | -52.6% |
| json `POST` | +12.8% | +56.6% | 36.2% | -52.2% |

to compare the two runs, we divided the difference between the higher and lower rates by their average. the largest difference for serverkit was 2.0%. the largest overall was 3.0% for rails with puma on `/json` at 200 connections. two runs give only a rough estimate of variation.

## what each route does

| route | work | expected result |
|---|---|---|
| `GET /` | return plain text | `Hello, World!` |
| `GET /json` | convert an object to json | `{"message":"Hello, World!"}` |
| `GET /hello/bench` | read the name from the path and use it in a greeting | `Hello, bench!` |
| `POST /echo` | parse json, read the message and return it as json | `{"message":"Hello, World!"}` |

the timed `POST` used the same json for the request and the expected response. before and after each run, the test checked status `200`, the text or decoded json, and whether the connection stayed open for reuse. it also tried a different name and different messages.

during the timed runs, `wrk` counted responses outside 2xx and 3xx and recorded connection, read, write and timeout errors. it did not check every response body.

## latency, cpu and memory

the next four tables show results at 200 connections.

- p50, p95 and p99 are the times by which 50%, 95% and 99% of requests finished. each column averages the two runs’ percentiles.
- cpu time per request is the server’s user and system time divided by completed requests.
- rss is the server’s resident memory at the end of the sample. one process handled all eight tests in a round. memory from earlier tests can affect later readings. see the [eight-hour test](../reliability/2026-12-21/README.md) for longer runs.

### `GET /`

| server | p50 ms | p95 ms | p99 ms | cpu µs/req | rss MiB |
|---|---:|---:|---:|---:|---:|
| rust axum | 0.80 | 0.83 | 0.89 | 3.94 | 6.83 |
| go net/http | 1.72 | 2.80 | 3.15 | 8.63 | 13.35 |
| serverkit (epoll) | 4.69 | 6.41 | 8.28 | 23.89 | 27.27 |
| serverkit (libdispatch) | 4.85 | 12.51 | 20.46 | 26.96 | 37.52 |
| swift vapor | 1.49 | 13.46 | 14.78 | 35.68 | 32.82 |
| fastapi / uvicorn | 16.84 | 17.36 | 24.95 | 85.39 | 46.13 |
| rails / puma | 27.73 | 30.80 | 33.95 | 140.14 | 92.31 |

### `GET /json`

| server | p50 ms | p95 ms | p99 ms | cpu µs/req | rss MiB |
|---|---:|---:|---:|---:|---:|
| rust axum | 0.90 | 0.98 | 1.06 | 4.47 | 6.88 |
| go net/http | 2.07 | 3.27 | 3.65 | 10.27 | 13.36 |
| serverkit (epoll) | 4.95 | 6.82 | 8.19 | 25.20 | 27.41 |
| serverkit (libdispatch) | 5.26 | 12.12 | 19.63 | 28.52 | 37.83 |
| swift vapor | 13.64 | 13.77 | 15.61 | 42.98 | 32.82 |
| fastapi / uvicorn | 17.92 | 18.48 | 26.74 | 90.87 | 46.47 |
| rails / puma | 29.67 | 32.70 | 34.70 | 149.66 | 92.19 |

### `GET /hello/bench`

| server | p50 ms | p95 ms | p99 ms | cpu µs/req | rss MiB |
|---|---:|---:|---:|---:|---:|
| rust axum | 0.94 | 1.01 | 1.08 | 4.64 | 6.83 |
| go net/http | 1.75 | 2.83 | 3.19 | 8.79 | 13.36 |
| serverkit (epoll) | 5.41 | 7.38 | 8.78 | 27.59 | 27.51 |
| serverkit (libdispatch) | 5.79 | 11.89 | 18.49 | 31.05 | 37.85 |
| swift vapor | 13.46 | 13.61 | 15.07 | 39.12 | 32.82 |
| fastapi / uvicorn | 18.88 | 19.51 | 27.46 | 95.59 | 46.39 |
| rails / puma | 29.41 | 32.50 | 34.56 | 148.31 | 92.14 |

### `POST /echo`

| server | p50 ms | p95 ms | p99 ms | cpu µs/req | rss MiB |
|---|---:|---:|---:|---:|---:|
| rust axum | 1.30 | 1.39 | 1.45 | 6.54 | 6.77 |
| go net/http | 2.41 | 3.82 | 4.15 | 11.93 | 13.36 |
| serverkit (epoll) | 6.45 | 8.89 | 10.44 | 32.95 | 27.62 |
| serverkit (libdispatch) | 6.90 | 14.12 | 21.84 | 37.16 | 37.95 |
| swift vapor | 13.99 | 14.17 | 18.41 | 51.41 | 32.77 |
| fastapi / uvicorn | 22.01 | 22.64 | 30.49 | 111.41 | 46.12 |
| rails / puma | 27.27 | 29.73 | 31.72 | 137.37 | 92.76 |

## test environment

the vm ran ubuntu 24.04.5 lts with linux 6.8 on an apple silicon mac mini. other services stayed up. the server had one virtual cpu. the two `wrk` threads shared another. the test ran at low priority with a two-cpu quota, 1 GiB of memory and no swap. the test monitored cpu and memory pressure.

each server used one process with request logging off. traffic used http/1.1 keep-alive over ipv4 loopback. there was no tls, reverse proxy or database.

`wrk` 4.1.0 tested 50 and 200 connections. each test warmed up for one second and ran for five seconds. round one used libdispatch, epoll, go, rails, axum, fastapi and vapor in that order. it tested 50 connections first and used the route order above. round two started fresh processes and reversed all three orders.

each server ran at its own highest measured rate. latency at a fixed request rate or on multiple cores may differ. the [hetzner tests](../benchmarks-2026-12-19.md) also used different hardware, cpu assignments and logging settings.

during the axum plain text tests, the client used 96.5% of its cpu. the client may have limited the measured rate.

## builds and settings

| server | configuration |
|---|---|
| serverkit | [985b494](https://github.com/baanmagnificatapps/serverkit/commit/985b4940cd715b0d602fadfb40d0c4126e70dad1), clang 18.1.3, cmake release and the 0.6.0 gnustep runtime. both rows used the same binary with production defaults, 256 concurrent handlers, 512 connections and 100 requests per connection. the epoll test set `SERVERKIT_HTTP_TRANSPORT=epoll`. |
| go | 1.27.5, `net/http` with `ServeMux`, `encoding/json` and `GOMAXPROCS=1` |
| rust | 1.100.1, axum 0.8.9, cargo release build, one tokio worker and `serde_json` |
| swift | 6.3.2, vapor 4.122.4, release build in production mode with error middleware and error-level logging |
| python | 3.12.3, fastapi 0.128.8 and uvicorn 0.39.0 with `asyncio` and `h11` |
| ruby | 3.3.14, rails 8.1.4.1 in production api mode and puma 8.2.0 with three threads and error-level logging |
