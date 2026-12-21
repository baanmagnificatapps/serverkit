#!/usr/bin/env bash
# Point at an empty build directory. Use a separate tree for each sanitizer.
set -euo pipefail
cd "$(dirname "$0")/.."
build=${1:?specify a separate build directory}
case ${2:-address} in
    address) flags="-fsanitize=address,undefined -fno-sanitize-recover=all" ;;
    thread) flags="-fsanitize=thread" ;;
    *) echo "Expected address or thread" >&2; exit 2 ;;
esac
flags="$flags -fno-omit-frame-pointer"
export CC=${CC:-clang} OBJC=${OBJC:-clang}
cmake -S . -B "$build" -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DCMAKE_C_FLAGS="$flags" -DCMAKE_OBJC_FLAGS="$flags"
cmake --build "$build" --parallel 3
if [[ ${2:-address} == thread ]]; then
    export TSAN_OPTIONS=halt_on_error=1
    # Include the shutdown, process and runner cases where races surfaced.
    exec ctest --test-dir "$build" --no-tests=error --output-on-failure -LE postgres
fi
export ASAN_OPTIONS=detect_leaks=0:halt_on_error=1
export UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1
ctest --test-dir "$build" --no-tests=error --output-on-failure -R '^(SKIsolationTests|SKRequestTests|SKResponseTests|SKJobQueueTests|SKExecutorTests|SKMiddlewareTests|SKApplicationIntegrationTests|SKWebSocketTransportTests|reliability-.*|epoll-core|core-tests)$'
if [[ $(uname -s) == Linux ]]; then
    # Use a clean child per workload. XCTest's process-global registrations
    # obscure the request lifetime leaks this separate pass is meant to catch.
    export ASAN_OPTIONS=detect_leaks=1:halt_on_error=1:fast_unwind_on_malloc=0:allow_addr2line=1
    export LSAN_OPTIONS="suppressions=$PWD/Tests/Reliability/lsan.supp"
    ctest --test-dir "$build" --no-tests=error -R '^reliability-.*-(soak|websockets)$' --output-on-failure
fi
