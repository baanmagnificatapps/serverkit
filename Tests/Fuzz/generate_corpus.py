#!/usr/bin/env python3
"""Regenerates the seed corpora for the transport fuzz targets.

Each seed starts with the target's configuration bytes (see the layout comment
at the top of each fuzz_*.{c,m} file) followed by protocol bytes. Run from the
repository root: python3 Tests/Fuzz/generate_corpus.py
"""

import os
import struct

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "corpus")


def write(target, name, data):
    directory = os.path.join(ROOT, target)
    os.makedirs(directory, exist_ok=True)
    with open(os.path.join(directory, name), "wb") as handle:
        handle.write(data)


def masked(opcode, payload, fin=True, mask=b"\x11\x22\x33\x44", rsv=0):
    first = (0x80 if fin else 0) | (rsv << 4) | opcode
    length = len(payload)
    if length < 126:
        header = bytes((first, 0x80 | length))
    elif length <= 0xFFFF:
        header = bytes((first, 0x80 | 126)) + struct.pack("!H", length)
    else:
        header = bytes((first, 0x80 | 127)) + struct.pack("!Q", length)
    body = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
    return header + mask + body


HTTP = {
    "get": b"GET /hello?name=a HTTP/1.1\r\nHost: localhost\r\nUser-Agent: fuzz\r\n\r\n",
    "get10": b"GET / HTTP/1.0\r\n\r\n",
    "post": b"POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello",
    "post_pipelined": b"POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\nokGET /b HTTP/1.1\r\nHost: x\r\n\r\n",
    "head_ipv6": b"HEAD /file.txt HTTP/1.1\r\nHost: [::1]:8080\r\nConnection: close\r\n\r\n",
    "encoded": b"GET /caf%C3%A9/a%20b?next=%2f HTTP/1.1\r\nHost: example.com\r\n\r\n",
    "upgrade": (b"GET /socket HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
                b"Sec-WebSocket-Protocol: chat, superchat\r\nOrigin: https://app.example\r\n\r\n\x81\x80abcd"),
    "chunked": b"POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    "te_cl": b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    "dup_cl": b"POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
    "expect": b"PUT /u HTTP/1.1\r\nHost: x\r\nContent-Length: 4\r\nExpect: 100-continue\r\n\r\n",
    "dot_segments": b"GET /a/%2e%2e/b HTTP/1.1\r\nHost: x\r\n\r\n",
    "absolute": b"GET http://localhost/admin HTTP/1.1\r\nHost: x\r\n\r\n",
    "asterisk": b"OPTIONS * HTTP/1.1\r\nHost: x\r\n\r\n",
    "bare_lf": b"GET / HTTP/1.1\nHost: x\n\n",
    "folded": b"GET / HTTP/1.1\r\nHost: x\r\nX-A: one\r\n two\r\n\r\n",
    "bad_host": b"GET / HTTP/1.1\r\nHost: a.example,b.example\r\n\r\n",
    "connect": b"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com\r\n\r\n",
    "version_426": (b"GET /s HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: upgrade\r\n"
                    b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 8\r\n\r\n"),
    "many_headers": b"GET / HTTP/1.1\r\nHost: x\r\n" + b"".join(b"X-%d: v\r\n" % i for i in range(8)) + b"\r\n",
}
for name, request in HTTP.items():
    write("http_request", name, b"\x07\x00" + request)
    write("http_request", name + "_strict", b"\x01\x1f" + request)

FRAMES = {
    "hello": masked(0x1, b"Hello"),
    "binary_126": masked(0x2, bytes(range(126))),
    "binary_20000": masked(0x2, b"x" * 20000),
    "len64_small": bytes((0x82, 0x80 | 127)) + struct.pack("!Q", 200) + b"\x01\x02\x03\x04" + b"y" * 200,
    "fragmented": masked(0x1, b"hel", fin=False) + masked(0x9, b"ping") + masked(0x0, b"lo"),
    "utf8_split": masked(0x1, b"\xce\xba\xe1", fin=False) + masked(0x0, b"\xbd\xb9\xcf\x83"),
    "invalid_utf8": masked(0x1, b"\xed\xa0\x80"),
    "close_normal": masked(0x8, b"\x03\xe8bye"),
    "close_empty": masked(0x8, b""),
    "close_bad_code": masked(0x8, b"\x03\xed"),
    "close_bad_reason": masked(0x8, b"\x03\xe8\xff"),
    "unmasked": b"\x81\x02hi",
    "rsv": masked(0x1, b"x", rsv=4),
    "reserved_opcode": masked(0x3, b""),
    "big_ping": bytes((0x89, 0x80 | 126, 0, 126)) + b"\0\0\0\0" + b"p" * 126,
    "continuation_first": masked(0x0, b"orphan"),
    "pong": masked(0xA, b"pong"),
    "high_bit_length": bytes((0x82, 0xFF, 0x80, 0, 0, 0, 0, 0, 0, 1)) + b"\0\0\0\0",
}
for name, frame in FRAMES.items():
    write("websocket_frame", name, b"\x05\x10\xff" + frame)
    write("websocket_frame", name + "_bytewise", b"\x00\x01\x02" + frame)
    write("websocket_codec", name, b"\x05\xff\x08" + frame)
    write("websocket_codec", name + "_tight", b"\x00\x00\x01" + frame)

print("corpus written to", ROOT)
