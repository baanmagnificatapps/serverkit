#!/bin/bash
# Runs the Autobahn|Testsuite fuzzing client (Docker image
# crossbario/autobahn-testsuite) against the WebSocket echo fixture.
#
#   scripts/test-websocket-autobahn.sh
#
# Requires Docker. Compression cases (12.*, 13.*) are excluded
# because ServerKitHTTP does not negotiate permessage-deflate. The HTML report
# is written to build/autobahn/index.html. The script fails if any case's
# behavior or close behavior is FAILED.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/build/autobahn-work"
REPORTS="$ROOT/build/autobahn"
IMAGE="${AUTOBAHN_IMAGE:-crossbario/autobahn-testsuite}"
PORT="${AUTOBAHN_PORT:-9001}"
rm -rf "$WORK"
mkdir -p "$WORK" "$REPORTS"
# shellcheck source=lib/websocket-echo-fixture.sh
source "$ROOT/scripts/lib/websocket-echo-fixture.sh"
trap 'stop_echo_server; rm -rf "$WORK"' EXIT

if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
  echo "Start Docker or run scripts/test-websocket-conformance.sh instead." >&2
  exit 2
fi
build_echo_server
start_echo_server "$PORT" 127.0.0.1
URL_HOST=127.0.0.1
NETWORK=(--network host)

rm -rf "$REPORTS"/*
cat >"$WORK/fuzzingclient.json" <<JSON
{
  "outdir": "/reports",
  "servers": [{ "agent": "ServerKitHTTP", "url": "ws://$URL_HOST:$ECHO_PORT" }],
  "cases": ["*"],
  "exclude-cases": ["12.*", "13.*"],
  "exclude-agent-cases": {}
}
JSON

docker run --rm --platform linux/amd64 "${NETWORK[@]}" \
  -v "$WORK:/config" -v "$REPORTS:/reports" \
  "$IMAGE" wstest -m fuzzingclient -s /config/fuzzingclient.json

python3 - "$REPORTS/index.json" <<'PY'
import collections
import json
import sys

with open(sys.argv[1]) as handle:
    results = json.load(handle)["ServerKitHTTP"]
behaviors = collections.Counter()
failed = []
for case, result in sorted(results.items(), key=lambda item: [int(part) for part in item[0].split(".")]):
    behaviors[result["behavior"]] += 1
    if result["behavior"] == "FAILED" or result.get("behaviorClose") == "FAILED":
        failed.append((case, result["behavior"], result.get("behaviorClose")))
print("Autobahn cases:", dict(behaviors))
for case, behavior, close in failed:
    print("  FAILED %s behavior=%s close=%s" % (case, behavior, close))
print("Report:", sys.argv[1].replace("index.json", "index.html"))
sys.exit(1 if failed else 0)
PY
