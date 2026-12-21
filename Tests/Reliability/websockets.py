"""Interleave connected clients with peers that abandon pending WebSocket echoes."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import runpy
import subprocess
import sys

from fixture import check, HOST

Client = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Fixtures" / "websocket-conformance.py"))["Client"]


def exercise(index):
    client = Client(port)
    try:
        payload = os.urandom(32) + index.to_bytes(4, "big")
        for sequence in range(6):
            message = payload + bytes([sequence])
            client.send(2, message)
            check(client.recv() == (True, 2, message), "WebSocket echo crossed connections")
        if index % 2:
            client.send(2, payload * 128)
        else:
            client.close()
    finally:
        client.finish()


if __name__ == "__main__":
    env = dict(os.environ, SERVERKIT_HTTP_TRANSPORT=sys.argv[2])
    with subprocess.Popen([sys.argv[1], "0", HOST], stdout=subprocess.PIPE, env=env) as app:
        try:
            port = int(app.stdout.readline())
            with ThreadPoolExecutor(max_workers=12) as pool:
                list(pool.map(exercise, range(96)))
            exercise(96)
        finally:
            app.terminate()
            app.wait(timeout=10)
        check(app.returncode == 0, "WebSocket server shutdown failed")
    print("PASS 97 WebSocket clients, 582 verified echoes, 48 early disconnects")
