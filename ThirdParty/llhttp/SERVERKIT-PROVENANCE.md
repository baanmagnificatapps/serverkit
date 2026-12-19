# llhttp provenance

- Upstream: <https://github.com/nodejs/llhttp>
- Release: `v9.4.3`
- Release commit: `0e81579`
- Downloaded archive: `release/v9.4.3.tar.gz`
- Archive SHA-256: `1eb813c7437b31a87496a1cd3ed79f00746720f5e7e29c79b42c02cb69f36c39`
- License: MIT (`LICENSE-MIT`, `LICENSE`)
- ServerKit patches: none. The generated sources are vendored unmodified.

## Integration

The generated C sources (`include/llhttp.h`, `src/api.c`, `src/http.c`,
`src/llhttp.c`) are compiled directly into the private `llhttp`
static library, which is linked into `ServerKitHTTP`. No llhttp
symbol or type appears in a public ServerKit header.

All llhttp leniency flags remain disabled. ServerKit relies on the default
strict behavior for CRLF line endings, obsolete line folding, whitespace before
the header colon, duplicate `Content-Length`, `Transfer-Encoding` combined with
`Content-Length`, and invalid request-target characters. The wrapper adds the
ServerKit policy on top: byte and count limits, duplicate-header rejection,
visible-ASCII header values, Host validation, method allowlists, strict
request-target validation, HTTP/1.0 and HTTP/1.1 only, no `Transfer-Encoding`,
no `Expect`, and WebSocket-only upgrades.

The probe in `Tests/ParserCore/llhttp_strictness_test.c` records the upstream
behaviors ServerKit depends on. It must pass unchanged after every update.

## Vendored file hashes (SHA-256)

- `include/llhttp.h`: `5bc82fa51b19aa8bee7d921038393fbfc74e8cc9bae0844c2d82c102fb8cfd68`
- `src/api.c`: `0f8590206fe2f264db2825401b5fb856b979ee1363dc88b06f36dc9577afb941`
- `src/http.c`: `a1f2b23168f8e9b5bfa464c89027d3ca259fc649ae3d7e72bfff997d1aeb5d72`
- `src/llhttp.c`: `391e7c99912abf3b1c9dd8a9c85fdeaac2663e9fa55b6f3871154d16fef8b892`

## Update procedure

1. Review the upstream release notes, the Node.js security release notes, and
   every commit since the pinned release.
2. Download the release archive, verify and record its SHA-256, and replace the
   four generated files above together with the license files.
3. Record the new file hashes here.
4. Run `scripts/test-transport-cores.sh` (llhttp strictness probe and
   WebSocket codec tests) and the full ServerKit XCTest suite, including
   `SKHTTPServerSecurityTests`, plus `scripts/test-transport-smoke.sh`.

## Pin review status

This release was the reviewed pin used by the earlier RunKit transport and is
restored here from repository history. Upstream could not be reached from the
environment that performed the migration, so confirm that `v9.4.3` is still the
newest release without unaddressed security advisories before shipping.
