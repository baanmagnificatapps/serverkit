"""Exercise application limits and verify recovery using only a child on loopback."""
import concurrent.futures
import contextlib
import http.client
import json
import socket
import sys
import time

from fixture import HOST, check, connection, exchange, server, snapshot


def until(predicate, message, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(.01)
    raise AssertionError(message)


def healthy(port):
    with contextlib.closing(connection(port)) as client:
        exchange(client, "GET", "/", b"Hello, World!")


def mcp(client, identity, request_id):
    args = {"jsonrpc": "2.0", "id": request_id, "method": "tools/call",
            "params": {"name": "principal", "arguments": {}}}
    headers = {"Host": "next.test", "Accept": "application/json, text/event-stream",
               "Content-Type": "application/json"}
    if identity:
        headers["Authorization"] = "Bearer " + identity
    client.request("POST", "/mcp", json.dumps(args), headers)
    response = client.getresponse()
    check(response.status == 200 and response.getheader("Cache-Control") == "no-store"
          and not response.getheader("Set-Cookie"), "Incorrect MCP response headers")
    check(json.loads(response.read()) == {
        "jsonrpc": "2.0", "id": request_id,
        "result": {"isError": False, "content": [{"type": "text", "text": identity or "anonymous"}]}
    }, "MCP context crossed requests")


def identities(port, i):
    with contextlib.closing(connection(port)) as client:
        for n in range(4):
            user = f"user-{i}-{n}"
            snapshot(client, user, True, 16000)
            exchange(client, "GET", "/error", b"Internal Server Error", status=500)
            exchange(client, "POST", "/private/" + user, b"Bad Request", body=b"{", status=400,
                     headers={"Content-Type": "application/json"})
            snapshot(client, "anonymous", False)
            mcp(client, user, user)
            mcp(client, None, user + "-next")
            check(client.sock is not None, "MCP closed connection")


def deadlines(port):
    for wire, status in [
        (b"GET / HTTP/1.1\r\nHost: next.test\r\n", 408),
        (b"POST /private/a HTTP/1.1\r\nHost: next.test\r\nContent-Length: 5\r\n\r\na", 408),
        (b"POST /private/a HTTP/1.1\r\nHost: next.test\r\nContent-Length: 65537\r\n\r\n", 413),
    ]:
        with socket.create_connection((HOST, port), timeout=6) as sock:
            sock.sendall(wire)
            response = http.client.HTTPResponse(sock)
            response.begin()
            check(response.status == status, f"Expected {status}, got {response.status}")
            response.read()
            check(response.will_close, "Rejected partial body should not be reused")
        healthy(port)
    with contextlib.closing(connection(port)) as client:
        exchange(client, "GET", "/wait/timeout", b"Gateway Timeout", status=504, close=True)
    # The delayed handler will finish while a different connection is in use.
    with contextlib.closing(connection(port)) as client:
        for n in range(12):
            snapshot(client, f"new-{n}", False)
            time.sleep(.05)


def overload(port):
    with contextlib.ExitStack() as stack:
        clients = [stack.enter_context(contextlib.closing(connection(port))) for _ in range(8)]
        for client in clients:
            exchange(client, "GET", "/", b"Hello, World!")
        # The ninth connection is refused at admission, before it can send a request.
        with socket.create_connection((HOST, port), timeout=5) as sock:
            response = http.client.HTTPResponse(sock)
            response.begin()
            check(response.status == 503 and response.read() == b"Service Unavailable", "Overload not signaled")
        for client in clients:
            exchange(client, "GET", "/", b"Hello, World!")
    time.sleep(.1)
    healthy(port)


def interrupted(port, events):
    for i in range(8):
        admitted = events().count("admitted\n")
        with contextlib.closing(connection(port)) as client:
            client.request("GET", f"/wait/discard-{i}")
            until(lambda: events().count("admitted\n") > admitted, "Handler never started")
        with contextlib.closing(connection(port)) as client:
            snapshot(client, f"after-{i}", False)
    # Verify recovery after the delayed handlers have had time to complete.
    time.sleep(.3)
    healthy(port)


def slow_reader(port):
    # Stop reading after the header. A slow reader must not block unrelated requests.
    with socket.socket() as slow:
        slow.settimeout(6)
        slow.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        slow.connect((HOST, port))
        slow.sendall(b"GET /large HTTP/1.1\r\nHost: next.test\r\n\r\n")
        response = http.client.HTTPResponse(slow)
        response.begin()
        check(response.status == 200 and response.length == 4194304, "Large response not admitted")
        healthy(port)
        time.sleep(2.3)
        response.close()
    healthy(port)


def drain(port, process, events, count):
    with contextlib.ExitStack() as stack:
        clients = [stack.enter_context(contextlib.closing(connection(port))) for _ in range(count)]
        for i, client in enumerate(clients):
            client.request("GET", f"/wait/{i}")
        until(lambda: events().count("admitted\n") >= count, "Pending handlers not admitted")
        process.terminate()
        for i, client in enumerate(clients):
            response = client.getresponse()
            check(response.status == 200 and response.read() == str(i).encode(), "Shutdown lost a response")
        check(process.wait(timeout=15) == 0, "Shutdown failed")


def main(binary, transport, clients=16):
    with server(binary, transport, limits=True) as (port, _, _):
        overload(port)
        deadlines(port)
        slow_reader(port)
    # A TCP half-close can leave all eight handlers pending for 250 ms.
    # Leave room for the follow-up requests even on a fast loopback link.
    with server(binary, transport) as (port, _, events):
        interrupted(port, events)
    print("PASS connection cap, partial requests, body limit, late completion, disconnects, slow reader and recovery")
    with server(binary, transport) as (port, process, events):
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda i: identities(port, i), range(16)))
        healthy(port)
        drain(port, process, events, clients)
    print(f"PASS identity changes, exception redaction, malformed JSON, MCP and graceful drain ({clients} clients)")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 16)
