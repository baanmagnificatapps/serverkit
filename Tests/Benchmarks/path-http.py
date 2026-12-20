"""Run the matched loopback comparison. Supply two ServerKit builds and optionally Vapor."""
import argparse
import csv
import http.client
import itertools
import json
import os
import re
import socket
import subprocess
import sys
import time

ROUTES = {
    "/": b"Hello, World!",
    "/json": {"message": "Hello, World!"},
    "/fixed/bench": {"hello": "bench"},
    "/hello/bench": {"hello": "bench"},
}


def verify(port, path):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        connection.request("GET", path)
        response = connection.getresponse()
        body = response.read()
        if path != "/":
            body = json.loads(body)
        if response.status != 200 or body != ROUTES[path]:
            raise RuntimeError((path, response.status, body))
    finally:
        connection.close()


def load(port, path, connections, seconds):
    args = ["wrk", "-t4", f"-c{connections}", f"-d{seconds}s", "--latency",
            f"http://127.0.0.1:{port}{path}"]
    raw = subprocess.check_output(args, timeout=seconds + 15, text=True)
    rate = re.search(r"Requests/sec:\s+([\d.]+)", raw)
    latency = re.search(r"99%\s+([\d.]+)(us|ms|s)", raw)
    if not rate or not latency or not float(rate[1]):
        raise RuntimeError(raw)
    p99 = float(latency[1]) * {"us": 0.001, "ms": 1, "s": 1000}[latency[2]]
    http = re.search(r"Non-2xx or 3xx responses: (\d+)", raw)
    errors = re.search(r"Socket errors: (.*)", raw)
    sockets = sum(map(int, re.findall(r"\d+", errors[1]))) if errors else 0
    return rate[1], round(p99, 4), int(http[1]) if http else 0, sockets


def sample(name, binary, path, connections):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    env = dict(os.environ, BENCH_PORT=str(port))
    command = [binary]
    if name == "vapor":
        command.extend(["serve", "--env", "production", "--log", "error"])
        if "VAPOR_LIBRARY_PATH" in env:
            env["LD_LIBRARY_PATH"] = env["VAPOR_LIBRARY_PATH"]
    server = subprocess.Popen(command, env=env, stdout=sys.stderr)
    try:
        for _ in range(200):
            if server.poll() is not None:
                raise RuntimeError(f"{name} exited with {server.returncode}")
            try:
                verify(port, path)
                break
            except ConnectionRefusedError:
                time.sleep(0.05)
        else:
            raise TimeoutError(name)
        warm = load(port, path, connections, 2)
        if any(warm[2:]):
            raise RuntimeError(f"{name} warmup failed {warm}")
        result = load(port, path, connections, 10)
        verify(port, path)
        return result
    finally:
        server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original")
    parser.add_argument("optimized")
    parser.add_argument("vapor", nargs="?")
    parser.add_argument("--serverkit-only", action="store_true",
                        help="Compare just the two ServerKit builds on all four routes")
    parser.add_argument("--confirm", action="store_true",
                        help="Run four extra paired /hello/bench rounds on ServerKit only")
    options = vars(parser.parse_args())
    confirm = options.pop("confirm")
    serverkit_only = options.pop("serverkit_only")
    if serverkit_only == bool(options["vapor"]):
        parser.error("supply either a Vapor binary or --serverkit-only")
    builds = [(key, value) for key, value in options.items() if value]
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["round", "build", "path", "connections", "req_s", "p99_ms", "http_errors", "socket_errors"])
    rounds = range(3, 7) if confirm else (1, 2)
    routes = ["/hello/bench"] if confirm else ROUTES
    for round_number in rounds:
        for i, (path, connections) in enumerate(itertools.product(routes, (50, 200))):
            if confirm or serverkit_only:
                order = builds[:2]
                if (round_number - 3 + i) % 2:
                    order.reverse()
            else:
                shift = i % len(builds)
                order = builds[shift:] + builds[:shift]
                if round_number == 2:
                    order.reverse()
            for name, binary in order:
                result = sample(name, binary, path, connections)
                writer.writerow([round_number, name, path, connections, *result])
                sys.stdout.flush()


if __name__ == "__main__":
    main()
