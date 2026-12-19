#!/bin/bash
# Fuzzes the I/O-free transport cores under AddressSanitizer and UBSan.
#
#   scripts/fuzz-transport.sh [SECONDS_PER_TARGET] [TARGET...]
#
# Uses libFuzzer when available and the bundled mutation driver otherwise.
# The Objective-C targets require the GNUstep toolchain.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SECONDS_PER_TARGET="${1:-120}"
shift || true
OUT="$ROOT/build/fuzz"
CC="${CC:-clang}"
SANITIZE=(-fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer)
COMMON=(-I"$ROOT" -O1 -g "${SANITIZE[@]}" -I"$ROOT/ServerKitHTTP" -I"$ROOT/ServerKitHTTP/Parser"
        -I"$ROOT/ServerKitHTTP/WebSocket" -I"$ROOT/ThirdParty/llhttp/include")
TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
  TARGETS=(websocket_frame)
  TARGETS+=(http_request_parser websocket_codec)
fi

mkdir -p "$OUT"
probe="$OUT/libfuzzer-probe"
printf '#include <stddef.h>\n#include <stdint.h>\nint LLVMFuzzerTestOneInput(const uint8_t *d, size_t n) { (void)d; (void)n; return 0; }\n' > "$probe.c"
ENGINE=(-fsanitize=fuzzer)
DRIVER=()
if ! "$CC" "${ENGINE[@]}" "${SANITIZE[@]}" "$probe.c" -o "$probe" >/dev/null 2>&1; then
  ENGINE=()
  # The driver itself must not be instrumented, so build it as its own object.
  "$CC" -std=gnu11 -O1 -g "${SANITIZE[@]}" -c "$ROOT/Tests/Fuzz/FuzzDriver.c" -o "$OUT/FuzzDriver.o"
  DRIVER=("$OUT/FuzzDriver.o")
  for flag in -fsanitize-coverage=trace-pc-guard -fsanitize-coverage=trace-pc; do
    if "$CC" "$flag" "${SANITIZE[@]}" "$probe.c" "$OUT/FuzzDriver.o" -o "$probe" >/dev/null 2>&1; then
      ENGINE=("$flag")
      break
    fi
  done
  if [[ ${#ENGINE[@]} -gt 0 ]]; then
    echo "libFuzzer is not available from $CC; using the bundled mutation driver with ${ENGINE[0]}."
  else
    echo "libFuzzer is not available from $CC; using the bundled mutation driver (no coverage guidance)."
  fi
fi

objc_flags=()
objc_libs=()
if [[ " ${TARGETS[*]} " != " websocket_frame " ]]; then
  read -ra objc_flags <<< "$(gnustep-config --objc-flags)"
  objc_flags+=(-fobjc-arc -fblocks -D_GNU_SOURCE -I"$ROOT" -I"$ROOT/Platform" -include ServerKitPlatform/SKLinux.h)
  objc_libs=(-lgnustep-base -lobjc -ldispatch -lpthread -lm -lcrypto)
fi

LLHTTP_OBJECTS=()
build_llhttp() {
  [[ ${#LLHTTP_OBJECTS[@]} -gt 0 ]] && return
  for source in api http llhttp; do
    "$CC" -std=c11 -O1 -g "${SANITIZE[@]}" ${ENGINE[@]+"${ENGINE[@]}"} -w -I"$ROOT/ThirdParty/llhttp/include" \
      -c "$ROOT/ThirdParty/llhttp/src/$source.c" -o "$OUT/llhttp_$source.o"
    LLHTTP_OBJECTS+=("$OUT/llhttp_$source.o")
  done
}

build_target() {
  local target="$1" binary="$OUT/$1/$1"
  mkdir -p "$OUT/$target"
  if [[ "$target" == http_request_parser || "$target" == websocket_codec ]]; then
    local component=http
    if [[ "$target" == websocket_codec ]]; then component=websocket; fi
    for source in transport "$component"; do
      "$CC" "${COMMON[@]}" -D_GNU_SOURCE -c "$ROOT/ServerKitCore/$source.c" -o "$OUT/$source.o"
    done
    "$CC" "${COMMON[@]}" -c "$ROOT/ServerKitHTTP/WebSocket/SKWebSocketFrame.c" -o "$OUT/frame.o"
  fi
  case "$target" in
    websocket_frame)
      "$CC" -std=gnu11 "${COMMON[@]}" ${ENGINE[@]+"${ENGINE[@]}"} \
        "$ROOT/Tests/Fuzz/fuzz_websocket_frame.c" "$ROOT/ServerKitHTTP/WebSocket/SKWebSocketFrame.c" \
        ${DRIVER[@]+"${DRIVER[@]}"} -lcrypto -o "$binary"
      ;;
    http_request_parser)
      build_llhttp
      "$CC" "${COMMON[@]}" ${ENGINE[@]+"${ENGINE[@]}"} "${objc_flags[@]}" \
        "$ROOT/Tests/Fuzz/fuzz_http_request_parser.m" "$ROOT/ServerKitHTTP/Parser/SKHTTPRequestParser.m" \
        "$ROOT/ServerKitHTTP/Parser/SKHTTPWirePolicy.m" "$ROOT/ServerKitHTTP/SKHTTPRequest.m" \
        "$OUT/transport.o" "$OUT/http.o" "$OUT/frame.o" "${LLHTTP_OBJECTS[@]}" ${DRIVER[@]+"${DRIVER[@]}"} "${objc_libs[@]}" -o "$binary"
      ;;
    websocket_codec)
      "$CC" "${COMMON[@]}" ${ENGINE[@]+"${ENGINE[@]}"} "${objc_flags[@]}" \
        "$ROOT/Tests/Fuzz/fuzz_websocket_codec.m" "$ROOT/ServerKitHTTP/WebSocket/SKWebSocketCodec.m" \
        "$OUT/transport.o" "$OUT/websocket.o" "$OUT/frame.o" "$ROOT/ServerKitHTTP/SKWebSocket.m" \
        ${DRIVER[@]+"${DRIVER[@]}"} "${objc_libs[@]}" -o "$binary"
      ;;
    *)
      echo "Unknown target: $target" >&2
      return 1
      ;;
  esac
}

corpus_for() {
  case "$1" in
    websocket_frame) echo "$ROOT/Tests/Fuzz/corpus/websocket_frame" ;;
    http_request_parser) echo "$ROOT/Tests/Fuzz/corpus/http_request" ;;
    websocket_codec) echo "$ROOT/Tests/Fuzz/corpus/websocket_codec" ;;
  esac
}

export ASAN_OPTIONS="${ASAN_OPTIONS:-abort_on_error=1:detect_leaks=0}"
export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}"
status=0
for target in "${TARGETS[@]}"; do
  echo "== $target (${SECONDS_PER_TARGET}s)"
  build_target "$target"
  # libFuzzer grows the corpus; keep discoveries out of the seed directory.
  work_corpus="$OUT/$target/corpus"
  mkdir -p "$work_corpus"
  if ! "$OUT/$target/$target" -max_total_time="$SECONDS_PER_TARGET" -artifact_prefix="$OUT/$target/" \
        "$work_corpus" "$(corpus_for "$target")"; then
    echo "FAILED: $target. Reproduce with: $OUT/$target/$target $OUT/$target/crash-*" >&2
    status=1
  fi
done
[[ $status -eq 0 ]] && echo "Transport fuzzing finished without findings"
exit $status
