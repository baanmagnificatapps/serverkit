# ServerKit Security Audit Report

**Report ID:** SK-AUDIT-2026-12-18-01  
**Report status:** Final  
**Target:** ServerKit — Objective-C HTTP/WebSocket framework (project version 0.3.0)  
**Audited revision:** `c87a5d1cb277e30f810a440e482852f8569dcf40` (`main`, 4 commits ahead of `origin/main`)  
**Audit/testing window:** 2026-12-18 10:27–10:48 (Asia/Bangkok, UTC+07:00)  
**Report date:** 2026-12-18

## Audit metadata

| Field | Value |
| --- | --- |
| Performed by | DeepSeek Harness autonomous security/coding agent, session `lead` (AI) |
| LLM | `deepseek-flash` |
| LLM provider | `deepseek-official` |
| Reasoning effort | `max` |
| Human reviewer | None |
| Requested by | User of this local workspace session (name not supplied) |
| Host | macOS 27, Darwin 27.0.0, arm64 |
| Compiler/toolchain | Apple Clang 21.0.0 / Xcode 27.1; CMake 4.5.1; Homebrew LLVM/Clang 23.1.2 (libFuzzer) |
| Database | PostgreSQL 14.20 (Homebrew), loopback only |
| Test runtimes | Python 3.9; `html5lib` installed into a temporary Python path for HTML5 parsing verification |
| Repository state at audit start | `SECURITY.md` deleted in the working tree (uncommitted); no other source changes |
| Builds used | Out-of-tree CMake RelWithDebInfo build and a Debug + AddressSanitizer/UBSan build, plus sanitizer-instrumented libFuzzer binaries |
| Source changes made | None. The report is the only source-tree file added (build outputs are under ignored `build/` directories) |

> **Important scope note.** This is an AI-produced security assessment of a local repository. It is not a substitute for an independent human penetration test, a formal cryptographic review, or a review of the deployment environment. Times are in Asia/Bangkok (UTC+07:00). The findings at the audited revision may not apply to later commits.

## 1. Executive summary

ServerKit's built-in HTTP, routing, static-file, WebSocket, session, CSRF, MCP and database paths are substantially hardened. Across the project's unit/integration suite, an AddressSanitizer/UBSan build, roughly 40.6 million libFuzzer executions, 105 WebSocket conformance cases, 163 live black-box checks and 23 live PostgreSQL SQL-injection checks, I found:

- **No Critical or High-severity remotely exploitable defect** in the built-in HTTP parser, request router, session/CSRF handling, static-file server, or PostgreSQL parameter-binding path under the tested policies.
- **One known memory-safety vulnerability in a bundled dependency:** the vendored `yyjson` 0.12.0 is affected by GHSA-f4vc-345x-4mvm (integer truncation in the bigint digit-length check). The documented trigger requires a JSON numeric token larger than 4 GiB. ServerKit's built-in HTTP layer hard-caps request bodies (buffered and streaming) at 1 GiB, so this is **not reachable through the default HTTP path**; it remains a required dependency patch and a risk for custom transports or other consumers.
- **One concrete defense-in-depth bypass** in ViewKit's custom HTML context scanner. Browser-recognized legacy comment endings (`--!>` and abrupt `<!-->`) can cause the scanner to miss an inline `<script>` and allow dynamic template variables there. This requires trusted templates containing malformed/legacy markup, but it breaks the renderer's stated safety guarantee and can become XSS if such a template receives attacker-controlled values.
- **One timeout-scope discrepancy:** the documented `connectionTimeout` (“maximum total time to read one request”) is not carried into the body or streaming phases. Per-phase body/upload timeouts still bound the request.
- **Dependency/process issues:** `llhttp` is pinned to 9.4.3 while upstream is at 9.5.0; the working tree has an uncommitted deletion of `SECURITY.md`; there is no private disclosure channel; CI does not run the project's fuzzers or a full-sanitizer build; and the MCP JSON-Schema validator has an application-schema-dependent quadratic `uniqueItems` path.

**Overall residual risk: Low-to-moderate.** The core transport and data-access design held up well under adversarial testing. The highest-value actions are to upgrade `yyjson` to 0.13.0, fix the ViewKit context handling, reconcile the request-timeout control/documentation, and close the dependency-maintenance and CI gaps.

### Severity scale

| Rating | Meaning in this report |
| --- | --- |
| Critical | Remote, unauthenticated compromise (RCE or equivalent) under normal use |
| High | Serious confidentiality/integrity/availability impact reachable with ordinary configuration |
| Medium | Exploitable under meaningful preconditions; significant dependency or control defect |
| Low | Defense-in-depth weakness, configuration-dependent issue, or limited-impact control gap |
| Informational | Hardening, process, or documentation issue without a demonstrated exploit |

### Findings at a glance

| ID | Severity | Area | Finding |
| --- | --- | --- | --- |
| F-01 | **Medium** upstream (Low in ServerKit's built-in HTTP path) | Dependencies | `yyjson` 0.12.0 is affected by GHSA-f4vc-345x-4mvm; fixed in 0.13.0 |
| F-02 | **Low** | ViewKit | HTML context scanner bypass can allow inline executable script and dynamic values in executable contexts |
| F-03 | **Low** | HTTP transport | `connectionTimeout` does not cover the body/streaming phases as documented |
| F-04 | **Low** | Dependencies | `llhttp` 9.4.3 is two releases behind current v9.5.0; review/update required |
| F-05 | **Informational** | Governance | Security policy is deleted in the tested working tree and no private reporting channel is defined |

## 2. Scope, methodology, and limitations

### 2.1 Scope

In scope:

- `ServerKitCore`: C HTTP/1 parser, connection delegation, response framing, static-file reads, route index, inputs, uploads, WebSocket framing/reassembly, session-cookie crypto, PostgreSQL wrappers, worker/process helpers, and output queues.
- `ServerKitHTTP` and its Objective-C parser/transport/WebSocket adapters.
- `ServerKit`: application lifecycle, request/response objects, host/forwarded-header policy, routing, middleware (Origin, CSRF, rate limit), sessions, cookies, content decoding, logging, error handling, jobs, process manager, and PostgreSQL job store.
- `DatabaseKit` / `PostgresKit`: model SQL generation, identifier validation, libpq loading, connection-string validation, TLS requirements, transactions, pooling, and migration handling.
- `ViewKit`: template path handling, rendering, escaping, and context policy.
- `MCPKit` / `ServerKitMCP`: JSON-RPC surface, HTTP adapter, origin/media-type checks, tool schema validation, and execution timeouts.
- Build/deployment configuration and dependency provenance as relevant to security.

Out of scope: application code, the reverse proxy, GNUstep/libobjc2/libdispatch/OpenSSL/libpq internals beyond their ServerKit integration, kernel/OS hardening, and the CI runner.

### 2.2 Method

1. **Manual source review** of the primary attack surfaces, with emphasis on the C runtime added or changed in the audited commit (all 13 `ServerKitCore/*.c` files) and on authentication, path, routing, SQL, template and protocol boundaries.
2. **Clang static analyzer** over all `ServerKitCore/*.c` files and all 56 non-test Objective-C `.m` implementation files.
3. **Sanitizer builds**: full project built with AddressSanitizer and UBSan; full test suite and PostgreSQL integration suites run under them. Sanitizer-instrumented libFuzzer binaries were used for all fuzz targets.
4. **Fuzzing**:
   - existing project fuzz targets for the Objective-C HTTP parser, WebSocket frame codec and WebSocket reassembly codec;
   - independent targets added for the pure-C HTTP socket parser and a differential route-index-vs-naive-matcher check.
5. **Live black-box testing**: raw-socket HTTP requests against the transport fixture and a purpose-built `SKApplication` fixture, with a separate WebSocket upgrade/message harness and 105 RFC 6455-style conformance cases.
6. **SQL-injection testing** against an isolated local PostgreSQL database, including async and sync parameter binding, model save/update/delete, malicious identifiers, and durable-job store input.
7. **Dependency checks**: SHA-256 verification of the vendored `llhttp` files against `ThirdParty/llhttp/SERVERKIT-PROVENANCE.md`; version inspection and advisory review for `llhttp` and `yyjson`.

### 2.3 Limitations

- **macOS only.** The audited code targets Linux in production, but all runtime testing was on macOS (Apple clang/Foundation). Linux-specific code (GNUstep integration, OpenSSL session crypto, `SO_PEERCRED`, libdispatch specifics) was reviewed statically but not executed. Re-run the suite in the Linux CI/container before release.
- **Docker was unavailable**, so the optional Autobahn WebSocket suite was not run. The repository's 105-case Docker-free conformance harness was run and passed.
- **No remote PostgreSQL/TLS server was available.** Loopback PostgreSQL 14.20 was used; connection-string/TLS policy behavior was verified by the project's tests and source review, not a live remote TLS connection.
- **No >4 GiB `yyjson` proof of concept was executed**; F-01 is based on the upstream advisory, source diff, and ServerKit's hard body limits.
- No formal cryptographic proof, timing side-channel measurement, or human review was performed.
- AddressSanitizer leak detection was disabled for the test run. The memory-footprint test required disabling ASan's quarantine because the quarantine itself exceeded the test's 64 MiB threshold; details are in §6.2.
- Fuzzing was time-boxed. Absence of a crash in this campaign is not proof of absence of bugs.

## 3. Findings

### F-01 — Vendored `yyjson` 0.12.0 has a known stack-buffer overflow (GHSA-f4vc-345x-4mvm)

**Severity:** Medium upstream (CVSS v3 base 6.5 per GitHub advisory, CWE-190); Low effective reachability via ServerKit's built-in HTTP path.  
**Locations:** `ThirdParty/yyjson/yyjson.h:495-504` (version 0.12.0), `ThirdParty/yyjson/yyjson.c`, `Platform/SKJSON.m:51`, `ServerKit/SKRequest.m:90-98`, `ServerKitHTTP/SKHTTPTransportServer.m:64,70`.

**Advisory.** [GHSA-f4vc-345x-4mvm](https://github.com/ibireme/yyjson/security/advisories/GHSA-f4vc-345x-4mvm), published by the yyjson project:

- Affected versions: `<= 0.12.0`; fixed in `0.13.0` (commit [`d146b14`](https://github.com/ibireme/yyjson/commit/d146b14adf728e7cb20b56a193c9ba74dfd8a20a), 2026-09).
- On 64-bit systems, `bigint_set_buf()` stores the number's digit count in `u32`:
  `u32 dig_len_total = U64_SAFE_DIG + (u32)(sig_end - hdr) - has_dot;`
  A significand with more than `UINT32_MAX` digits wraps this length, bypasses the digit cap, and can later be accumulated into a fixed-size stack bigint without capacity checks. The advisory states this can cause an out-of-bounds stack write and a process crash; reliable code execution was not demonstrated.
- The advisory explicitly says exploitation requires a carefully constructed numeric token **larger than 4 GiB** and a conversion that enters the exact-rounding path. It has no assigned CVE at the time of this audit.

**ServerKit use.** `SKJSONObjectWithData` calls `yyjson_read(data.bytes, data.length, 0)` with flags `0`. It is reached automatically from `SKRequest` when a non-empty body has a `Content-Type` containing `application/json`. The server's configuration validation hard-caps both `maxRequestBodyBytes` and `maxStreamingRequestBodyBytes` at `1 GiB` (`ServerKitHTTP/SKHTTPTransportServer.m:64,70`), and the production profile uses 1 MiB/1 GiB. A >4 GiB numeric token cannot be delivered to the built-in JSON parser through the HTTP layer: the declared body is rejected (413) before the body is accepted.

The other yyjson number-parser fix in 0.13.0 (“uninitialized read when parsing numbers”, OSS-Fuzz #498706935) concerns zero-significand extension-number forms such as `0.e42`; ServerKit passes no extension flags, so those forms are not accepted by the parser. Writer/iterator/incremental-reader fixes in 0.13.0 are not reached by ServerKit's `yyjson_read(..., 0)` path; the core writer APIs used by `SKJSON` also do not expose attacker-controlled maximum lengths or counts.

**Impact in this repository.** The bundled library is vulnerable. The known trigger is blocked by the built-in HTTP 1 GiB ceiling, so I did not count this as a directly exploitable ServerKit issue. It becomes relevant if:

- an application replaces the built-in HTTP transport and passes a >4 GiB JSON body through `SKRequest`/`SKApplication`, or
- another code path feeds untrusted, arbitrarily large JSON into the internal `SKJSON` wrappers, or
- a future configuration change raises the ceiling.

**Recommendation (priority 1).** Replace `ThirdParty/yyjson` with 0.13.0, verify the public/internal API compatibility (`yyjson_read`, `yyjson_mut_*`, `yyjson_get_*`), record the new exact version/checksum, add a build-time or test-time `yyjson_version()` assertion, and keep the 1 GiB hard ceiling documented as a security invariant. Add yyjson to the SBOM/provenance material (the current SPDX file covers only llhttp).

---

### F-02 — ViewKit HTML-context scanner can be bypassed, allowing inline scripts and executable-context variables

**Severity:** Low (defense-in-depth bypass; template preconditions required).  
**Locations:** `ViewKit/VKFileTemplateRenderer.m:931-981` (context scanner), `:464-478` (inline-script check during output), `:947-952` (comment handling).

**Description.** ViewKit advertises that dynamic values are allowed only in HTML text and that inline executable scripts and dynamic directives in executable contexts are rejected. The implementation streams the template through a custom HTML scanner rather than a full HTML5 tokenizer. The scanner only leaves comment mode when it sees `-->` (`VKFileTemplateRenderer.m:947-952`). HTML5 browsers also end a comment at `--!>` and at abrupt comment closers such as `<!-->` (parse errors, but accepted for compatibility). If the scanner remains in comment mode through a `<script>` start tag and then encounters a literal `-->` later, it transitions to “text” while the browser is actually inside the script. Subsequent `{{...}}` expressions are then treated as HTML text and rendered.

**Reproduction (verified).** Template:

```html
<!--x--!><script>var a='--> {{a}}'; var b='{{b}}';</script>
```

Locals: `a` is a single backslash character (`\`); `b` is `;alert(document.domain)//`.

Renderer result: no error. Output:

```html
<!--x--!><script>var a='--> \'; var b=';alert(document.domain)//';</script>
```

The `html5lib` HTML5 parser reads a `<script>` element whose text is:

```javascript
var a='--> \'; var b=';alert(document.domain)//';
```

A JavaScript parser (verified with Node's `vm`) accepts this script and executes the `alert`. The scanner missed the inline script because it was still consuming the comment until the literal `-->` inside the script text. The normal ViewKit check for inline executable scripts is therefore bypassed.

A related parser mismatch: the scanner treats quotes inside unquoted attributes as attribute delimiters, unlike browsers. With a template such as

```html
<div data-user=Bob's><a href="javascript:alert(' > {{url}}">click</a>
```

the renderer accepted `{{url}}` with no error and emitted it inside the browser-visible `href` attribute. That variant requires both malformed quoting and a dangerous URL/attribute context, but it is the same root cause.

**Impact.** A template containing both a legacy/malformed comment terminator and an inline script can pass the renderer's safety check. If attacker-controlled locals are interpolated there, the result is cross-site scripting. Since templates are trusted application code and the documentation already forbids inline scripts and dynamic attributes, direct remote exploitation requires an existing unsafe template pattern; I therefore rate this Low rather than High. The renderer's automatic protection is nevertheless not reliable for malformed templates, and the security documentation should not promise it without qualification.

**Recommendation (priority 1).** Do not rely on a minimal HTML scanner for a security boundary. Either use a standards-compliant HTML5 tokenizer to determine context, or:

- handle all HTML5 comment-end forms (`--!>`, `<!-->`, `<!--->`) and reject templates containing ambiguous legacy comment constructs;
- detect inline scripts in a separate pre-pass over the whole template, independent of scanner state;
- apply strict rules for raw-text elements (`script`, `style`, `textarea`, `title`, etc.) and browser attribute quoting;
- add regression tests for the cases above and for HTML5-vs-scanner differentials.

CSP at the deployment layer is useful defense in depth but does not fix the renderer's context guarantee.

---

### F-03 — `connectionTimeout` is not enforced across the body/streaming phases

**Severity:** Low.  
**Locations:** `ServerKitHTTP/SKHTTPServerConfiguration.h:95-97` (documented as “maximum total time to read one request”), `ServerKitCore/connection.c:12-32`, `ServerKitCore/transport.c:246-250`.

**Description.** The documented `connectionTimeout` is implemented only in the head phase:

- `sk_enter(..., SKHTTPConnectionPhaseHead, ...)` sets `SKHTTPDeadlineConnection` (`connection.c:16`).
- Every phase change starts by resetting all deadlines to infinity (`connection.c:8`).
- The Admission, Body and Streaming cases do not set `SKHTTPDeadlineConnection` again.

A request that completes its headers quickly starts a new `requestBodyTimeout` clock and loses the original connection-wide deadline. The `sk_expiration` check for body phases still tests the now-infinite connection deadline, so it can never fire there.

**Live reproduction.** A transport fixture configured with `connectionTimeout=0.5`, `requestHeaderTimeout=5.0`, `requestBodyTimeout=2.0`:

- Slow header: connection closed at 0.50 s with `HTTP/1.1 408 Request Timeout`.
- Complete headers, then one body byte of a declared 4-byte body: connection closed at **2.0 s** with `408`, not at the configured 0.5 s connection limit.

**Impact.** If an application relies on `connectionTimeout` as a total slow-request cap, a slow-body (or slow-upload) client can occupy a connection beyond it, subject only to `requestBodyTimeout`, `uploadReceiveIdleTimeout`/`uploadReceiveTotalTimeout`, and the reverse proxy's limits. This is a limited denial-of-service/control mismatch, not a confidentiality or integrity issue. The default/production body timeouts are themselves finite.

**Recommendation (priority 2).** Either preserve the connection deadline when transitioning out of the head phase (compute the remaining connection-budget and apply it throughout Admission/Body/Streaming), or rename/re-document the setting as a header-read timeout. Add a test that sets `connectionTimeout` below `requestBodyTimeout` and asserts the documented total-time behavior.

---

### F-04 — `llhttp` is pinned two releases behind upstream

**Severity:** Low (dependency currency; no exploit path found).  
**Locations:** `ThirdParty/llhttp/include/llhttp.h:5-7` (9.4.3), `ThirdParty/llhttp/SERVERKIT-PROVENANCE.md:52-53` (pin-review warning), `.github/workflows/linux.yml`.

**Description.** The vendored `llhttp` is 9.4.3. Upstream has released:

- [`v9.4.4`](https://github.com/nodejs/llhttp/releases/tag/release%2Fv9.4.4) (2026-11-13): method classification/perf/tooling changes; no security fix was identified in its release notes.
- [`v9.5.0`](https://github.com/nodejs/llhttp/releases/tag/release%2Fv9.5.0) (2026-12-03): includes stricter parsing changes such as requiring CR before LF in HTTP/0.9 request lines and handling tabs around `Transfer-Encoding`, plus a `Connection` directive fix.

The provenance file itself says upstream could not be reached during the migration and explicitly instructs the maintainer to confirm that 9.4.3 is still the newest release without unaddressed advisories before shipping. That check is now overdue.

**ServerKit-specific analysis.** No ServerKit-exploitable vulnerability was found:

- The four vendored llhttp files match the SHA-256 values in `SERVERKIT-PROVENANCE.md` (verified with `shasum -a 256`).
- ServerKit rejects every `Transfer-Encoding` header before framing, rejects HTTP/0.9 (live `GET /\r\n` returned 400), and uses a token-aware `Connection` parser.
- The Node.js advisory CVE-2026-123864 (`llhttp_execute` re-entered from a Node `on_body` callback leading to use-after-free) is tied to Node's TLS/socket re-entrancy. ServerKit's parser callbacks deliver body bytes into transport bookkeeping and do not invoke application code or re-enter `llhttp_execute`; no re-entrant path was found.

**Recommendation (priority 2).** Review `v9.4.4` and `v9.5.0`, update the vendored generated files and recorded hashes, and rerun the parser strictness, fuzz and conformance suites. Treat this as routine dependency maintenance, not as a confirmed vulnerability in ServerKit.

---

### F-05 — Security policy/disclosure state (informational)

**Severity:** Informational (governance).  
**Locations:** working tree `git status` (`D SECURITY.md`), `README.md:118`, `docs/http-transport.md:122`, security-policy text in the repository history.

**Description.** At audit start, the working tree contained an uncommitted deletion of `SECURITY.md`, while `README.md` and `docs/http-transport.md` still referenced it. The file exists at the audited commit (`HEAD`) and contains a comprehensive policy, but even at `HEAD` it defers “a private vulnerability reporting channel” and continuous fuzzing/sanitizer CI to before a public 1.0 release; no contact or reporting address was defined.

**Impact.** Users of the current tree get broken security-policy links and no documented private disclosure route. No code-level security impact was demonstrated.

**Recommendation (priority 2).** Restore and commit an up-to-date policy, include a reporting channel (e.g. a monitored security email and/or GitHub private vulnerability reporting), and link it from the README and runtime docs. If the deletion is intentional, remove or update all stale references instead.

## 4. Hardening observations

These are not counted as vulnerabilities because they require a specific application configuration or miss an exploitability precondition.

### H-01 — MCP schema validation can be CPU-amplified by `uniqueItems`

`MCPKit/MCPServer.m:203-212` validates `uniqueItems` with an all-pairs `isEqual:` loop. The tool schema is application-provided. If a tool enables `uniqueItems` but omits `maxItems`, a client can submit a large array of distinct scalar values; validation time grows quadratically before the tool handler or its timeout starts.

Measured directly against `MCPServer` using a schema with an unbounded array of integers:

| Array length | Validation time |
| ---: | ---: |
| 1,000 | 0.051 s |
| 3,000 | 0.251 s |
| 5,000 | 0.662 s |

With the production HTTP body limit (1 MiB) an array of roughly 100,000 small integers can still fit; extrapolated O(n²) cost is minutes. The docs correctly tell tool authors to use strict schemas with bounded arrays (`docs/mcp.md`), so this depends on schema configuration. Recommended hardenings: enforce a global argument-size/element/work budget in the validator, use hash-based uniqueness, and add a safe default `maxItems` for `uniqueItems` schemas.

### H-02 — CI, fuzzing and dependency monitoring gaps

The Linux workflow (`.github/workflows/linux.yml`) runs unit/integration tests and the transport core sanitizer/CoreTests via `scripts/test-linux.sh`, including a generated-app SDK test. It does **not** run the repository's libFuzzer targets, a full-project ASan/UBSan suite, the Autobahn suite, dependency vulnerability scanning, or SBOM update checks. The `actions/checkout@v4` action and the base image tag are not SHA/digest pinned.

The project's own `SECURITY.md` (at `HEAD`) states that before public 1.0 it should run transport fuzzers continuously in CI, add sanitizer CI, and add dependency monitoring. This audit demonstrated those jobs are useful: the full ASan/UBSan suite and ~40.6M fuzz executions completed successfully when run manually. Add scheduled/blocking CI jobs and pin third-party build inputs.

### H-03 — Application-level responsibilities are security-critical and easy to miss

These behaviors are documented and tested, but should be repeated in deployment reviews:

- **WebSocket upgrades bypass the HTTP middleware pipeline.** Authentication, authorization and Origin checks for WebSockets must be implemented in `onUpgrade` (and `webSocketOriginPolicy` for browser clients). A global HTTP authentication middleware does not protect a WebSocket route.
- **Route middleware is selected by the winning route.** A more-specific literal route does not inherit middleware from a parameterized sibling. Use `serverkit routes` to inspect the chosen middleware chain when adding overlapping routes.
- **Host validation is not authentication.** `allowedHosts` only constrains the Host value. It does not restrict clients or replace authentication.
- **CSRF, Origin and rate-limit middleware are opt-in.** Applications must install the appropriate protections. The rate limiter is per process and is multiplied by the worker count; enforce shared limits at the reverse proxy.
- **DatabaseKit's raw SQL API is intentionally unsafe.** `execute:` accepts arbitrary SQL text; user-derived values must be passed as parameters. The model-context helper validates identifiers and parameterizes values, but application-written SQL strings are trusted code.
- **Static roots are trusted content.** ViewKit/static-server HTML can execute active content from the same origin. Apply CSP/nosniff at the application or proxy and do not expose user-uploaded content from the static root.

### H-04 — No automatic browser security headers

Responses do not add CSP, HSTS, `X-Content-Type-Options: nosniff`, or `Referrer-Policy` globally (the MCP adapter adds `Cache-Control`/`nosniff`). TLS is terminated at the reverse proxy. Add security headers at the proxy or in application middleware for HTML endpoints; HSTS must be set at the TLS terminator.

## 5. Verified security controls

The following controls were tested and held. This is not an exhaustive proof, but it represents the principal attack terms.

| Area | What was tested | Result |
| --- | --- | --- |
| HTTP framing / request smuggling | `Content-Length` + `Transfer-Encoding`, duplicate `Content-Length`, duplicate `Host`, TE with/without whitespace, `Expect`, `CONNECT`, absolute-form target, `OPTIONS *`, obs-fold, bare LF, whitespace before colon, conflicting/invalid hosts, HTTP/0.9, HTTP/2.0, HTTP/1.2, pipelined requests | All rejected with 400/505/501/417/405 or closed; pipelined second request not served; no smuggling bypass found |
| Path validation / canonicalization | Raw and percent-encoded `.`/`..`, encoded slash/backslash, nested (`%252e`) escapes, encoded NUL/DEL/C1 controls, invalid UTF-8, double slash, fragments, backslashes, oversized targets | Rejected before routing/middleware; accepted encoded Unicode/space/literal-percent paths behaved correctly |
| Static files | Direct traversal, encoded traversal, hidden files/components, symlink to outside root, symlink to hidden target, public in-root symlink, dotted names, literal percent, FIFO/oversized files | Outside/hidden targets denied (404); traversal rejected; valid in-root files/symlinks served; no secret content leaked |
| Host / proxy handling | Allowed/uppercase/trailing-dot/port Host values, disallowed Hosts, missing Host, duplicate Host, comma injection, trusted/untrusted forwarded headers | Wrong Host rejected with 421/400; authorized Host with port accepted; forwarded headers ignored unless remote is trusted |
| Origin parsing | 31 live WebSocket upgrade `Origin` values, including userinfo, fragments, commas, `null`, ports, whitespace, percent-encoding and backslashes | No confusion bypass found: only values normalizing to the allowed origin or same origin were accepted (plus whitespace/empty-port variants and an empty header treated as absent); userinfo, comma-list, `null`, alternate-host and encoded-delimiter forms were rejected |
| Authentication middleware / routing | Direct protected route, trailing slash, percent-encoded path, wrong method, `X-HTTP-Method-Override`, missing/invalid bearer token | 401 without token, 200 with token; path/method variants did not bypass |
| CSRF | No token, cookie only, header only, matching cookie+header, wrong header; cookie attributes | 403 unless both tokens match; `Secure`, `SameSite=Strict`, expected cookie layout |
| Session cookies | Issue, read, tamper one tag character, invalid cookie handling, attributes | Tamper rejected, session treated empty, deletion cookie issued; `Secure`, `HttpOnly`, `Strict`, `Path=/` |
| WebSocket | 105 framing/ping-pong/RSV/opcode/fragmentation/UTF-8/close/handshake cases; live auth and Origin enforcement; version/key checks; fuzzing | 105/105 conformance; no framing or auth bypass; unauthenticated/evil-Origin upgrades rejected; valid upgrade 101 and echoed message |
| MCP transport/core | Project tests plus source review: supplied-Origin checks, JSON media type/Accept/protocol-version checks, JSON-RPC request IDs, notification handling, tool schema validation, one-shot completion/timeouts | Tests passed; supplied origins are rejected by default; authentication remains an application requirement |
| JSON / errors | Malformed JSON body in a JSON request, valid JSON with SQL/HTML-like data, handler-thrown exception | Malformed JSON 400 before handler; values preserved as data; exception 500 body opaque, no stack/exception detail |
| PostgreSQL injection | Sync and async parameters, `SELECT $1`, model save/update/delete with `'; DROP TABLE ...`, malicious table and column identifiers, job store queue/job names containing SQL fragments | Values stored/returned literally; tables survived; all malicious identifiers rejected before SQL; job store inputs stored literally |
| Resource limits | Connection cap (70 idle connections), target 414, header count/bytes 431, body 413, truncated streaming body 400, slow header 408, live mutation storm | Limits enforced; overloaded connection attempt returned 503; process survived mutation storm and continued serving |
| Session cookie cryptography (design review) | AES-256-CBC + HMAC-SHA256, separate derived keys, encrypt-then-MAC, name/expiry authenticated, strict base64url decode, limits, constant-time tag/token comparisons, CSPRNG use | No weakness found in code review or tamper tests; no padding oracle exposed |
| Hardcoded secrets / randomness | Source grep for literal credentials/keys; randomness call review | No hardcoded secrets found; `arc4random_buf`/`RAND_bytes` used for tokens, IVs and jitter |
| Dependency integrity | SHA-256 of four llhttp files vs provenance | All four match exactly |
| SQL identifier validation | Model table names/columns with dots, quotes, semicolons and whitespace | Only quoted, identifier-safe values accepted; qualified names limited to two segments |

## 6. Test and static-analysis evidence

### 6.1 Builds and baseline suites

- CMake configure/build: successful (`build/audit`, `build/asan`).
- Non-PostgreSQL full suite: **33/33 tests passed** (`ctest --test-dir build/audit -LE postgres --output-on-failure`).
- PostgreSQL integration suite: **4/4 tests passed** with `SK_REQUIRE_POSTGRES=1` and an explicit host-qualified local URL.
  - The async connection API intentionally requires an explicit host; a hostless URL (`postgres:///db`) is rejected at construction. Using `postgres://127.0.0.1:5432/db` tested all four Postgres suites successfully. This is an API precondition, not a finding.
- WebSocket conformance: **105 cases, 0 failed** (`Tests/Fixtures/websocket-conformance.py`, 2026-12-18).
- Transport core unit tests: llhttp strictness **22 checks, 0 failures**; WebSocket frame codec **133 checks, 0 failures** under ASan/UBSan.

### 6.2 Sanitizer results

A Debug build with AddressSanitizer and UBSan was compiled for the full project:

- First full run (default ASan quarantine): 32/33 suites passed. The only failure was the intentional 200 MB x 2 streaming memory-footprint assertion in `SKHTTPServerSecurityTests` — ASan's quarantine raised the measured peak delta to 385,368,304 bytes (about 367.5 MiB) and the test's own 64 MiB threshold was exceeded. No sanitizer error was reported.
- Re-run with `ASAN_OPTIONS=quarantine_size_mb=0:thread_local_quarantine_size_kb=0`: **33/33 non-PostgreSQL suites passed**, and **4/4 PostgreSQL suites passed** under ASan/UBSan.
- No ASan/UBSan findings were emitted in any suite.
- The project's transport core test script also passed under ASan/UBSan (22 + 133 checks).

### 6.3 Fuzzing

All targets used libFuzzer with AddressSanitizer and UBSan (`-fsanitize=fuzzer,address,undefined`, no recovery). The project's seed corpus was used where applicable.

| Target | Target origin | Duration | Executions | Result |
| --- | --- | ---: | ---: | --- |
| C HTTP parser core (`sk_parser` plus chunking-differential harness) | Independent audit target | 241 s | 9,644,506 | No crash or invariant failure |
| Objective-C HTTP parser/wrapper (`Tests/Fuzz/fuzz_http_request_parser.m`) | Project target | 181 s | 7,458,940 | No crash or invariant failure |
| WebSocket frame parser (`Tests/Fuzz/fuzz_websocket_frame.c`) | Project target | 151 s | 6,205,984 | No crash |
| Route index vs naive matcher (`sk_routes_find` differential) | Independent audit target | 151 s | 16,716,172 | No mismatch or crash |
| WebSocket codec / reassembly (`Tests/Fuzz/fuzz_websocket_codec.m`) | Project target | 151 s | 620,392 | No crash |
| **Total** | | **~14.5 min** | **40,645,994** | **No memory-safety findings** |

The initial C-parser harness run stopped on a status-only invariant (`400` vs `414/431` depending on input segmentation), the same documented divergence the project's own fuzzer already allows. The harness was aligned with the project's invariant; the finding was not a memory-safety issue.

The route differential target built random route tables, compared `sk_routes_find` to brute-force `sk_pattern_matches`, and checked parameter captures. No precedence or capture discrepancy was found in ~16.7 million executions.

### 6.4 Live black-box tests

A purpose-built `SKApplication` fixture exercised the public APIs over loopback TCP:

- Host authorization, host with port/trailing dot/case, rejected Host, duplicate Host.
- Query decoding, malformed JSON rejection, valid JSON/SQL-like/HTML-like data.
- Reserved secret paths, `.well-known` exception.
- Static files, symlinks, hidden targets, traversal, literal-percent names.
- Route-scoped bearer auth, trailing slash, percent-encoded path, wrong method, override header.
- Double-submit CSRF (missing, cookie only, header only, matching, wrong).
- Session issue/read/tamper, deletion cookie, cookie attributes.
- Opaque 500 error handling, no `Server` header.
- Streaming upload (100 kB), wrong media type, missing length, truncated body.
- Slow-header timeout.
- WebSocket handshake: no auth, disallowed Origin, bad version, non-canonical key, valid upgrade/echo, no-Origin non-browser client, query string.

Result: **163/163 checks passed** (95 application checks and 68 transport checks). A separate live WebSocket conformance run passed **105/105** cases.

### 6.5 SQL-injection evidence

An isolated local PostgreSQL database was created for the audit and dropped afterward. The harness performed **23 checks**, all passing:

- `SELECT $1::text` via sync libpq preserved an injection payload exactly; the table used to hold it survived.
- The async `PGKAsyncConnection` path preserved the same payload via `PQsendQueryParams`.
- `DBKModelContext` save/update/delete stored and returned SQL-injection strings literally; no `DROP`/`TRUNCATE` executed.
- Malicious table names and column names in model metadata were rejected by identifier validation before SQL execution; tables survived.
- `SKPostgresJobStore` enqueued/claimed/completed jobs with SQL-like queue names, job names and arguments; tables survived and payloads were preserved.
- The trusted `executeScript:` API was separately confirmed to permit multiple statements, contrasting with the parameterized value APIs.

### 6.6 Static analysis

`clang --analyze` was run with the following reach:

- all 13 `ServerKitCore/*.c` files;
- all 56 non-test Objective-C `.m` files across `ServerKitHTTP`, `ServerKit`, `DatabaseKit`, `PostgresKit`, `Platform`, `ViewKit`, `MCPKit`, `ServerKitMCP`, `ServerKitTesting`.

Four diagnostics were produced; all were manually triaged as false positives or non-reachable robustness concerns:

| Diagnostic | Assessment |
| --- | --- |
| `ServerKitCore/output.c:120` possible null dereference after `sendmsg` | False positive: the write loop only pops segments accounting for at most the bytes `sendmsg` reported; once `left` reaches zero the buffer cannot be empty before the loop condition re-check. Output unit tests and fuzzing did not reproduce. |
| `ThirdParty/yyjson/yyjson.h:4981` possible null `yyjson_val` | False positive: the `yyjson_mut_is_arr` macro/function in the same header returns false for `NULL`; the analyzer did not propagate that null check. |
| `MCPKit/MCPServer.m:373` `containsObject:nil` | No publicly reachable path: the caller validates `protocolVersion` as a non-empty string before dispatch. Still, a defensive nil check would be clearer. |
| `ServerKit/SKContent.m:432` `addObject:nil` | False positive in the depth-limit path: `decodeValue:...` returns `NO` when it returns without writing `*value`, so the failure is handled before the array add. |

No additional high-confidence memory-safety defects were reported by the analyzer.

## 7. Prioritized recommendations

| Priority | Recommendation | Reference |
| --- | --- | --- |
| P1 | Upgrade vendored `yyjson` 0.12.0 to 0.13.0, record checksum/SBOM, add a version assertion; preserve the 1 GiB body hard ceiling | F-01 |
| P1 | Replace or harden ViewKit's HTML context scanner (HTML5 comment endings, raw-text elements, attribute quoting); add the provided reproductions as regression tests | F-02 |
| P2 | Make `connectionTimeout` a true request-wide budget or re-document it and rename it to avoid a false security assumption; add a `connectionTimeout < requestBodyTimeout` test | F-03 |
| P2 | Review and update `llhttp` to v9.5.0 (or a later reviewed version), regenerate provenance hashes, rerun parser strictness, fuzzing and conformance tests | F-04 |
| P2 | Restore/commit `SECURITY.md`, define a private disclosure channel, and fix all README/docs references | F-05 |
| P2 | Add permanent CI jobs for full-suite ASan/UBSan, scheduled libFuzzer runs, dependency/vulnerability scanning, and Autobahn; pin GitHub Actions and base images by digest/SHA | H-02 |
| P3 | Add MCP validator limits/global work bounds and hash-based `uniqueItems`; retain the docs' requirement for bounded schemas | H-01 |
| P3 | Add default security headers (CSP where appropriate, `nosniff`, `Referrer-Policy`) via application middleware or document the proxy requirement; ensure TLS/HSTS at the proxy | H-04 |
| P3 | Re-run the audit/test matrix on Linux (GNUstep/OpenSSL/libdispatch) and with a remote TLS PostgreSQL deployment before release | Scope/limitations |

## 8. Conclusions

The audited revision is in good security shape for an embedded HTTP framework. The parser policy, path handling, query separation, SQL parameterization, session-cookie construction and WebSocket codec all survived focused adversarial testing and large-scale fuzzing. The design deliberately relies on a reverse proxy for TLS, rate limiting and shared quotas, and on application middleware for authentication and CSRF; those assumptions are documented and should be verified during deployment.

The two areas that should block a security sign-off are:

1. **The known memory-safety defect in the vendored JSON parser (yyjson 0.12.0).** Even though the built-in HTTP 1 GiB limit currently blocks the documented >4 GiB trigger, shipping the exact affected version is avoidable and creates risk for custom transports, future limit changes, and downstream SDK users. Upgrading to 0.13.0 is a small, high-value fix.
2. **The ViewKit context-scanner bypass.** It is a clear failure of the renderer's own safety guarantee. The precondition (malformed/legacy template markup) makes direct exploitation unlikely, but the fix is important for applications that treat ViewKit's rejection as a guardrail.

No evidence was found of request smuggling, path traversal, SQL injection, session forgery, authentication-middleware bypass, WebSocket framing/memory corruption, or secret disclosure in the tested built-in paths. The remaining findings are low-impact control, dependency-maintenance and process improvements.

---

**Prepared by:** DeepSeek Harness autonomous agent (`lead`), model `deepseek-flash`, provider `deepseek-official`, reasoning effort `max`.  
**Date/time:** 2026-12-18, Asia/Bangkok (UTC+07:00).  
**Method summary:** source review, clang static analysis, full ASan/UBSan test runs, 40.6M fuzz executions, 163 live HTTP/app checks, 105 WebSocket conformance cases, 23 PostgreSQL SQL-injection checks.  
**Report version:** 1.0 (final).

*This report is an AI-generated security assessment and should be reviewed by a qualified human before being used as the sole basis for a release or deployment decision.*
