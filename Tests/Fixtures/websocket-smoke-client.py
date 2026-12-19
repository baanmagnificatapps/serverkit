#!/usr/bin/env python3
"""Small RFC 6455 client used by the ServerKit transport smoke test."""

import base64
import hashlib
import os
import socket
import struct
import sys
import signal


WEBSOCKET_GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def receive_exact(sock, length):
    data = b""
    while len(data) < length:
        chunk = sock.recv(length - len(data))
        if not chunk:
            raise RuntimeError("connection closed early")
        data += chunk
    return data


def connect(port, path="/socket", trailing=b""):
    sock = socket.create_connection(("127.0.0.1", port), timeout=3)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    request = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: 127.0.0.1:{port}\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n"
    ).encode("ascii")
    sock.sendall(request + trailing)
    response = b""
    while b"\r\n\r\n" not in response:
        chunk = sock.recv(4096)
        if not chunk:
            break
        response += chunk
    return sock, key, response


def assert_upgrade(port):
    sock, key, response = connect(port)
    if not response.startswith(b"HTTP/1.1 101"):
        raise RuntimeError(response.decode("latin-1"))
    expected = base64.b64encode(hashlib.sha1(key.encode("ascii") + WEBSOCKET_GUID).digest())
    headers = {
        name.strip().lower(): value.strip()
        for name, value in (
            line.split(b":", 1)
            for line in response.split(b"\r\n")[1:]
            if b":" in line
        )
    }
    if headers.get(b"sec-websocket-accept") != expected:
        raise RuntimeError("invalid Sec-WebSocket-Accept")
    return sock


def frame_bytes(opcode, payload, *, final=True, masked=True):
    first = (0x80 if final else 0) | opcode
    length = len(payload)
    second = 0x80 if masked else 0
    if length < 126:
        header = bytes((first, second | length))
    elif length <= 0xFFFF:
        header = bytes((first, second | 126)) + struct.pack("!H", length)
    else:
        header = bytes((first, second | 127)) + struct.pack("!Q", length)
    if not masked:
        return header + payload
    mask = os.urandom(4)
    body = bytes(value ^ mask[index % 4] for index, value in enumerate(payload))
    return header + mask + body


def send_frame(sock, opcode, payload, *, final=True, masked=True):
    sock.sendall(frame_bytes(opcode, payload, final=final, masked=masked))


def receive_frame(sock):
    first, second = receive_exact(sock, 2)
    length = second & 0x7F
    if length == 126:
        length = struct.unpack("!H", receive_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", receive_exact(sock, 8))[0]
    if second & 0x80:
        mask = receive_exact(sock, 4)
        payload = bytes(
            value ^ mask[index % 4]
            for index, value in enumerate(receive_exact(sock, length))
        )
    else:
        payload = receive_exact(sock, length)
    return first, payload


def assert_protocol_close(sock, label):
    sock.settimeout(2)
    try:
        data = sock.recv(4096)
    except (ConnectionResetError, BrokenPipeError):
        return
    if not data:
        return
    if data[0] & 0x0F != 0x08:
        raise RuntimeError(f"{label} was not rejected: {data!r}")


def main():
    port = int(sys.argv[1])

    rejected, _, response = connect(port, "/not-authorized")
    rejected.close()
    if not (response.startswith(b"HTTP/1.1 403") or response.startswith(b"HTTP/1.0 403")):
        raise RuntimeError(f"upgrade rejection failed: {response!r}")
    if b"\r\nconnection: close\r\n" not in response.lower():
        raise RuntimeError("rejected upgrade did not force the connection closed")

    speculative, _, response = connect(
        port, "/not-authorized", frame_bytes(0x1, b"must-not-be-http")
    )
    speculative.close()
    if response and not (
        response.startswith(b"HTTP/1.1 403") or response.startswith(b"HTTP/1.0 403")
    ):
        raise RuntimeError(f"speculative WebSocket data was reinterpreted: {response!r}")

    sock = assert_upgrade(port)
    send_frame(sock, 0x1, b"hel", final=False)
    send_frame(sock, 0x0, b"lo")
    first, echoed = receive_frame(sock)
    if first != 0x81 or echoed != b"hello":
        raise RuntimeError(f"unexpected fragmented-message echo: {first:#x} {echoed!r}")
    send_frame(sock, 0x8, struct.pack("!H", 1000))
    sock.close()

    unmasked = assert_upgrade(port)
    send_frame(unmasked, 0x1, b"unmasked", masked=False)
    assert_protocol_close(unmasked, "unmasked client frame")
    unmasked.close()

    invalid_utf8 = assert_upgrade(port)
    send_frame(invalid_utf8, 0x1, b"\xff")
    assert_protocol_close(invalid_utf8, "invalid UTF-8 text frame")
    invalid_utf8.close()

    restarting = assert_upgrade(port)
    restarting.settimeout(10)
    os.kill(int(sys.argv[2]), signal.SIGTERM)
    first, payload = receive_frame(restarting)
    if first & 0x0F != 0x08 or len(payload) < 2 or struct.unpack("!H", payload[:2])[0] != 1012:
        raise RuntimeError(f"restart did not send WebSocket close 1012: {first:#x} {payload!r}")
    restarting.close()

    print("websocket authorization, fragmentation, masking, UTF-8, echo, and restart close passed")


if __name__ == "__main__":
    main()
