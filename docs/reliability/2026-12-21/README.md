# ServerKit reliability run · 21 December 2026

[Reproduction guide](../README.md) · [Baseline trace](baseline.csv) · [Eight-hour trace](samples.csv)

**Both transports passed eight hours on the updated build.** The clients verified 5,946,175 responses without a mismatch, crash or unexpected disconnect. Both servers answered a new request after the idle period and shut down cleanly. Memory still grew during the final mixed phase.

The baseline hit the test job’s **448 MiB memory limit** about 35 minutes into an eight-hour run. Both transports showed the same growth pattern. At 34 minutes 30 seconds the updated build used 38.6 MiB on epoll and 39.9 MiB on dispatch, down about 82% from the same checkpoint on the baseline.

![Baseline epoll reached 216 MiB in under 35 minutes. On the updated build, epoll and dispatch reached 64.4 and 71.4 MiB over eight hours.](memory.svg)

The charts use different time and memory scales. The first compares epoll builds at the same elapsed time. The second follows both updated servers for the entire run.

## Builds and environment

The baseline used ServerKit [v0.7.0](https://github.com/baanmagnificatapps/serverkit/tree/7dfafbebc44ad85b1b40cfe9e7f509172ba9dbe3) with the test fixture. The rerun used the same revision plus the **unreleased hardening changes** accompanying this report.

- Ubuntu 24.04 ARM64 VM with five vCPUs and 2.8 GiB RAM. The server and Python clients shared the host with other services. Only loopback test processes received traffic.
- Release and sanitizer binaries built with Clang 18.1.3 on Ubuntu ARM64, using the private ServerKit runtime. Release fixture SHA-256 was `fce5318d75a729782f8822989295014166e46222663a672e8e8e9cbdc099e8ab`. Sanitized fixture SHA-256 was `b9ceb13886052fe733c494e5906dc24e5738058a43157907a46e561fabb32dd4`.
- Short VM checks shared a quota of one CPU and 512 MiB. The paired endurance run shared 90% of one CPU and 448 MiB across **both servers and both drivers**, with low scheduling priority and no swap for the job. A host-pressure guard stopped the job if available memory fell below 950,000 KiB or CPU or memory pressure rose above its limits.
- Each server used 12 synthetic clients targeting 110 requests/s while active. The driver checked response contents and connection behavior. The workload deliberately limited demand. These rates and latencies cannot establish maximum throughput.
- PostgreSQL integration used a disposable PostgreSQL 16 cluster on a separate loopback port. The endurance workload itself did not connect to a database.

## What failed and what changed

| Baseline RSS | Startup | After 30 min steady | After another 4 min 30 s mixed |
|---|---:|---:|---:|
| epoll | 26.4 MiB | 63.9 MiB | 215.6 MiB |
| dispatch | 26.0 MiB | 63.6 MiB | 215.3 MiB |

The last complete samples contain 191,592 steady requests on epoll and 191,586 on dispatch, then 28,776 mixed requests each. No response mismatch was recorded before the memory limit stopped the job. This is an incomplete, failed run. The baseline trace ends at the last available sample.

- **Header ownership.** A regression test reused one mutable string for two responses. Changing it for the second response changed the first before serialization. `SKResponse` now copies header values at construction. The public API and wire format are unchanged.
- **Callback lifetime on Linux.** LeakSanitizer identified retained objects from block copies on the GNUstep/libobjc2 path. ServerKit now takes typed ownership of callbacks before handing them off across middleware, sessions, streamed uploads, jobs, MCP, connection management and WebSockets. Tests also check weak references after jobs, uploads and session requests complete.
- **Concurrency.** ThreadSanitizer exposed races around reading running state, process readiness and stopping a listener from a connection callback. The changes synchronize those transitions. Separate fixes synchronize test expectations, connection-pool completion, streaming snapshots and WebSocket accounting.

## Short checks after the fixes

| Check | Result |
|---|---|
| Ubuntu VM, release | All 374 distinct Objective-C tests discovered. 596 executions including transport repeats, zero skips and zero failures. Includes 40 PostgreSQL cases. |
| HTTP isolation on the VM | 480 mixed responses in the quick run and another 8,000 with 200 clients on **each** transport. All verified. |
| Connections and shutdown | Both transports passed the overload, timeout, disconnect, slow-reader, recovery, MCP and error checks. Each delivered all 200 pending responses during graceful shutdown. Two workers survived ten rolling replacements per transport with successful requests during replacement. |
| WebSockets | Each transport passed 105 conformance cases and verified 582 binary echoes across 97 clients, including 48 early disconnects. |
| Ubuntu VM, ASan and UBSan | C core probes, 82 Objective-C cases and both quick network suites passed. The sanitizer run used 16 clients for the shutdown check. |
| Ubuntu VM, LeakSanitizer | The quick HTTP and WebSocket workloads passed on both transports with the single runtime suppression described below. |
| Additional Linux ARM64 runs | Debug and release builds each passed 55 of 55 non-database CTest checks. |
| Additional macOS runs | Dispatch passed 39 of 39 non-database CTest checks both normally and under ThreadSanitizer. All 40 database tests passed separately without instrumentation. |

Unsuppressed Linux HTTP probes after the fixes still reported one 16-byte class iterator from GNUstep bundle initialization. The [suppression](../../../Tests/Reliability/lsan.supp) matches `class_table_internal_next`. No application frames are listed in that file. Sanitizer coverage is limited to the workloads and runtimes exercised.

## Paired endurance run

Both transports ran from 08:39 to 16:39 UTC. The job checks server RSS against 155 MiB per process during sampling and recovery. Separate development rehearsals were stopped for code changes and by the host-pressure guard while other tests ran. Those samples are excluded.

| Transport | Phase | Verified | Req/s | p50 ms | p95 ms | p99 ms | End RSS MiB |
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

epoll verified 2,973,086 responses. Peak sampled RSS was 64.4 MiB. After idle, RSS was 64.0 MiB with 22 descriptors and 9 threads.

dispatch verified 2,973,089 responses. Peak sampled RSS was 71.4 MiB. After idle, RSS was 70.4 MiB with 12 descriptors and 5 threads.

Each process had one more open descriptor after recovery than at startup. Thread counts went from 7 to 9 for epoll and from 2 to 5 for dispatch. Both were within the recovery thresholds. The seven-second idle interval measures short-term recovery only.

In the CSV, elapsed time and CPU seconds are cumulative per process. Request counts reset at each phase. Sample latency percentiles and rates cover the previous interval. Phase rows summarize that entire phase, including the idle halves of the burst cycle. Percentiles use client-side elapsed time rounded up to 0.1 ms. Counts exclude the final health check.

## Remaining memory growth

During the last 5½ hours, RSS grew by about 17 MiB per server, roughly 3 MiB per hour at this load. That trend warrants follow-up for services that submit many jobs. The growth rate depends on the workload and is unsafe to extrapolate to a different deployment.

A separate local Linux ARM64 test used the [jobs profile](../README.md#sustained-traffic) with 12 clients targeting 720 requests/s. Each HTTP handler submitted one job. All 76,887 epoll responses and 77,004 dispatch responses were correct. Between the 10-second sample and the two-minute mark, RSS increased from 28.6 to 34.3 MiB on epoll and from 28.8 to 35.0 MiB on dispatch.

The VM repeated the two-minute job test at a target of 180 requests/s per transport after the endurance run. Both transports verified 20,580 responses each. RSS rose from 28.5 MiB at 10 seconds to 30.3 MiB on epoll and 30.6 MiB on dispatch at two minutes. Both measured about 30.5 MiB after idle. The [job-only trace](jobs.csv) includes both hosts.

In additional local diagnostic builds, submitting work from an HTTP handler directly to GNUstep’s `NSOperationQueue` reproduced the growth. Immediate responses and a global dispatch queue showed little growth in the same test. Standalone queue tests without HTTP also stayed nearly flat. This narrows the investigation to the interaction between HTTP handling and job submission. It does not establish the cause or show that one request can read another request’s data.

The next step is to profile allocations retained across job submissions and compare them after draining the queue. The existing queue backend remains in place. These results cover the synthetic scenarios described here and do not establish security properties for every application, reverse proxy or workload.
