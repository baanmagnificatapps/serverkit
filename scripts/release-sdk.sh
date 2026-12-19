#!/usr/bin/env bash
set -euo pipefail
tag="${1:?specify a release tag}"
output="${2:?specify an output directory}"
if [[ ! $tag =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo 'Expected a stable SemVer tag such as v0.5.0' >&2
    exit 1
fi
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
options=()
if [[ $(uname -s) == Darwin ]]; then
    options+=("-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64" -DCMAKE_OSX_DEPLOYMENT_TARGET=13.0)
fi
cmake -S . -B "$build" -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF -DSERVERKIT_RELEASE_TAG="$tag" "${options[@]}"
cmake --build "$build" --parallel 3
if [[ $(uname -s) == Darwin ]]; then
    bash scripts/test-cmake-sdk.sh "$build"
    bash scripts/package-serverkit-xcframeworks.sh "$build" "$output"
else
    bash scripts/test-cmake-sdk.sh "$build" "$output"
fi
