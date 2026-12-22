"""Linux release-build regression check for per-operation growth on the HTTP job path."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
import sys
import time

from fixture import check, connection, request, server
from soak import resources


def run(binary, transport):
    workers, batch = 8, 1000
    with server(binary, transport) as (port, process, _), ThreadPoolExecutor(workers) as clients:
        def send(index):
            with closing(connection(port)) as client:
                for n in range(batch):
                    request(client, f"{index:04d}-{n:04d}", n, "jobs", None)
                    if (n + 1) % 90 == 0:
                        client.close()

        samples = []
        for step in range(10):
            list(clients.map(send, range(step * workers, (step + 1) * workers)))
            time.sleep(.2)
            current = resources(process)
            samples.append(current["rss_kib"])
            print(json.dumps(dict(transport=transport, verified=(step + 1) * workers * batch,
                                  **current)), flush=True)
        # Allow for allocator variation after 16k warm-up requests. The affected
        # runtime retains roughly 5 MiB across the next 64k jobs on x86_64.
        growth = samples[-1] - samples[1]
        check(growth < 3072, f"RSS grew {growth} KiB across 64,000 jobs")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("transport", choices=["epoll", "dispatch"])
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("requires Linux /proc")
    run(args.binary, args.transport)
