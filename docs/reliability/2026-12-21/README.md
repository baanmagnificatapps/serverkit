# serverkit reliability test · 21 december 2026

[how to run the tests](../README.md) · [original run](baseline.csv) · [eight-hour run](samples.csv) · [background jobs](jobs.csv)

both servers ran for eight hours. the clients checked 5,946,175 responses. all matched. neither server crashed or dropped a connection unexpectedly. both answered a new request after the idle period and shut down cleanly.

the original run stopped after about 35 minutes when the test reached its shared 448 MiB memory limit. at 34 minutes 30 seconds, the updated build used 38.6 MiB on epoll and 39.9 MiB on dispatch. that was about 82% less memory per server than at the same point in the original run.

memory use still rose by about 17 MiB per server in the last 5½ hours.

![epoll reached 216 MiB in under 35 minutes on 0.7.0. over eight hours, the updated build peaked at 64.4 MiB on epoll and 71.4 MiB on dispatch.](memory.svg)

the charts use different scales. the left chart compares the two epoll builds over the first 35 minutes. the right chart shows both transports on the updated build for eight hours.

## builds and environment

the first run used [v0.7.0](https://github.com/baanmagnificatapps/serverkit/tree/7dfafbebc44ad85b1b40cfe9e7f509172ba9dbe3) with the test app. the second used the same source with the fixes in [4cc04c0](https://github.com/baanmagnificatapps/serverkit/commit/4cc04c0e1060b31f964318b663bd2621bbe34301).

the vm ran ubuntu 24.04 on arm64 with five virtual cpus and 2.8 GiB of ram. other services ran on the same host. the python clients sent requests only to the local test servers. clang 18.1.3 built both versions of the test app on ubuntu arm64 with serverkit’s private runtime.

| test app | sha-256 |
|---|---|
| release build | `fce5318d75a729782f8822989295014166e46222663a672e8e8e9cbdc099e8ab` |
| build with sanitizers | `b9ceb13886052fe733c494e5906dc24e5738058a43157907a46e561fabb32dd4` |

- the short tests shared one cpu and 512 MiB of memory.
- both servers and both load generators shared 90% of one cpu and 448 MiB during the eight-hour run. the job ran at low priority without swap. it stopped if available memory fell below 950,000 KiB or cpu or memory pressure exceeded the host limits.
- each server had 12 test clients with a combined target of 110 requests per second while active. the test checked response contents and connections. the rate limit kept this test below maximum throughput.
- the database tests used a temporary postgresql 16 cluster on a separate local port. the eight-hour test made no database calls.

## what failed and what changed

the first run reached the following resident memory levels before it stopped.

| baseline rss | startup | after 30 min steady | after another 4 min 30 s mixed |
|---|---:|---:|---:|
| epoll | 26.4 MiB | 63.9 MiB | 215.6 MiB |
| dispatch | 26.0 MiB | 63.6 MiB | 215.3 MiB |

the last samples covered 191,592 steady requests on epoll and 191,586 on dispatch, followed by 28,776 mixed requests on each. all recorded responses matched. the run failed because the job reached the memory limit.

### response headers

a test reused one mutable string in two responses. changing the string for the second response also changed the first before the server sent it. `SKResponse` now copies header values when it creates the response. the public api and response format stayed the same.

### callback memory on linux

the leak checks found that copies of objective-c blocks kept objects alive under gnustep and `libobjc2`. serverkit now stores callbacks in variables with the correct block type before passing them on. the changes cover middleware, sessions, uploads, jobs, mcp, connections and websockets.

the tests also check that jobs, uploads and session requests release the objects they used.

### concurrent access

the thread sanitizer found races when checking whether a server was running, reporting worker readiness and stopping a listener from a connection callback. serverkit now synchronizes those operations. the test code also waits for callbacks, pool operations, upload snapshots and websocket counters before it checks them.

## short checks after the fixes

| check | result |
|---|---|
| ubuntu release build | 374 distinct objective-c tests, including 40 postgresql cases. all 596 runs passed, counting repeats on both transports. none were skipped. |
| http isolation | each transport returned 480 correct responses in the quick run and 8,000 more with 200 clients. |
| connections and shutdown | both transports passed the overload, timeout, disconnect, slow reader, recovery, mcp and error tests. each delivered all 200 pending responses during shutdown. the test replaced two workers ten times per transport while requests continued to succeed. |
| websockets | each transport passed 105 protocol tests. 97 clients checked 582 binary replies per transport. 48 clients disconnected early. |
| memory access and undefined behavior on ubuntu | the c checks, 82 objective-c cases and both quick network suites passed. the shutdown test used 16 clients. |
| leak checks on ubuntu | http and websocket checks passed on both transports with the single exception described below. |
| other linux arm64 tests | the debug and release builds each passed all 55 ctest checks that run without a database. |
| macos | dispatch passed all 39 checks without a database, both with and without the thread sanitizer. all 40 database tests passed separately without sanitizers. |

without the [suppression](../../../Tests/Reliability/lsan.supp), the linux http tests still reported one 16-byte allocation from a class iterator when gnustep loaded a bundle. the suppression matches only `class_table_internal_next`. it lists no app functions.

## paired endurance run

both transports ran from 08:39 to 16:39 utc. the test checked each server’s resident memory against a 155 MiB limit during the run and after idle. the table excludes earlier trial runs stopped for code changes or because the host was busy.

| transport | phase | verified | req/s | p50 ms | p95 ms | p99 ms | end rss MiB |
|---|---|---:|---:|---:|---:|---:|---:|
| epoll | steady | 191,733 | 106.5 | 5.4 | 15.0 | 18.2 | 34.2 |
| epoll | mixed | 383,357 | 106.5 | 4.6 | 13.4 | 17.2 | 42.5 |
| epoll | burst | 96,496 | 53.6 | 5.0 | 12.8 | 15.8 | 46.2 |
| epoll | churn | 191,509 | 106.4 | 9.0 | 18.5 | 21.6 | 46.9 |
| epoll | extended mixed | 2,109,991 | 106.6 | 4.9 | 12.7 | 15.8 | 64.4 |
| dispatch | steady | 191,733 | 106.5 | 5.7 | 15.0 | 18.2 | 35.4 |
| dispatch | mixed | 383,359 | 106.5 | 5.1 | 13.9 | 17.4 | 44.9 |
| dispatch | burst | 96,508 | 53.6 | 5.6 | 12.9 | 15.9 | 53.5 |
| dispatch | churn | 191,512 | 106.4 | 9.2 | 18.4 | 21.6 | 54.4 |
| dispatch | extended mixed | 2,109,977 | 106.6 | 5.5 | 12.9 | 15.9 | 71.4 |

| transport | responses checked | peak rss | rss after idle | open descriptors after idle | threads at start and after idle |
|---|---:|---:|---:|---:|---|
| epoll | 2,973,086 | 64.4 MiB | 64.0 MiB | 22 | 7 to 9 |
| dispatch | 2,973,089 | 71.4 MiB | 70.4 MiB | 12 | 2 to 5 |

both processes had one more open descriptor than at startup. the thread and descriptor counts were within the recovery limits. the idle period lasted seven seconds.

in the csv, elapsed time and cpu seconds accumulate for the life of the process. the request count starts over at each phase. a sample row gives the rate and latency for the previous interval. a phase row covers the whole phase, including the pauses between bursts.

the client rounded times up to 0.1 ms. p50, p95 and p99 show when 50%, 95% and 99% of responses had arrived. the final health check is outside the request totals.

## remaining memory growth

each server used about 3 MiB more memory per hour during the last 5½ hours. that rate applies to this workload. it may change with the number and type of jobs an app submits.

the [jobs test](../README.md#sustained-traffic) queued one background job per http request for two minutes. each transport used 12 clients. the vm ran this check after the eight-hour test. every response matched.

| linux arm64 host | transport | target req/s | responses checked | rss at 10 s | rss at 2 min |
|---|---|---:|---:|---:|---:|
| local | epoll | 720 | 76,887 | 28.6 MiB | 34.3 MiB |
| local | dispatch | 720 | 77,004 | 28.8 MiB | 35.0 MiB |
| vm | epoll | 180 | 20,580 | 28.5 MiB | 30.3 MiB |
| vm | dispatch | 180 | 20,580 | 28.5 MiB | 30.6 MiB |

both vm servers measured about 30.5 MiB after idle. the [job samples](jobs.csv) cover both hosts.

in separate local tests, memory also grew when an http handler sent work directly to gnustep’s `NSOperationQueue`. it changed little when the handler replied immediately or used a global dispatch queue. the queue alone showed little growth without http traffic.

the tests did not identify the cause. the next check is to compare which allocations survive after the queue empties. the job queue implementation stayed in place. the tests found no evidence that a request received another user’s data. the results cover the test app and the workloads described here.

we later [measured allocations on x86_64](../2026-12-21-x86_64/README.md) and tested a fix for the growth in the job queue.
