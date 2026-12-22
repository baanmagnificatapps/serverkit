# linux job queue memory · 21 december 2026

the [earlier arm64 test](../2026-12-21/README.md) measured about 3 MiB of rss growth per hour with one job per ten requests. we ran a separate test on x86_64 to find out which allocations increased with the job count.

the hetzner vm had four virtual cpus and 15 GiB of memory. it ran ubuntu 26.04 with the tests in a private ubuntu 24.04 container limited to 3.7 cpus and 11 GiB. the clients and servers ran in that container. some of the short memory checks overlapped other tests. the [eight-hour to-do test](#eight-hour-to-do-test) ran separately.

## what changed

the baseline used the 0.7.1 amd64 packages. the 0.7.2 candidate used the same packaged runtime and the source at `9805bef` with a change to how serverkit submits operations. the framework code at that commit matched 0.7.1.

valgrind massif showed allocations growing in gnustep’s `valueForKeyWithCaching` when an operation finished. the stack went through the notification for `isFinished`. an empty queue and a call to `malloc_trim(0)` left the extra memory in use.

on linux, serverkit now uses a private block operation that reads `isFinished` directly for that lookup. other keys still go through the superclass. the job queue and the optional operation queue executor use this operation. the default dispatch executor and the macos queues stayed the same.

## allocator readings

eight clients sent requests to a test route that returned the id from the url. a separate process ran each variant. the clients checked the returned ids and waited for the queues to drain between batches. the table shows the change in glibc `mallinfo2` in-use and memory-mapped bytes combined between 8,000 and 56,000 requests, before trimming. these counters include allocator overhead.

| route | 0.7.1 increase in bytes | candidate increase in bytes |
|---|---:|---:|
| direct reply | 45,040 | — |
| global dispatch queue | 51,872 | — |
| plain gnustep operation queue | 4,184,128 | — |
| serverkit job queue | 4,190,960 | 35,376 |
| serverkit operation queue executor | 4,178,576 | 40,352 |

see the [allocator samples](allocator.csv). the three control routes were measured only on the baseline.

## http regression test

the [test](../../../Tests/Reliability/queue_memory.py) sends 80,000 requests to the reliability server. each request submits a job. after 16,000 warm-up requests, the test allows less than 3 MiB of additional resident memory over 64,000 jobs. this threshold catches the observed growth while allowing for differences in allocator and thread use. use a linux release build without sanitizers.

```sh
python3 -B Tests/Reliability/queue_memory.py build/reliability/reliability-server epoll
python3 -B Tests/Reliability/queue_memory.py build/reliability/reliability-server dispatch
```

| increase in rss over 64,000 jobs | 0.7.1 | candidate |
|---|---:|---:|
| epoll | 4,504 KiB | 176 KiB |
| dispatch | 5,604 KiB | 332 KiB |

all four runs returned the expected responses. both baseline runs exceeded the limit. both candidate runs passed. see the [rss samples](queue-memory.csv). each row above compares one run per build. the test does not exclude smaller leaks or show how much memory other workloads use.

## eight-hour to-do test

from 19:37 utc on 21 december to 03:37 utc on 22 december, the candidate handled 3,456,946 complete workflows on epoll. all 41,503,033 responses matched the expected status and content, including three health checks. the app stayed up for the whole run. the clients found no cross-account data in the fields they checked.

![app rss rose from 31.18 to 42.03 MiB and stayed nearly flat for the final two hours. the busiest phase averaged 2,311.5 responses per second.](todo.svg)

### workload

24 python clients used separate accounts and persistent https connections to nginx. nginx forwarded requests over loopback to one serverkit process. that process used eight asynchronous postgresql connections for requests and up to four connections for reports. the clients, proxy, app and postgresql 16 shared the vm.

each workflow created a task, read it, marked it done and requested a background report. the job counted tasks and saved the result in a transaction. the client checked the counts, deleted the task and checked that the list was empty. it also checked that a different account could read neither the task nor the report. those two requests had to return `404`. a request without a token had to return `401`. each workflow included a public request and used at least 12 requests.

a 35-second trial without pacing completed 6,761 workflows on the candidate. the client used 193 workflows per second as its reference rate. this measures the whole setup. each client waited for a response before sending the next request in a workflow. if a client fell behind, it skipped scheduled starts. the client stopped on any unexpected response, timeout or disconnection.

| phase | minutes | target workflows/s | completed workflows | shortfall | responses | responses/s | end rss MiB |
|---|---:|---:|---:|---:|---:|---:|---:|
| warm-up | 30 | 58 | 104,400 | 0 | 1,253,371 | 696.3 | 34.77 |
| 50% | 120 | 96 | 691,200 | 0 | 8,300,560 | 1,152.9 | 38.18 |
| 75% | 120 | 145 | 1,043,979 | 21 | 12,532,852 | 1,740.7 | 39.23 |
| 90% | 60 | 174 | 626,344 | 56 | 7,519,718 | 2,088.8 | 40.20 |
| overload | 30 | 232 | 346,645 | 70,955 | 4,160,791 | 2,311.5 | 42.02 |
| 60% | 90 | 116 | 626,378 | 22 | 7,519,648 | 1,392.5 | 42.03 |
| recovery | 30 | 10 | 18,000 | 0 | 216,090 | 120.1 | 42.03 |

the table excludes the three health checks. shortfall equals target rate times scheduled seconds minus completed workflows. during overload the clients completed 83% of the target. the clients did not send requests for skipped workflows. the [original readings](todo.csv) recorded 71,046 skipped starts across all phases. the shortfall was 71,054. the client used floating-point start times and could miss starts at phase boundaries. the client now counts integer time slots. we verified that change separately at 10, 145 and 232 workflows per second.

### memory and recovery

the app started at 31.18 MiB of resident memory. it reached 42.02 MiB by the end of overload. during the final two hours it completed another 644,378 jobs and rss rose by 16 KiB. the sample peak was 42.03 MiB. the first ten seconds after overload had a p99 response time of 4 ms, down from 31 ms in the last overload interval.

after five minutes idle, rss was 41.26 MiB. the thread count fell from 52 to 6. open file descriptors fell from a peak of 64 to 32. postgresql still had 12 idle connections from the app. both recovery health checks passed. the server drained its job queue, closed the pools and exited with status zero.

the csv records cumulative counts and app resource use at roughly ten-second intervals. latency percentiles cover only the interval since the previous reading. times include the proxy and client. the final row includes the last health check. the test used one candidate build on one host. it did not repeat the eight-hour workload on the original release. websockets, mcp, uploads and network faults were outside this workload.

the sha-256 of the tested app was `f16cfff99bc6936134743d39b684aadbeebc240a08c2ceb1b17e4f796125c707`. the original client script had sha-256 `d27dcefa9f97490f3f42564d5180264e2a3045189e71de1ffd3a39dc450f5dbd`.

## other checks

the full suite passed 596 test executions, including repeats and postgresql, before the extra executor test was added. the job, executor and isolation suites passed again with the new test. address and undefined behavior checks passed. leak checks passed with the [existing exception](../../../Tests/Reliability/lsan.supp) for one 16-byte runtime allocation per http process.

the linux thread sanitizer passed the four c checks, including the epoll core. the objective-c checks did not pass. the sanitizer reported a lock order inversion in libobjc2 during startup, including in the runtime probe that does not link serverkit. with deadlock detection disabled for diagnosis, the instrumented tests also reported races involving the runtime and dispatch. the runtime libraries were not built with the thread sanitizer. these reports still need investigation.
