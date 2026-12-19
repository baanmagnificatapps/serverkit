#!/bin/bash
# Builds and runs the I/O-free transport core tests (llhttp strictness probe and
# the WebSocket frame codec) with AddressSanitizer and UBSan.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${TMPDIR:-/tmp}/serverkit-transport-cores-$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

CC="${CC:-cc}"
crypto=""
if [[ "$(uname -s)" == Linux ]]; then crypto=-lcrypto; fi
FLAGS=(-std=c11 -O1 -g -Wall -Wextra -fsanitize=address,undefined -fno-omit-frame-pointer)
# Vendored, generated llhttp sources are compiled unmodified and without warnings.
for source in api http llhttp; do
  "$CC" "${FLAGS[@]}" -w -I"$ROOT/ThirdParty/llhttp/include" \
    -c "$ROOT/ThirdParty/llhttp/src/$source.c" -o "$WORK/llhttp_$source.o"
done
"$CC" "${FLAGS[@]}" -Werror -I"$ROOT/ThirdParty/llhttp/include" \
  "$ROOT/Tests/TransportCores/llhttp_strictness_test.c" \
  "$WORK/llhttp_api.o" "$WORK/llhttp_http.o" "$WORK/llhttp_llhttp.o" \
  -o "$WORK/llhttp_strictness"
"$WORK/llhttp_strictness"

"$CC" "${FLAGS[@]}" -Werror -I"$ROOT/ServerKitHTTP/WebSocket" \
  "$ROOT/Tests/TransportCores/SKWebSocketFrameTests.c" \
  "$ROOT/ServerKitHTTP/WebSocket/SKWebSocketFrame.c" \
  ${crypto:+"$crypto"} -o "$WORK/websocket_frame"
"$WORK/websocket_frame"

echo "Transport core tests passed"
