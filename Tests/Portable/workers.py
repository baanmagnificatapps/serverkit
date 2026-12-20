"""Exercise a generated app on a disposable Linux CI host."""
import http.client
import os
import pathlib
import signal
import socket
import subprocess
import time

with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
    port = listener.getsockname()[1]

def request():
    connection = http.client.HTTPConnection('127.0.0.1', port, timeout=3)
    try:
        connection.request('GET', '/', headers={'Host': 'fixture.example'})
        response = connection.getresponse()
        if response.status != 200 or response.read() != b'Hello, World!':
            raise RuntimeError('Unhealthy response')
    finally:
        connection.close()

def children():
    ids = set()
    for filename in pathlib.Path(f'/proc/{app.pid}/task').glob('*/children'):
        try:
            ids.update(map(int, filename.read_text().split()))
        except FileNotFoundError:
            pass
    return ids

def ready(old):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        if app.poll() is not None:
            raise RuntimeError('Supervisor exited early')
        current = children()
        if len(current) == 2 and not old.intersection(current):
            try:
                request()
                return current
            except ConnectionError:
                if old:
                    raise
        time.sleep(0.05)
    raise RuntimeError('Workers did not become ready')

env = dict(os.environ, SERVERKIT_ENV='production', SERVERKIT_ALLOWED_HOST='fixture.example',
           SERVERKIT_WORKERS='2', SERVERKIT_PORT=str(port))
app = subprocess.Popen(['./build/app'], env=env, start_new_session=True)
try:
    current = ready(set())
    for _ in range(int(os.getenv('SERVERKIT_RESTART_CYCLES', '3'))):
        app.send_signal(signal.SIGHUP)
        for _ in range(10):
            request()
        current = ready(current)
    app.terminate()
    if app.wait(timeout=30) or any(pathlib.Path(f'/proc/{pid}').exists() for pid in current):
        raise RuntimeError('Shutdown left workers behind or returned an error')
finally:
    try:
        os.killpg(app.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    app.wait()
