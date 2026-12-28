"""Verify incremental delivery using a second connection as a release gate."""
import contextlib
import http.client
import socket
import sys
import time

from fixture import HOST, check, connection, exchange, server


def advance(port, expected):
    with contextlib.closing(connection(port)) as other:
        for _ in range(100):
            other.request("GET", "/advance")
            if other.getresponse().read() == expected:
                return
            time.sleep(.01)
        raise AssertionError(f"Did not observe {expected}")


with server(*sys.argv[1:], limits=True) as (port, _, _):
    with contextlib.closing(connection(port)) as client:
        client.request("GET", "/events/normal")
        response = client.getresponse()
        check(response.chunked and response.getheader("Content-Length") is None, "Invalid framing")
        check(response.getheader("Content-Type").startswith("text/event-stream"), "Wrong MIME type")
        check("events=yes" in response.getheader("Set-Cookie"), "Cookie lost")
        first = b"id: 1\nevent: step\ndata: a\ndata: b\ndata: c\n\n"
        check(response.read(len(first)) == first, "Expected first event before releasing second")
        advance(port, b"sent")
        check(response.read() == b"data: end\n\n", "Missing second event")
        advance(port, b"finished")
        check(client.sock is not None, "Stream closed reusable connection")
        exchange(client, "GET", "/", b"Hello, World!")

    for mode in ("stall", "large"):
        with contextlib.closing(connection(port)) as client:
            client.request("GET", "/events/" + mode)
            response = client.getresponse()
            check(response.chunked, "Expected stream headers")
            try:
                response.read()
            except http.client.IncompleteRead:
                pass
            else:
                raise AssertionError("An aborted stream advertised success")
            advance(port, b"aborted")

    with socket.create_connection((HOST, port), timeout=5) as sock:
        sock.sendall(b"GET /events/normal HTTP/1.0\r\nHost: next.test\r\n\r\n")
        response = http.client.HTTPResponse(sock)
        response.begin()
        check(response.status == 505 and not response.chunked, "HTTP/1.0 cannot use chunked encoding")
