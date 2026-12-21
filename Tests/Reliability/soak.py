"""Bounded, rate-limited correctness and resource checks for the loopback test app."""
import argparse
import collections
import concurrent.futures
import json
import math
import os
from pathlib import Path
import secrets
import sys
import threading
import time

from fixture import check, connection, exchange, request, server

# The endurance profile keeps the same process alive across all five phases.
PROFILES = {"quick": [("mixed", 0)], "jobs": [("jobs", 120)],
            "steady": [("steady", 1800)], "mixed": [("mixed", 3600)],
            "burst": [("burst", 1800)], "churn": [("churn", 1800)]}
PROFILES["endurance"] = sum((PROFILES[p] for p in ("steady", "mixed", "burst", "churn")), [])
PROFILES["endurance"].append(("mixed", 19800))


def resources(process):
    check(process.poll() is None, "Server died")
    if not sys.platform.startswith("linux"):
        return {}
    proc = Path(f"/proc/{process.pid}")
    status = dict(line.split(":", 1) for line in (proc / "status").read_text().splitlines())
    fields = (proc / "stat").read_text().rsplit(")", 1)[1].split()
    return dict(rss_kib=int(status["VmRSS"].split()[0]), threads=int(status["Threads"]),
                fds=len(list((proc / "fd").iterdir())),
                cpu_s=round((int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK"), 3))


def percentile(histogram, p):
    remaining = math.ceil(sum(histogram.values()) * p)
    for bucket in sorted(histogram):
        remaining -= histogram[bucket]
        if remaining <= 0:
            return bucket / 10
    return None


def run(args, output):
    start = time.monotonic()
    def emit(**fields):
        print(json.dumps(dict(elapsed=round(time.monotonic() - start, 3), **fields)), file=output, flush=True)

    total = 0
    with server(args.binary, args.transport) as (port, process, _):
        initial = resources(process)
        emit(event="start", profile=args.profile, transport=args.transport, clients=args.clients,
             rate=args.rate, **initial)
        for phase_id, (phase, duration) in enumerate(PROFILES[args.profile]):
            duration = args.seconds or duration
            stop = threading.Event()
            lock = threading.Lock()
            hist = collections.Counter()
            window = collections.Counter()
            last = time.monotonic()
            counts = [0] * args.clients
            begin = time.monotonic()
            deadline = begin + duration

            def client_loop(i):
                client = connection(port)
                nonce = secrets.token_hex(12)
                session = None
                try:
                    while not stop.is_set():
                        index = counts[i]
                        now = time.monotonic()
                        if (duration and now >= deadline) or (not duration and index >= 40):
                            return
                        if phase == "burst" and (now - begin) % 10 >= 5:
                            client.close()
                            stop.wait(.05)
                            continue
                        session = request(client, f"{nonce}-{index}", index, phase, session)
                        latency = time.monotonic() - now
                        with lock:
                            counts[i] += 1
                            bucket = math.ceil(latency * 10000)
                            hist[bucket] += 1
                            window[bucket] += 1
                        # Retire before reaching the configured 100 request cap.
                        if counts[i] % 90 == 0:
                            client.close()
                        if args.rate:
                            stop.wait(max(0, args.clients / args.rate - latency))
                except BaseException:
                    stop.set()
                    raise
                finally:
                    client.close()

            with concurrent.futures.ThreadPoolExecutor(max_workers=args.clients) as pool:
                futures = [pool.submit(client_loop, i) for i in range(args.clients)]
                try:
                    while True:
                        pending = concurrent.futures.wait(futures, timeout=args.interval,
                                                           return_when=concurrent.futures.FIRST_EXCEPTION)
                        for f in pending.done:
                            f.result()
                        if not pending.not_done:
                            break
                        with lock:
                            recent = window.copy()
                            window.clear()
                            checked = sum(counts)
                        now = time.monotonic()
                        current = resources(process)
                        emit(event="sample", phase=phase, number=phase_id, requests=checked,
                             rps=round(sum(recent.values()) / (now - last), 2),
                             p50_ms=percentile(recent, .5), p95_ms=percentile(recent, .95),
                             p99_ms=percentile(recent, .99), **current)
                        if current and args.max_rss_mib:
                            check(current["rss_kib"] < args.max_rss_mib * 1024, "Server RSS budget exceeded")
                        last = now
                finally:
                    stop.set()
            elapsed = time.monotonic() - begin
            check(min(counts) > 0 and sum(hist.values()) == sum(counts), "Inactive client or missed checks")
            total += sum(counts)
            emit(event="phase", phase=phase, number=phase_id, seconds=round(elapsed, 3),
                 requests=sum(counts), rps=round(sum(counts) / elapsed, 2),
                 p50_ms=percentile(hist, .5), p95_ms=percentile(hist, .95),
                 p99_ms=percentile(hist, .99), **resources(process))
        if args.profile != "quick":
            time.sleep(7)
        client = connection(port)
        try:
            exchange(client, "GET", "/", b"Hello, World!")
        finally:
            client.close()
        time.sleep(.1)
        recovered = resources(process)
        emit(event="recovered", **recovered)
        if recovered and args.profile != "quick":
            check(recovered["fds"] <= initial["fds"] + 8, "Descriptors did not recover")
            check(recovered["threads"] <= initial["threads"] + 32, "Thread count did not recover")
            if args.max_rss_mib:
                check(recovered["rss_kib"] < args.max_rss_mib * 1024, "Server RSS budget exceeded")
    emit(event="passed", checked=total)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("transport", choices=["dispatch", "epoll"])
    parser.add_argument("--profile", choices=PROFILES, default="quick")
    parser.add_argument("--clients", type=int, default=12)
    parser.add_argument("--rate", type=int, default=0, help="Approximate total requests/s while active")
    parser.add_argument("--seconds", type=int, help="Override duration of each phase for a rehearsal")
    parser.add_argument("--max-rss-mib", type=int, help="Linux only, fail if RSS exceeds this limit")
    parser.add_argument("--interval", type=int, default=30)
    args = parser.parse_args()
    if not (1 <= args.clients <= 200 and args.interval > 0 and args.rate >= 0
            and (args.max_rss_mib is None or (sys.platform.startswith("linux") and args.max_rss_mib > 0))
            and (args.seconds is None or args.seconds > 0)):
        parser.error("Invalid client count, interval, rate or duration")
    run(args, sys.stdout)
