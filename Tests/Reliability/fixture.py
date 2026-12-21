"""Launch only our own loopback fixture and validate its HTTP/1.1 responses."""
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
from contextlib import contextmanager

HOST = "127.0.0.1"
FLAGS = "; Path=/; Secure; HttpOnly; SameSite=Strict"


def check(condition, message):
    if not condition:
        raise AssertionError(message)


@contextmanager
def server(binary, transport, limits=False):
    # Obtain the OS-assigned port from our own child. Never probe a preselected port.
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as log:
        env = dict(os.environ, SERVERKIT_ENV="production", SERVERKIT_HTTP_TRANSPORT=transport,
                   TMPDIR=tmp, HOME=tmp)
        command = [str(Path(binary).resolve())] + (["limits"] if limits else [])
        with subprocess.Popen(command, cwd=tmp, env=env, stderr=log) as process:
            def events():
                return os.pread(log.fileno(), 65536, 0).decode(errors="replace")

            try:
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline and process.poll() is None:
                    started = next((line for line in events().splitlines() if "event=http_started " in line), "")
                    port = re.search(r'port="([1-9][0-9]*)"', started)
                    if port and f'transport="{transport}"' in started and f'bind="{HOST}"' in started:
                        yield int(port[1]), process, events
                        break
                    time.sleep(.02)
                else:
                    raise RuntimeError("Fixture startup failed")
                if process.poll() is None:
                    process.terminate()
                check(process.wait(15) == 0, "Fixture exited abnormally")
            except BaseException:
                print(events()[-1800:], flush=True)
                raise
            finally:
                if process.poll() is None:
                    process.kill()


def connection(port):
    return http.client.HTTPConnection(HOST, port, timeout=8)


def unique_keys(pairs):
    result = {}
    for name, value in pairs:
        check(name not in result, "Duplicate JSON key")
        result[name] = value
    return result


def exchange(client, method, path, expected, *, body=None, headers=None, status=200,
             owner=None, login=False, content_type="text/plain; charset=utf-8", close=False):
    headers = {"Host": "next.test", **(headers or {})}
    if close:
        headers["Connection"] = "close"
    old = client.sock
    client.request(method, path, body, headers)
    response = client.getresponse()
    values = response.headers
    fields = [key.lower() for key in values]
    allowed = {"date", "content-type", "content-length", "connection", "keep-alive"}
    if owner:
        allowed.update(("x-owner", "set-cookie"))
    if login:
        allowed.add("set-cookie")
    check(len(fields) == len(set(fields)) and set(fields) <= allowed, f"Unexpected headers {fields}")
    check(response.status == status, f"{path[:48]} expected {status}, got {response.status}")
    check(values["content-type"] == content_type, "Unexpected content type")
    check(values["content-length"] is not None and 0 <= int(values["content-length"]) <= 131072,
          "Missing or oversized response length")
    raw = response.read()
    check(len(raw) == int(values["content-length"]), "Truncated body")
    if isinstance(expected, dict):
        check(json.loads(raw, object_pairs_hook=unique_keys) == expected, f"Snapshot mismatch {path[:56]}")
    else:
        check(raw == expected, f"Response mismatch {path[:56]}")
    check(values["x-owner"] == owner, "Foreign owner header")
    cookie = values["set-cookie"]
    if login:
        check(cookie and cookie.startswith("__Host-serverkit_session=") and cookie.endswith(FLAGS)
              and expected.decode() not in cookie, "Invalid session cookie")
    else:
        check(cookie == (f"owner={owner}{FLAGS}" if owner else None), "Foreign cookie")
    if close:
        check(client.sock is None, "Connection close ignored")
    else:
        check(client.sock is not None and (old is None or client.sock is old), "Lost keep-alive connection")
    return cookie


def snapshot(client, token, private, size=0, close=False):
    headers = {"Host": "next.test", "Accept-Encoding": "identity"}
    if close:
        headers["Connection"] = "close"
    data, payload, cookies, query = None, {}, {}, {}
    if private:
        payload = {"identity": token, "pad": "x" * size}
        data = json.dumps(payload).encode()
        cookies = {"id": token}
        query = {"q": token}
        headers.update({"Authorization": "Bearer " + token, "Cookie": "id=" + token,
                        "X-Private": token, "X-Forwarded-Host": "first.test",
                        "X-Forwarded-Proto": "https", "X-Forwarded-For": "192.0.2.9",
                        "Content-Type": "application/json", "Content-Length": str(len(data))})
    method = "POST" if private else "GET"
    path = f"/private/{token}?q={token}" if private else f"/guest/{token}"
    expected = dict(method=method, id=token, query=query, cookies=cookies, bytes=len(data or b""),
                    headers={k.lower(): v for k, v in headers.items()}, json=payload,
                    host="first.test" if private else "next.test", scheme="https" if private else "http",
                    client="192.0.2.9" if private else HOST, token=token if private else "")
    exchange(client, method, path, expected, headers=headers, body=data, owner=token if private else None,
             close=close, content_type="application/json; charset=utf-8")


def request(client, token, index, phase, session):
    # Each ten-request cycle alternates identities. Keep the login cookie in this client only.
    step = 7 if phase == "jobs" else index % 10
    if phase in ("steady", "churn") or step < 2:
        snapshot(client, token, index % 2 == 0, 8192 if index % 20 == 0 else 0, phase == "churn")
    elif step == 2:
        exchange(client, "POST", "/private/" + token, b"Unauthorized", status=401)
    elif step == 3:
        cookie = exchange(client, "POST", "/login/" + token, token.encode(), login=True,
                          headers={"Authorization": "Bearer " + token})
        return (cookie.split(";")[0], token)
    elif step == 4:
        exchange(client, "GET", "/me", session[1].encode(), headers={"Cookie": session[0]})
    elif step == 5:
        exchange(client, "GET", "/me", b"anonymous")
    elif step == 6:
        data = token.encode() + bytes(range(256)) * 32
        exchange(client, "POST", "/upload", data, body=data, status=201,
                 headers={"Content-Type": "application/octet-stream"}, content_type="application/octet-stream")
    elif step == 7:
        exchange(client, "GET", "/job/" + token, token.encode())
    elif step == 8:
        exchange(client, "GET", "/static/hello.txt", b"fixture")
    else:
        exchange(client, "GET", "/twice/" + token, token.encode())
    return session
