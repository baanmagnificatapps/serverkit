#!/usr/bin/env bash
# Run a prebuilt, relocatable suite, e.g. on a VM without a compiler.
set -euo pipefail
build=$(cd "${1:?specify a test build directory}" && pwd)
cd "$(dirname "$0")/.."
case "${2:-quick}" in
    quick|full|steady|mixed|burst|churn|jobs|endurance) profile=${2:-quick} ;;
    *) echo "Expected quick, full, steady, mixed, burst, churn, jobs or endurance" >&2; exit 2 ;;
esac
transports=(dispatch)
if [[ $(uname -s) = Linux ]]; then transports=(epoll dispatch); fi
export PYTHONDONTWRITEBYTECODE=1
if [[ $profile == full ]]; then
    "$build/runtime-probe"
    "$build/core-tests"
    "$build/http-strictness"
    "$build/ws-frames"
    if [[ $(uname -s) = Linux ]]; then "$build/epoll-core"; fi
    python3 Tests/Portable/runner-checks.py "$build/runner-checks"
    suites=()
    while read -r suite; do
        suites+=("$suite")
        if [[ $suite != *PostgresIntegrationTests ]]; then "$build/SKTests" "$suite"; fi
    done < <(sed -nE 's/^@interface ([A-Za-z0-9_]+) : XCTestCase.*/\1/p' Tests/ServerKitTests/*.m)
    python3 Tests/Portable/inventory.py "$build/SKTests" "${suites[@]}"
    bash scripts/test-disposable-postgres.sh "$build/SKTests"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
fi
for transport in "${transports[@]}"; do
    export SERVERKIT_HTTP_TRANSPORT=$transport
    echo "Testing $transport" >&2
    if [[ $profile != full && $profile != quick ]]; then
        python3 Tests/Reliability/soak.py "$build/reliability-server" "$transport" \
            --profile "$profile" --rate "${SK_TEST_RATE:-110}" --clients "${SK_TEST_CLIENTS:-12}"
        continue
    fi
    if [[ $profile == full ]]; then
        for suite in SKApplicationTests SKApplicationIntegrationTests SKHTTPServerSecurityTests SKWebSocketTransportTests; do
            "$build/SKTests" "$suite"
        done
        SERVERKIT_SMOKE_SERVER="$build/transport-smoke-server" bash scripts/test-transport-smoke.sh
        SERVERKIT_ECHO_SERVER="$build/websocket-echo-server" bash scripts/test-websocket-conformance.sh
        if [[ $(uname -s) == Linux ]]; then
            mkdir -p "$work/build"
            ln -sf "$build/reliability-workers" "$work/build/app"
            script=$PWD/Tests/Portable/workers.py
            (cd "$work" && SERVERKIT_RESTART_CYCLES=10 python3 "$script")
        fi
    fi
    python3 Tests/Reliability/soak.py "$build/reliability-server" "$transport"
    python3 Tests/Reliability/lifecycle.py "$build/reliability-server" "$transport" "${SK_TEST_DRAIN:-16}"
    python3 Tests/Reliability/websockets.py "$build/websocket-echo-server" "$transport"
done
