# HTTP benchmarks on Linux ARM64 · 21 December 2026

At 200 connections, ServerKit with epoll served **12.7–13.3% more requests per second** than the default libdispatch transport. Across the four routes its p99 latency was **52.2–59.5% lower**. It reached **31.9–40.9% of Go’s throughput** on the same routes.

All 112 timed samples completed with 34,389,363 requests, zero reported HTTP errors and zero reported socket errors. The [individual runs](runs.csv) include request counts, latency percentiles, server CPU time, resident memory and load generator CPU use.

## Throughput

Each cell shows requests per second averaged over two five-second runs. Each table is ordered by plaintext throughput.

### 200 connections

| Framework | Plaintext `GET /` | `GET /json` | `GET /hello/bench` | `POST /echo` |
|---|---:|---:|---:|---:|
| Rust Axum | 253,172 | 223,173 | 214,851 | 152,679 |
| Go net/http | 115,329 | 97,062 | 113,516 | 83,681 |
| **ServerKit (epoll)** | 41,851 | 39,666 | 36,202 | 30,318 |
| **ServerKit (libdispatch)** | 37,046 | 35,025 | 32,128 | 26,881 |
| Swift Vapor | 27,984 | 23,224 | 25,561 | 19,362 |
| FastAPI / Uvicorn | 11,714 | 10,987 | 10,427 | 8,971 |
| Rails / Puma | 7,121 | 6,667 | 6,724 | 7,260 |

### 50 connections

| Framework | Plaintext `GET /` | `GET /json` | `GET /hello/bench` | `POST /echo` |
|---|---:|---:|---:|---:|
| Rust Axum | 240,420 | 221,163 | 210,294 | 154,094 |
| Go net/http | 122,633 | 104,816 | 121,276 | 89,355 |
| **ServerKit (epoll)** | 42,496 | 40,082 | 36,654 | 30,223 |
| **ServerKit (libdispatch)** | 37,243 | 35,055 | 31,758 | 26,606 |
| Swift Vapor | 27,964 | 23,275 | 25,482 | 19,321 |
| FastAPI / Uvicorn | 11,915 | 11,126 | 10,642 | 9,116 |
| Rails / Puma | 7,167 | 6,814 | 6,856 | 7,370 |

## ServerKit at 200 connections

Each percentage compares the means for the same route. A negative p99 change means lower tail latency.

| Route | epoll vs libdispatch | epoll vs Vapor | epoll as % of Go | epoll p99 change vs libdispatch |
|---|---:|---:|---:|---:|
| Plaintext | +13.0% | +49.6% | 36.3% | -59.5% |
| JSON | +13.3% | +70.8% | 40.9% | -58.3% |
| Path parameter | +12.7% | +41.6% | 31.9% | -52.6% |
| JSON POST | +12.8% | +56.6% | 36.2% | -52.2% |

To check variation, we divided the absolute difference between each pair of throughput readings by their mean. The largest difference for ServerKit was 2.0%. Across the whole comparison the largest difference was 3.0% for Rails / Puma on `/json` at 200 connections. Two rounds give a limited picture of run-to-run variation.

## What each route does

| Route | Work | Expected result |
|---|---|---|
| `GET /` | Return plain text | `Hello, World!` |
| `GET /json` | Serialize a JSON object | `{"message":"Hello, World!"}` |
| `GET /hello/bench` | Extract the name from the path and format a greeting | `Hello, bench!` |
| `POST /echo` | Parse JSON, read the message and serialize the response | `{"message":"Hello, World!"}` |

The timed POST used the same JSON as the expected result. Before and after each timed run the harness checked HTTP 200, the text or decoded JSON, and reuse of a single connection. These checks also used a different name and varying message values. During load, wrk counted status codes outside 2xx and 3xx and reported connection, read, write and timeout errors. It did not validate every response body.

## Latency, CPU and memory

The following tables show means at 200 connections. Each latency column averages two per-run percentiles. CPU time is server process user plus system time divided by completed requests. RSS is the resident size of the server process at the end of each sample. Each process served all eight conditions in one round, so allocator history can affect RSS. These short runs cannot establish long-term memory stability.

### GET /

| Server | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|
| Rust Axum | 0.80 | 0.83 | 0.89 | 3.94 | 6.83 |
| Go net/http | 1.72 | 2.80 | 3.15 | 8.63 | 13.35 |
| ServerKit (epoll) | 4.69 | 6.41 | 8.28 | 23.89 | 27.27 |
| ServerKit (libdispatch) | 4.85 | 12.51 | 20.46 | 26.96 | 37.52 |
| Swift Vapor | 1.49 | 13.46 | 14.78 | 35.68 | 32.82 |
| FastAPI / Uvicorn | 16.84 | 17.36 | 24.95 | 85.39 | 46.13 |
| Rails / Puma | 27.73 | 30.80 | 33.95 | 140.14 | 92.31 |

### GET /json

| Server | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|
| Rust Axum | 0.90 | 0.98 | 1.06 | 4.47 | 6.88 |
| Go net/http | 2.07 | 3.27 | 3.65 | 10.27 | 13.36 |
| ServerKit (epoll) | 4.95 | 6.82 | 8.19 | 25.20 | 27.41 |
| ServerKit (libdispatch) | 5.26 | 12.12 | 19.63 | 28.52 | 37.83 |
| Swift Vapor | 13.64 | 13.77 | 15.61 | 42.98 | 32.82 |
| FastAPI / Uvicorn | 17.92 | 18.48 | 26.74 | 90.87 | 46.47 |
| Rails / Puma | 29.67 | 32.70 | 34.70 | 149.66 | 92.19 |

### GET /hello/bench

| Server | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|
| Rust Axum | 0.94 | 1.01 | 1.08 | 4.64 | 6.83 |
| Go net/http | 1.75 | 2.83 | 3.19 | 8.79 | 13.36 |
| ServerKit (epoll) | 5.41 | 7.38 | 8.78 | 27.59 | 27.51 |
| ServerKit (libdispatch) | 5.79 | 11.89 | 18.49 | 31.05 | 37.85 |
| Swift Vapor | 13.46 | 13.61 | 15.07 | 39.12 | 32.82 |
| FastAPI / Uvicorn | 18.88 | 19.51 | 27.46 | 95.59 | 46.39 |
| Rails / Puma | 29.41 | 32.50 | 34.56 | 148.31 | 92.14 |

### POST /echo

| Server | p50 ms | p95 ms | p99 ms | CPU µs/req | RSS MiB |
|---|---:|---:|---:|---:|---:|
| Rust Axum | 1.30 | 1.39 | 1.45 | 6.54 | 6.77 |
| Go net/http | 2.41 | 3.82 | 4.15 | 11.93 | 13.36 |
| ServerKit (epoll) | 6.45 | 8.89 | 10.44 | 32.95 | 27.62 |
| ServerKit (libdispatch) | 6.90 | 14.12 | 21.84 | 37.16 | 37.95 |
| Swift Vapor | 13.99 | 14.17 | 18.41 | 51.41 | 32.77 |
| FastAPI / Uvicorn | 22.01 | 22.64 | 30.49 | 111.41 | 46.12 |
| Rails / Puma | 27.27 | 29.73 | 31.72 | 137.37 | 92.76 |

## Test environment

- Ubuntu 24.04.5 LTS, Linux 6.8, ARM64, in an Apple silicon Mac mini VM running other services. One vCPU ran the server and another ran the two wrk threads. All benchmark processes shared a two-CPU quota, low scheduling priority, 1 GiB memory limit and no swap allowance. Memory and CPU pressure were monitored throughout.
- HTTP/1.1 over IPv4 loopback with keep-alive. No TLS, reverse proxy or database traffic. Each server ran as a single process. Application request logs were disabled.
- wrk 4.1.0, 50 and 200 concurrent connections. Each condition had a one-second warm-up and a five-second measurement. Round one ran libdispatch, epoll, Go, Rails, Axum, FastAPI and Vapor. It tested 50 connections first and routes in the order shown above. Round two used fresh processes and reversed the server, connection and route order.
- The tests measure saturated throughput and latency at each server’s own achieved rate. A fixed-rate latency test or a multi-core deployment may give different rankings. The earlier [Hetzner comparison](../benchmarks-2026-12-19.md) used different hardware, CPU placement and logging settings.

On the fastest workloads the load generator had little spare capacity. During Axum plaintext tests it reached 96.5% of its assigned vCPU. Client capacity may therefore have limited the observed throughput.

## Builds and settings

| Server | Configuration |
|---|---|
| ServerKit | [985b494](https://github.com/baanmagnificatapps/serverkit/commit/985b4940cd715b0d602fadfb40d0c4126e70dad1), Clang 18.1.3, CMake Release, ServerKit 0.6.0 GNUstep runtime. Both rows used the same binary and production defaults with 256 concurrent handlers, 512 connections and a 100-request keep-alive cap. The epoll row used `SERVERKIT_HTTP_TRANSPORT=epoll`. |
| Go | Go 1.27.5, standard `net/http` ServeMux and `encoding/json`, `GOMAXPROCS=1`. |
| Rust | Rust 1.100.1, Axum 0.8.9, Cargo release build with one Tokio worker and serde_json. |
| Swift | Swift 6.3.2, Vapor 4.122.4, release build in production mode with error middleware and error-level logging. |
| Python | Python 3.12.3, FastAPI 0.128.8, Uvicorn 0.39.0 using asyncio and h11. |
| Ruby | Ruby 3.3.14, Rails 8.1.4.1 in production API mode, Puma 8.2.0 with three threads and error-level logging. |
