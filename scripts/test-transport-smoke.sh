#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${TMPDIR:-/tmp}/serverkit-transport-smoke-$$"
SERVER="${SERVERKIT_SMOKE_SERVER:-$ROOT/build/transport-smoke-server}"
PORT_FILE="$WORK/port"
LOG_FILE="$WORK/server.log"

mkdir -p "$WORK"
cleanup() {
  if [[ -n "${SERVER_PID:-}" ]]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

"$SERVER" >"$PORT_FILE" 2>"$LOG_FILE" &
SERVER_PID=$!
for _ in {1..50}; do
  [[ -s "$PORT_FILE" ]] && break
  kill -0 "$SERVER_PID" 2>/dev/null || {
    cat "$LOG_FILE" >&2
    exit 1
  }
  sleep 0.1
done

PORT="$(head -n 1 "$PORT_FILE")"
[[ "$PORT" =~ ^[0-9]+$ ]] || {
  cat "$LOG_FILE" >&2
  exit 1
}

[[ "$(curl --silent --show-error --path-as-is "http://127.0.0.1:$PORT/delayed")" == "delayed" ]]
[[ "$(curl --silent --show-error --output /dev/null --write-out '%{http_code}:%{size_download}' "http://127.0.0.1:$PORT/bodyless")" == "204:0" ]]
curl --silent --show-error --path-as-is --dump-header "$WORK/headers" \
  "http://127.0.0.1:$PORT/%63af%C3%A9/?next=%2f" >"$WORK/body"
grep -Fqi 'x-raw-target: /%63af%C3%A9/?next=%2f' "$WORK/headers"
grep -Fq '/%63af%C3%A9/?next=%2f' "$WORK/body"

python3 "$ROOT/Tests/Fixtures/websocket-smoke-client.py" "$PORT" "$SERVER_PID"
wait "$SERVER_PID"
SERVER_PID=
echo "ServerKitHTTP HTTP and WebSocket smoke tests passed"
