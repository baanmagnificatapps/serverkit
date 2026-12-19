#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
bash scripts/test-transport-cores.sh
cmake -S . -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Debug
cmake --build "$build" --target runtime-probe
ctest --test-dir "$build" -R '^runtime-probe$' --output-on-failure
cmake --build "$build" --parallel 3
ctest --test-dir "$build" --output-on-failure -LE postgres --no-tests=error
bash scripts/test-cmake-sdk.sh "$build"
if [[ -n "${SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL:-}" ]]; then
    SK_REQUIRE_POSTGRES=1 ctest --test-dir "$build" --output-on-failure -L postgres --no-tests=error
else
    echo 'Live PostgreSQL tests require SERVERKIT_POSTGRES_INTEGRATION_DATABASE_URL' >&2
    exit 1
fi
