#!/usr/bin/env python3
"""RFC 6455 conformance cases for the ServerKitHTTP WebSocket server.

Runs against Tests/Fixtures/websocket-echo-server.m with only the Python 3
standard library, so it works without Docker. Case identifiers follow the
Autobahn|Testsuite section numbering they are modeled on (1 framing, 2 ping/
pong, 3 reserved bits, 4 opcodes, 5 fragmentation, 6 UTF-8, 7 close, 9
performance, 10 misc, plus handshake cases). It is a focused subset, not a
replacement for the full Autobahn fuzzing client (scripts/test-websocket-autobahn.sh).

Usage: websocket-conformance.py PORT [CASE_PREFIX...]
"""

import base64
import hashlib
import os
import socket
import struct
import sys
import time

GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
TIMEOUT = 5.0


class Failure(Exception):
    pass


def expect(condition, message):
    if not condition:
        raise Failure(message)


class Client:
    def __init__(self, port, path="/echo"):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.buffer = b""
        key = base64.b64encode(os.urandom(16))
        request = (
            b"GET " + path.encode() + b" HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n" % port
            + b"Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: " + key
            + b"\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(request)
        head = self._read_until(b"\r\n\r\n")
        expect(head.startswith(b"HTTP/1.1 101 "), "handshake failed: %r" % head[:80])
        accept = base64.b64encode(hashlib.sha1(key + GUID).digest())
        expect(b"\r\nsec-websocket-accept: " + accept.lower() in head.lower(), "bad Sec-WebSocket-Accept")

    def _read_until(self, marker):
        while marker not in self.buffer:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise Failure("connection closed during handshake")
            self.buffer += chunk
        index = self.buffer.index(marker) + len(marker)
        head, self.buffer = self.buffer[:index], self.buffer[index:]
        return head

    def _read_exact(self, count):
        while len(self.buffer) < count:
            chunk = self.sock.recv(max(65536, count - len(self.buffer)))
            if not chunk:
                return None
            self.buffer += chunk
        data, self.buffer = self.buffer[:count], self.buffer[count:]
        return data

    @staticmethod
    def frame(opcode, payload=b"", fin=True, rsv=0, mask=True, length_override=None):
        first = (0x80 if fin else 0) | (rsv << 4) | opcode
        length = len(payload) if length_override is None else length_override
        mask_bit = 0x80 if mask else 0
        if length < 126:
            header = bytes((first, mask_bit | length))
        elif length <= 0xFFFF:
            header = bytes((first, mask_bit | 126)) + struct.pack("!H", length)
        else:
            header = bytes((first, mask_bit | 127)) + struct.pack("!Q", length)
        if not mask:
            return header + payload
        key = os.urandom(4)
        if payload:
            repeated = (key * (len(payload) // 4 + 1))[: len(payload)]
            masked = (int.from_bytes(payload, "big") ^ int.from_bytes(repeated, "big")).to_bytes(len(payload), "big")
        else:
            masked = b""
        return header + key + masked

    def send(self, opcode, payload=b"", fin=True, rsv=0, mask=True, chop=None):
        data = self.frame(opcode, payload, fin, rsv, mask)
        self.send_raw(data, chop)

    def send_raw(self, data, chop=None):
        if not chop:
            self.sock.sendall(data)
            return
        for offset in range(0, len(data), chop):
            self.sock.sendall(data[offset:offset + chop])

    def recv(self, timeout=TIMEOUT):
        """Returns (fin, opcode, payload) or None when the server closed TCP."""
        self.sock.settimeout(timeout)
        try:
            header = self._read_exact(2)
            if header is None:
                return None
            fin = bool(header[0] & 0x80)
            expect(header[0] & 0x70 == 0, "server set RSV bits")
            opcode = header[0] & 0x0F
            expect(not header[1] & 0x80, "server frame was masked")
            length = header[1] & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._read_exact(8))[0]
            payload = self._read_exact(length) if length else b""
            if payload is None:
                return None
            return fin, opcode, payload
        except (ConnectionResetError, BrokenPipeError):
            return None

    def expect_message(self, opcode, payload, timeout=TIMEOUT):
        frame = self.recv(timeout)
        expect(frame is not None, "connection closed, expected a message")
        fin, got_opcode, got_payload = frame
        expect(fin, "server fragmented its reply")
        expect(got_opcode == opcode, "expected opcode %#x, got %#x" % (opcode, got_opcode))
        expect(got_payload == payload, "payload mismatch (%d vs %d bytes)" % (len(got_payload), len(payload)))

    def expect_close(self, codes, timeout=TIMEOUT):
        """Expects a close frame with one of `codes` (None = empty), then TCP close."""
        frame = self.recv(timeout)
        # Pongs for pings sent earlier may still be in flight.
        while frame is not None and frame[1] == 0xA:
            frame = self.recv(timeout)
        expect(frame is not None, "TCP closed without a close frame")
        _, opcode, payload = frame
        expect(opcode == 0x8, "expected close, got opcode %#x" % opcode)
        code = None if not payload else struct.unpack("!H", payload[:2])[0]
        expect(code in codes, "close code %r not in %r" % (code, codes))
        if len(payload) > 2:
            payload[2:].decode("utf-8")
        self.expect_tcp_close()
        return code

    def expect_tcp_close(self, timeout=TIMEOUT):
        self.sock.settimeout(timeout)
        try:
            while True:
                chunk = self.sock.recv(65536)
                if not chunk:
                    return
                expect(False, "unexpected data after close: %r" % chunk[:40])
        except (ConnectionResetError, BrokenPipeError):
            return
        except socket.timeout:
            raise Failure("server did not close the TCP connection")

    def close(self, code=1000):
        self.send(0x8, struct.pack("!H", code))
        self.expect_close({code})

    def finish(self):
        try:
            self.sock.close()
        except OSError:
            pass


CASES = []


def case(identifier, description):
    def register(function):
        CASES.append((identifier, description, function))
        return function
    return register


# 1. Framing: echo text and binary payloads of boundary sizes.
for index, size in enumerate([0, 125, 126, 127, 128, 65535, 65536], start=1):
    for kind, opcode in (("1", 0x1), ("2", 0x2)):
        def run(port, size=size, opcode=opcode):
            client = Client(port)
            payload = (b"*" * size) if opcode == 0x1 else os.urandom(size)
            client.send(opcode, payload)
            client.expect_message(opcode, payload)
            client.close()
        case("1.%s.%d" % (kind, index), "echo %s payload of %d bytes" % ("text" if opcode == 1 else "binary", size))(run)


@case("1.1.8", "65536-byte text message sent in 997-byte chops")
def _(port):
    client = Client(port)
    payload = b"*" * 65536
    client.send(0x1, payload, chop=997)
    client.expect_message(0x1, payload)
    client.close()


# 2. Ping and pong.
@case("2.1", "empty ping gets an empty pong")
def _(port):
    client = Client(port)
    client.send(0x9)
    client.expect_message(0xA, b"")
    client.close()


@case("2.3", "binary ping payload is echoed in the pong")
def _(port):
    client = Client(port)
    payload = bytes(range(0, 125))
    client.send(0x9, payload)
    client.expect_message(0xA, payload)
    client.close()


@case("2.5", "ping with a 126-byte payload fails with 1002")
def _(port):
    client = Client(port)
    client.send(0x9, b"x" * 126)
    client.expect_close({1002})


@case("2.6", "125-byte ping sent one byte at a time")
def _(port):
    client = Client(port)
    payload = b"p" * 125
    client.send(0x9, payload, chop=1)
    client.expect_message(0xA, payload)
    client.close()


@case("2.7", "unsolicited pong is ignored")
def _(port):
    client = Client(port)
    client.send(0xA, b"unsolicited")
    client.send(0x1, b"after")
    client.expect_message(0x1, b"after")
    client.close()


@case("2.10", "ten pings: the most recent payload is answered")
def _(port):
    client = Client(port)
    for index in range(10):
        client.send(0x9, b"ping-%d" % index)
    client.send(0x1, b"marker")
    pongs = []
    while True:
        frame = client.recv()
        expect(frame is not None, "connection closed")
        if frame[1] == 0xA:
            pongs.append(frame[2])
            continue
        expect(frame[1] == 0x1 and frame[2] == b"marker", "unexpected frame")
        break
    expect(pongs and pongs[-1] == b"ping-9", "last ping not answered: %r" % pongs)
    client.close()


# 3. Reserved bits.
for rsv in range(1, 8):
    def run(port, rsv=rsv):
        client = Client(port)
        client.send(0x1, b"Hello")
        client.send(0x1, b"bad", rsv=rsv)
        client.send(0x9)
        client.expect_message(0x1, b"Hello")
        client.expect_close({1002})
    case("3.%d" % rsv, "text frame with RSV=%d fails with 1002 after earlier echo" % rsv)(run)


# 4. Opcodes.
for opcode in (3, 4, 5, 6, 7, 0xB, 0xC, 0xD, 0xE, 0xF):
    def run(port, opcode=opcode):
        client = Client(port)
        client.send(0x1, b"Hello")
        client.send(opcode, b"reserved")
        client.expect_message(0x1, b"Hello")
        client.expect_close({1002})
    case("4.%d.%d" % (1 if opcode < 8 else 2, opcode), "reserved opcode %#x fails with 1002" % opcode)(run)


# 5. Fragmentation.
@case("5.1", "fragmented ping fails with 1002")
def _(port):
    client = Client(port)
    client.send(0x9, b"frag", fin=False)
    client.send(0x0, b"ment")
    client.expect_close({1002})


@case("5.3", "text message in two fragments")
def _(port):
    client = Client(port)
    client.send(0x1, b"frag", fin=False)
    client.send(0x0, b"ment")
    client.expect_message(0x1, b"fragment")
    client.close()


@case("5.6", "ping between fragments is answered before the message")
def _(port):
    client = Client(port)
    client.send(0x1, b"frag", fin=False)
    client.send(0x9, b"between")
    client.send(0x0, b"ment")
    client.expect_message(0xA, b"between")
    client.expect_message(0x1, b"fragment")
    client.close()


@case("5.9", "continuation without a started message fails with 1002")
def _(port):
    client = Client(port)
    client.send(0x0, b"orphan")
    client.expect_close({1002})


@case("5.15", "new text frame inside a fragmented message fails with 1002")
def _(port):
    client = Client(port)
    client.send(0x1, b"one", fin=False)
    client.send(0x0, b"two", fin=False)
    client.send(0x1, b"three")
    client.expect_close({1002})


@case("5.19", "one-byte fragments with pings interleaved")
def _(port):
    client = Client(port)
    message = b"fragmented-with-pings"
    for index, byte in enumerate(message):
        opcode = 0x1 if index == 0 else 0x0
        client.send(opcode, bytes((byte,)), fin=index == len(message) - 1)
        if index % 5 == 0:
            client.send(0x9, b"p%d" % index)
    pongs = 0
    while True:
        frame = client.recv()
        expect(frame is not None, "connection closed")
        if frame[1] == 0xA:
            pongs += 1
            continue
        expect(frame[1] == 0x1 and frame[2] == message, "bad reassembly")
        break
    expect(pongs >= 1, "no pongs")
    client.close()


# 6. UTF-8 handling.
VALID_TEXT = {
    "6.2.1": "Hello-µ@ßöäüàá-UTF-8!!".encode(),
    "6.5.1": "κόσμε".encode(),
    "6.7.1": b"\x00",
    "6.8.1": b"\xef\xbf\xbf",
    "6.8.2": b"\xf4\x8f\xbf\xbf",
    "6.11.5": b"\xef\xbb\xbfBOM",
    "6.22.1": b"\xf0\x9f\x98\x80",
}
for identifier, payload in VALID_TEXT.items():
    def run(port, payload=payload):
        client = Client(port)
        client.send(0x1, payload)
        client.expect_message(0x1, payload)
        pieces = [payload[i:i + 1] for i in range(len(payload))] or [b""]
        for index, piece in enumerate(pieces):
            client.send(0x1 if index == 0 else 0x0, piece, fin=index == len(pieces) - 1)
        client.expect_message(0x1, payload)
        client.close()
    case(identifier, "valid UTF-8 %r echoed whole and byte-fragmented" % payload)(run)

INVALID_TEXT = {
    "6.3.1": b"\xce\xba\xe1\xbd\xb9\xcf\x83\xce\xbc\xce\xb5\xed\xa0\x80edited",
    "6.6.1": b"\xce",
    "6.8.3": b"\xf4\x90\x80\x80",
    "6.12.1": b"\x80",
    "6.17.1": b"\xc0\xaf",
    "6.18.1": b"\xed\xa0\x80",
    "6.20.1": b"\xfe",
    "6.21.1": b"\xff",
}
for identifier, payload in INVALID_TEXT.items():
    def run(port, payload=payload):
        client = Client(port)
        client.send(0x1, payload)
        client.expect_close({1007})
    case(identifier, "invalid UTF-8 %r fails with 1007" % payload)(run)


@case("6.4.1", "fail fast: invalid UTF-8 in the first fragment closes before the message ends")
def _(port):
    client = Client(port)
    client.send(0x1, b"\xce\xba\xe1\xbd\xb9\xcf\x83\xce\xbc\xce\xb5\xf4\x90\x80\x80", fin=False)
    client.expect_close({1007})


@case("6.4.4", "text ending inside a multi-byte sequence fails with 1007")
def _(port):
    client = Client(port)
    client.send(0x1, b"\xce\xba", fin=False)
    client.send(0x0, b"\xe1\xbd")
    client.expect_close({1007})


# 7. Close handling.
@case("7.1.1", "echo then normal close")
def _(port):
    client = Client(port)
    client.send(0x1, b"Hello")
    client.expect_message(0x1, b"Hello")
    client.close()


@case("7.1.3", "ping after close is not answered")
def _(port):
    client = Client(port)
    client.send_raw(Client.frame(0x8, struct.pack("!H", 1000)) + Client.frame(0x9, b"late"))
    client.expect_close({1000})


@case("7.1.4", "text after close is not echoed")
def _(port):
    client = Client(port)
    client.send_raw(Client.frame(0x8, struct.pack("!H", 1000)) + Client.frame(0x1, b"late"))
    client.expect_close({1000})


@case("7.3.1", "empty close is answered with an empty close")
def _(port):
    client = Client(port)
    client.send(0x8)
    client.expect_close({None})


@case("7.3.2", "one-byte close payload fails with 1002")
def _(port):
    client = Client(port)
    client.send(0x8, b"\x03")
    client.expect_close({1002})


@case("7.3.5", "close with a 123-byte reason")
def _(port):
    client = Client(port)
    client.send(0x8, struct.pack("!H", 1000) + b"r" * 123)
    client.expect_close({1000})


@case("7.3.6", "close payload over 125 bytes fails with 1002")
def _(port):
    client = Client(port)
    client.send(0x8, struct.pack("!H", 1000) + b"r" * 124)
    client.expect_close({1002})


@case("7.5.1", "close reason with invalid UTF-8 fails with 1007")
def _(port):
    client = Client(port)
    client.send(0x8, struct.pack("!H", 1000) + b"\xce\xba\xe1\xbd\xb9\xcf\x83\xce\xbc\xce\xb5\xed\xa0\x80")
    client.expect_close({1007})


for code in (1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014, 3000, 3999, 4000, 4999):
    def run(port, code=code):
        client = Client(port)
        client.send(0x8, struct.pack("!H", code))
        client.expect_close({code})
    case("7.7.%d" % code, "valid close code %d is echoed" % code)(run)

for code in (0, 999, 1004, 1005, 1006, 1015, 1016, 1100, 2000, 2999, 5000, 65535):
    def run(port, code=code):
        client = Client(port)
        client.send(0x8, struct.pack("!H", code))
        client.expect_close({1002})
    case("7.9.%d" % code, "invalid close code %d fails with 1002" % code)(run)


# 9. Larger payloads (a lighter version of Autobahn's performance cases).
@case("9.1.4", "1 MiB text message")
def _(port):
    client = Client(port)
    payload = b"*" * (1 << 20)
    client.send(0x1, payload)
    client.expect_message(0x1, payload, timeout=30)
    client.close()


@case("9.2.5", "4 MiB binary message")
def _(port):
    client = Client(port)
    payload = os.urandom(4 << 20)
    client.send(0x2, payload)
    client.expect_message(0x2, payload, timeout=30)
    client.close()


@case("9.4.5", "4 MiB binary message in 64 KiB fragments")
def _(port):
    client = Client(port)
    payload = os.urandom(4 << 20)
    chunk = 64 * 1024
    pieces = [payload[i:i + chunk] for i in range(0, len(payload), chunk)]
    for index, piece in enumerate(pieces):
        client.send(0x2 if index == 0 else 0x0, piece, fin=index == len(pieces) - 1)
    client.expect_message(0x2, payload, timeout=30)
    client.close()


@case("9.6.1", "1 MiB text message sent in 1 KiB chops")
def _(port):
    client = Client(port)
    payload = b"*" * (1 << 20)
    client.send(0x1, payload, chop=1024)
    client.expect_message(0x1, payload, timeout=30)
    client.close()


# 10. Miscellaneous.
@case("10.1.1", "65536-byte text message auto-fragmented at 1300 bytes")
def _(port):
    client = Client(port)
    payload = b"*" * 65536
    pieces = [payload[i:i + 1300] for i in range(0, len(payload), 1300)]
    for index, piece in enumerate(pieces):
        client.send(0x1 if index == 0 else 0x0, piece, fin=index == len(pieces) - 1)
    client.expect_message(0x1, payload)
    client.close()


# Handshake.
def raw_response(port, request):
    sock = socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT)
    sock.sendall(request)
    data = b""
    try:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            data += chunk
    except socket.timeout:
        pass
    sock.close()
    return data


@case("H.1", "missing Sec-WebSocket-Key is rejected with 400")
def _(port):
    response = raw_response(port, b"GET /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n"
                                  b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n\r\n")
    expect(response.startswith(b"HTTP/1.1 400 "), "got %r" % response[:40])


@case("H.2", "unsupported version is rejected with 426 and advertises 13")
def _(port):
    response = raw_response(port, b"GET /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n"
                                  b"Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
                                  b"Sec-WebSocket-Version: 8\r\n\r\n")
    expect(response.startswith(b"HTTP/1.1 426 "), "got %r" % response[:40])
    expect(b"\r\nSec-WebSocket-Version: 13\r\n" in response, "missing Sec-WebSocket-Version")


@case("H.3", "frames sent with the handshake are processed after the 101")
def _(port):
    sock = socket.create_connection(("127.0.0.1", port), timeout=TIMEOUT)
    key = base64.b64encode(os.urandom(16))
    request = (b"GET /echo HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               b"Sec-WebSocket-Key: " + key + b"\r\nSec-WebSocket-Version: 13\r\n\r\n")
    sock.sendall(request + Client.frame(0x1, b"early"))
    client = Client.__new__(Client)
    client.sock = sock
    client.buffer = b""
    head = client._read_until(b"\r\n\r\n")
    expect(head.startswith(b"HTTP/1.1 101 "), "handshake failed")
    client.expect_message(0x1, b"early")
    client.close()


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    port = int(sys.argv[1])
    prefixes = sys.argv[2:]
    selected = [c for c in CASES if not prefixes or any(c[0].startswith(p) for p in prefixes)]
    failures = []
    started = time.time()
    for identifier, description, function in selected:
        try:
            function(port)
            status = "ok"
        except (Failure, OSError, ValueError, UnicodeDecodeError) as error:
            status = "FAILED: %s" % error
            failures.append((identifier, description, str(error)))
        print("%-10s %-70s %s" % (identifier, description[:70], status))
    print("\n%d cases, %d failed, %.1f s" % (len(selected), len(failures), time.time() - started))
    for identifier, description, error in failures:
        print("  %s %s: %s" % (identifier, description, error))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
