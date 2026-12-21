"""Combine completed endurance runs into a trace and a Markdown table."""
import argparse
import csv
import json
from pathlib import Path

from fixture import check
from soak import PROFILES

FIELDS = ("transport", "event", "elapsed", "phase", "number", "requests", "rps", "p50_ms",
          "p95_ms", "p99_ms", "rss_kib", "threads", "fds", "cpu_s")


def read_run(path):
    rows = [json.loads(line) for line in path.read_text().splitlines()]
    check(rows and rows[0]["event"] == "start" and rows[0]["profile"] == "endurance",
          f"{path} is not an endurance test")
    check([r["event"] for r in rows[-2:]] == ["recovered", "passed"], f"{path} did not complete")
    phases = [row for row in rows if row["event"] == "phase"]
    plan = PROFILES["endurance"]
    check(len(phases) == len(plan), "Missing phases")
    for index, (name, seconds) in enumerate(plan):
        row = phases[index]
        check(row["number"] == index and row["phase"] == name and row["seconds"] >= seconds,
              f"Shortened or missing phase {index}")
        check(row["requests"] > 0 and row["p50_ms"] <= row["p95_ms"] <= row["p99_ms"],
              "Invalid measurements")
    check(sum(p["requests"] for p in phases) == rows[-1]["checked"], "Response totals disagree")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Directory with epoll.jsonl and dispatch.jsonl")
    parser.add_argument("csv", type=Path)
    args = parser.parse_args()
    runs = {}
    for mode in ("epoll", "dispatch"):
        rows = read_run(args.directory / (mode + ".jsonl"))
        check(rows[0]["transport"] == mode, "Transport mismatch")
        runs[mode] = rows
    check(len({(r[0]["clients"], r[0]["rate"]) for r in runs.values()}) == 1, "Client settings differ")
    with args.csv.open("w", newline="") as file:
        writer = csv.DictWriter(file, FIELDS, extrasaction="ignore", lineterminator="\n")
        writer.writeheader()
        print("| Transport | Phase | Verified | Req/s | p50 ms | p95 ms | p99 ms | End RSS MiB |")
        print("|---|---|---:|---:|---:|---:|---:|---:|")
        for mode, rows in runs.items():
            for row in rows[:-1]:
                writer.writerow(dict(row, transport=mode))
                if row["event"] == "phase":
                    phase = row["phase"] if row["number"] < 4 else "extended mixed"
                    print(f'| {mode} | {phase} | {row["requests"]:,} | {row["rps"]:.1f} | '
                          f'{row["p50_ms"]} | {row["p95_ms"]} | {row["p99_ms"]} | {row["rss_kib"]/1024:.1f} |')
    print()
    for mode, rows in runs.items():
        peak = max(row["rss_kib"] for row in rows[:-1])
        final = rows[-2]
        print(f'{mode} verified {rows[-1]["checked"]:,} responses. Peak sampled RSS was {peak/1024:.1f} MiB. '
              f'After idle, RSS was {final["rss_kib"]/1024:.1f} MiB with {final["fds"]} descriptors '
              f'and {final["threads"]} threads.')


if __name__ == "__main__":
    main()
