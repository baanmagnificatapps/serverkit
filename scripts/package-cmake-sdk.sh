#!/usr/bin/env bash
set -euo pipefail
build="${1:?specify the CMake build directory}"
output="${2:-$build/packages}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$output"
cmake --install "$build" --prefix "$stage/serverkit"
version=$("$stage/serverkit/bin/serverkit" --version)
archive="serverkit-${version#ServerKit }-$(uname -s)-$(uname -m).tar.gz"
COPYFILE_DISABLE=1 tar -C "$stage" -czf "$output/$archive" serverkit
cd "$output"
checksum=(sha256sum)
if [[ "$(uname -s)" == Darwin ]]; then checksum=(shasum -a 256); fi
"${checksum[@]}" "$archive" > "$archive.sha256"
"${checksum[@]}" -c "$archive.sha256"
