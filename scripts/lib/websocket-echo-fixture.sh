# Shared helpers for scripts that run Tests/Fixtures/websocket-echo-server.m.
build_echo_server() {
  ECHO_SERVER="${SERVERKIT_ECHO_SERVER:-$ROOT/build/websocket-echo-server}"
  [[ -x "$ECHO_SERVER" ]] || { echo "Build the websocket-echo-server CMake target first" >&2; exit 1; }
}

# start_echo_server PORT BIND_ADDRESS
start_echo_server() {
  local port_file="$WORK/echo-port" log_file="$WORK/echo-server.log"
  "$ECHO_SERVER" "$1" "$2" >"$port_file" 2>"$log_file" &
  ECHO_PID=$!
  for _ in {1..50}; do
    [[ -s "$port_file" ]] && break
    kill -0 "$ECHO_PID" 2>/dev/null || { cat "$log_file" >&2; exit 1; }
    sleep 0.1
  done
  ECHO_PORT="$(head -n 1 "$port_file")"
  [[ "$ECHO_PORT" =~ ^[0-9]+$ ]] || { cat "$log_file" >&2; exit 1; }
}

stop_echo_server() {
  if [[ -n "${ECHO_PID:-}" ]]; then
    kill "$ECHO_PID" 2>/dev/null || true
    wait "$ECHO_PID" 2>/dev/null || true
    ECHO_PID=
  fi
}
