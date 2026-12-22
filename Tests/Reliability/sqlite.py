"""Run two generated apps against one local SQLite file using an installed SDK."""
import argparse
import concurrent.futures
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import time

ROUTES = r'''
        app.errorHandler.block = ^SKResponse *(SKRequest *request, SKErrorKind kind, NSException *exception) {
            return [SKResponse text:kind == SKErrorKindServiceUnavailable ? @"request executor busy" : @"request error"
                             status:kind];
        };
        id<DBKDatabase> db = app.database;
        [app post:@"/tasks/:key" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
            DBKResult *r = [db execute:@"INSERT INTO tasks(name) VALUES (?) RETURNING name"
                            parameters:@[request.params[@"key"]] error:NULL];
            finish(r ? [SKResponse json:r.rows.firstObject.values] : [SKResponse internalServerError]);
        }];
        [app get:@"/tasks/:key" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
            DBKResult *r = [db execute:@"SELECT name FROM tasks WHERE name=?"
                            parameters:@[request.params[@"key"]] error:NULL];
            finish(r.rows.count ? [SKResponse json:r.rows.firstObject.values] : [SKResponse internalServerError]);
        }];
'''


def start_app(directory, env, processes):
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    app = subprocess.Popen(["./build/app"], cwd=directory, env=dict(env, SERVERKIT_PORT=str(port)),
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    processes.append(app)
    for _ in range(300):
        if app.poll() is not None:
            raise RuntimeError("app exited before accepting connections")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1):
                return port
        except ConnectionRefusedError:
            time.sleep(.05)
    raise TimeoutError("app did not start")


def run(cli, directory, clients, rounds, handlers, close):
    env = dict(os.environ, SERVERKIT_ENV="development", SERVERKIT_WORKERS="1")
    for key in ("SERVERKIT_DATABASE_URL", "SERVERKIT_SQLITE_PATH", "SERVERKIT_MIGRATIONS_PATH",
                "SERVERKIT_ALLOWED_HOST"):
        env.pop(key, None)
    subprocess.run([cli, "new", "Tasks", "--modules", "sqlite"], cwd=directory, env=env, check=True)
    root = Path(directory, "Tasks")
    main = root / "main.m"
    setup = f"app.maxConcurrentRequests = {handlers};" if handlers else ""
    main.write_text(main.read_text().replace("return [app run];", setup + ROUTES + "\n        return [app run];"))
    migrations = root / "Database/Migrations"
    (migrations / "001_tasks.sql").write_text("CREATE TABLE tasks(name TEXT PRIMARY KEY NOT NULL);")
    subprocess.run([cli, "db:migrate"], cwd=root, env=env, check=True, timeout=120)
    (migrations / "002_index.sql").write_text("CREATE INDEX task_index ON tasks(name);")
    # Race the compiled binaries, without racing CMake in the same directory.
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures = [pool.submit(subprocess.run, ["./build/app", "db:migrate"], cwd=root,
                               env=env, check=True, timeout=65) for _ in range(2)]
        for future in futures:
            future.result()

    processes = []
    try:
        ports = [start_app(root, env, processes) for _ in range(2)]

        def client(i):
            connections = [http.client.HTTPConnection("127.0.0.1", port, timeout=10) for port in ports]
            headers = {"Connection": "close"} if close else {}
            try:
                for j in range(rounds):
                    key = f"client-{i}-task-{j}"
                    for k, method in enumerate(("POST", "GET")):
                        # Read each committed write from the other process.
                        connection = connections[(i + k) % 2]
                        connection.request(method, f"/tasks/{key}", headers=headers)
                        response = connection.getresponse()
                        body = response.read()
                        if response.status != 200 or json.loads(body) != {"name": key}:
                            raise RuntimeError((method, key, response.status, body[:200]))
            finally:
                for connection in connections:
                    connection.close()

        with concurrent.futures.ThreadPoolExecutor(max_workers=clients) as pool:
            list(pool.map(client, range(clients)))
    finally:
        for app in processes:
            app.terminate()
        for app in processes:
            try:
                app.wait(timeout=10)
            except subprocess.TimeoutExpired:
                app.kill()
                app.wait()
                raise
    with sqlite3.connect(root / "Database/app.sqlite3") as db:
        assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
        assert db.execute("SELECT count(*) FROM tasks").fetchone() == (clients * rounds,)
        assert db.execute("SELECT count(*) FROM serverkit_schema_migrations").fetchone() == (2,)
    print(f"SQLite passed with {clients * rounds} writes and {clients * rounds} cross-process reads")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", help="installed serverkit executable")
    parser.add_argument("--clients", type=int, default=12)
    parser.add_argument("--rounds", type=int, default=100)
    parser.add_argument("--handlers", type=int, help="override the test app's request executor limit")
    parser.add_argument("--close", action="store_true", help="use a new TCP connection for each request")
    args = parser.parse_args()
    if min(args.clients, args.rounds) <= 0 or (args.handlers is not None and args.handlers <= 0):
        parser.error("counts must be positive")
    with tempfile.TemporaryDirectory() as work:
        run(str(Path(shutil.which(args.cli) or args.cli).resolve()), work, args.clients, args.rounds, args.handlers, args.close)
