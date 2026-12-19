#!/bin/bash
# Runs the Docker-free RFC 6455 conformance cases
# (Tests/Fixtures/websocket-conformance.py) against the WebSocket echo fixture
# built by CMake.
#
#   scripts/test-websocket-conformance.sh [CASE_PREFIX...]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${TMPDIR:-/tmp}/serverkit-websocket-conformance-$$"
mkdir -p "$WORK"
# shellcheck source=lib/websocket-echo-fixture.sh
source "$ROOT/scripts/lib/websocket-echo-fixture.sh"
trap 'stop_echo_server; rm -rf "$WORK"' EXIT

build_echo_server
start_echo_server 0 127.0.0.1
python3 "$ROOT/Tests/Fixtures/websocket-conformance.py" "$ECHO_PORT" "$@"
