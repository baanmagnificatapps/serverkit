# Third-party notices

## llhttp

ServerKitHTTP includes an unmodified copy of the generated C sources of
llhttp from the Node.js project, compiled into a private static library linked
into `ServerKitHTTP`. llhttp is licensed under the MIT License. The
complete license text is included in binary packages as `LICENSES/llhttp.txt`
and retained in the source tree as `ThirdParty/llhttp/LICENSE-MIT`.

The exact upstream release, archive checksum, per-file hashes, and update
procedure are recorded in `ThirdParty/llhttp/SERVERKIT-PROVENANCE.md`. The SPDX
2.3 package record is `ThirdParty/llhttp/SBOM.spdx.json`.

The WebSocket handshake uses OpenSSL to compute the RFC 6455 accept value.

## Linux system dependencies

The Linux build dynamically links GNUstep Base, libobjc2, libdispatch,
and OpenSSL. PostgreSQL support loads libpq at runtime. Install
these separately from the ServerKit SDK. The toolchain image contains
its own runtime dependencies and is intended for local builds and CI.

## yyjson 0.13.0

The C JSON reader and writer in ThirdParty/yyjson are distributed under the
MIT license included there. The files are from the upstream 0.13.0 release
(https://github.com/ibireme/yyjson/releases/tag/0.13.0), which fixes
GHSA-f4vc-345x-4mvm. The vendored files match `src/yyjson.c` and
`src/yyjson.h` at that tag byte for byte:

- `yyjson.c` SHA-256 d2d58ef0a3b2267862dc363832c4f3185fd375aea933d5d3419d1a940d6ece2e
- `yyjson.h` SHA-256 ef803cda5c06b8962face6dfa39c3284b3bcf3e73f4d7317664690cc779679ca
