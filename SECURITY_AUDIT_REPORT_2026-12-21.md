# ServerKit Security Audit Report — Linux epoll follow-up

**Report ID:** SK-AUDIT-2026-12-21-01  
**Report status:** Final  
**Target:** ServerKit — Objective-C HTTP/WebSocket framework (project version 0.6.0)  
**Audited revision:** `5c57095eb1453be2cf2c8d5f338f50f2feb53e66` (`main`, two commits after `v0.6.0`), with the uncommitted release/APT work described below  
**Audit/testing window:** 2026-12-21 11:06–11:52 (Asia/Bangkok, UTC+07:00)  
**Report date:** 2026-12-21  
**Previous report:** SK-AUDIT-2026-12-18-01 ([SECURITY_AUDIT_REPORT.md](SECURITY_AUDIT_REPORT.md))

## Audit metadata

| Field | Value |
| --- | --- |
| Performed by | DeepSeek Harness autonomous security/coding agent, session `lead` (AI) |
| LLM | DeepSeek Flash (`deepseek-flash`) |
| LLM provider | `deepseek-official` |
| Reasoning effort | `max` |
| Human reviewer | None |
| Requested by | User of this local workspace session (name not supplied) |
| Host | macOS 27, Darwin 27.0.0, arm64 |
| Linux test host | Hetzner VM `baan-magnificat-apps-central-server`; Ubuntu 26.04.1 LTS; Linux 7.0.0-44-generic x86_64; 2 vCPU; 3.7 GiB RAM |
| Compiler/toolchain | User-provisioned Swift 6.0.3 toolchain with Clang 17.0.0; CMake 4.2.3; GNUstep Base 1.31.1, tools-make 2.9.2, libobjc2 2.2.1; libdispatch/BlocksRuntime from Swift 6.0.3; ICU; system libcurl 8.18.0 |
| Database | Isolated user-owned PostgreSQL 16.16 cluster, loopback only; psql 19 client |
| Repository state at audit start | `HEAD` at `5c57095`; modified `.github/workflows/release.yml`, `docs/releases.md`, `release.sh`, `scripts/test-release.sh`; untracked `Deployment/APT/`; no `SECURITY.md` at `HEAD` |
| Builds used | Out-of-tree CMake RelWithDebInfo build; Debug AddressSanitizer/UBSan build; sanitizer-instrumented libFuzzer binaries; installed SDK used for independent fixtures |
| Source changes made | Added this report and updated `security_log.md`. No product source was changed by this audit. Test fixtures and logs are under the VM's `~/serverkit-audit` directory |

> **Important scope note.** This is an AI-produced security assessment of a local repository and a remote test VM. It is not a substitute for an independent human penetration test, a formal cryptographic review, or a review of the deployment environment. Times are in Asia/Bangkok (UTC+07:00). Findings apply to the audited revision and working tree described above, not to later commits. The auditor had no `sudo` access on the VM and provisioned the Linux toolchain and PostgreSQL cluster entirely as the login user.

## 1. Executive summary

This was the second security audit of ServerKit. It focused on the new Linux `epoll` event loop, the parser-reuse and routing optimizations, the new outbound HTTP client, and the new developer tooling, while re-running the full HTTP/WebSocket/application/database suites on Linux with `epoll` selected. All runtime work was performed on the Hetzner VM.

I found **no new Critical, High, Medium or Low severity vulnerability** in the new epoll loop, parser reuse, header snapshot, lazy routing, outbound client or developer tooling. The strongest results were:

- The epoll transport was confirmed active at runtime (`http_started ... transport="epoll"` and `eventpoll`/`eventfd` descriptors in `/proc`), not merely selected in configuration.
- The complete CTest suite passed **46/46** in the default build, **46/46** with `SERVERKIT_HTTP_TRANSPORT=epoll` forced for every test, and **46/46** under AddressSanitizer and UBSan with epoll selected.
- The strict PostgreSQL integration suites passed **4/4** with `SK_REQUIRE_POSTGRES=1` (no skipped cases).
- About **5.56 million** sanitizer-instrumented libFuzzer executions across the three project fuzz targets produced no crash or invariant failure.
- An independent epoll fixture passed **48/48** live checks and **4,914/4,914** concurrent keep-alive, churn, abrupt-close and pipelining/backpressure checks under ASan/UBSan. Its descriptor count was unchanged after stress (16 → 16), and it shut down cleanly.
- The multi-worker epoll transport passed three SIGHUP rolling-replacement cycles with two workers; each replacement worker reported epoll enabled and the supervisor exited with status 0 and no remaining workers.
- The project's 105-case WebSocket conformance suite passed **105/105** with the echo server using epoll.
- The pure-C epoll core test passed under ThreadSanitizer, and Clang's static analyzer reported no diagnostics for the changed/added source files after matching the build flags.

The two prior priority-1 remediation items were verified fixed:

- **F-01 (yyjson 0.12.0 / GHSA-f4vc-345x-4mvm): fixed.** The vendored library is 0.13.0, both vendored files match the hashes in `THIRD_PARTY_NOTICES.md`, and `ThirdParty/yyjson/SBOM.spdx.json` is present.
- **F-02 (ViewKit HTML context scanner): fixed.** The regression suite now contains the exact legacy/abrupt comment payloads from the prior audit plus additional variants, and all ViewKit tests pass.

The remaining open items are unchanged from the previous report, with F-03 independently reproduced on Linux/epoll:

- **F-03 (Low, open):** `connectionTimeout` still does not cover the body or streaming phases. With `connectionTimeout=0.5`, `requestHeaderTimeout=5.0` and `requestBodyTimeout=2.0`, a slow header timed out at **0.503 s**, while a completed header followed by a slow body timed out at **2.003 s**.
- **F-04 (Low, open):** `llhttp` is still pinned to 9.4.3; the project's provenance file still instructs the maintainer to confirm that the pin is current and unaffected by advisories.
- **F-05 (Informational, open):** no security policy or private vulnerability-reporting channel is present, and `docs/http-transport.md:162` still references the absent `SECURITY.md`.

Hardening observations H-01 (MCP `uniqueItems` cost), H-02 (CI/fuzzing/dependency monitoring and unpinned inputs) and H-04 (no automatic browser security headers) remain open. H-03 (application-level security responsibilities) is now substantially addressed by the production-security sections and checklist in `developer_documentation.md`. A new hardening observation, **H-05**, records that the new outbound `SKHTTPClient` is SSRF-capable for untrusted URLs and has no destination policy; this is an application-responsibility/documentation issue, not a demonstrated client vulnerability.

**Overall residual risk: Low.** No defect was found that would block continued use of the opt-in epoll transport. The remaining work is ordinary maintenance, timeout-control alignment, disclosure policy and CI hardening.

### Severity scale

| Rating | Meaning in this report |
| --- | --- |
| Critical | Remote, unauthenticated compromise (RCE or equivalent) under normal use |
| High | Serious confidentiality/integrity/availability impact reachable with ordinary configuration |
| Medium | Exploitable under meaningful preconditions; significant dependency or control defect |
| Low | Defense-in-depth weakness, configuration-dependent issue, or limited-impact control gap |
| Informational | Hardening, process, or documentation issue without a demonstrated exploit |

### Findings at a glance

Carried-forward findings retain their original IDs. No new F-xx was assigned.

| ID | Status | Severity | Area | Finding |
| --- | --- | --- | --- | --- |
| F-01 | Fixed (verified) | Medium upstream / Low in ServerKit's built-in HTTP path | Dependencies | `yyjson` is 0.13.0 with matching hashes and an SPDX 2.3 inventory |
| F-02 | Fixed (verified) | Low | ViewKit | HTML5 context scanner rewritten; prior bypass payloads are regression tests |
| F-03 | Open (reproduced) | Low | HTTP transport | `connectionTimeout` does not cover body or streaming phases as documented |
| F-04 | Open | Low | Dependencies | `llhttp` 9.4.3 pin still needs review/update |
| F-05 | Open | Informational | Governance | No security policy/private reporting channel; stale docs reference |
| — | No new | — | Entire changed stack | No new Critical, High, Medium or Low defect found |

### Hardening at a glance

| ID | Status | Subject |
| --- | --- | --- |
| H-01 | Open | MCP `uniqueItems` validation can be CPU-amplified |
| H-02 | Open | CI/fuzzing/dependency-monitoring gaps; GitHub Actions and base images not digest-pinned |
| H-03 | Addressed in documentation | Application-level security responsibilities now have a production requirements section and checklist |
| H-04 | Open | No automatic CSP/HSTS/nosniff/Referrer-Policy headers |
| H-05 | New | The new outbound `SKHTTPClient` has no destination policy and must not receive untrusted URLs without caller validation |

## 2. Scope, methodology, and limitations

### 2.1 Scope

In scope:

- All code changed since the previous audit `c87a5d1..5c57095`, with emphasis on the new Linux epoll loop:
  - `ServerKitHTTP/Linux/SKEpoll.c`, `SKEpoll.h`, `SKHTTPEventLoop.h`, and `SKHTTPEventLoop.m`;
  - epoll integration in `ServerKitHTTP/SKHTTPTransportConnection.m` and `SKHTTPTransportServer.m`, plus `SKHTTPServerConfiguration` and `SKConfiguration`;
  - parser reuse, the detached header snapshot, lazy request-head construction, and `SKHTTPFields` in `ServerKitHTTP/Parser` and `ServerKitHTTP`;
  - verified-path fast paths, reserved-path policy, lazy path/query parameter capture, lazy JSON/cookie parsing and lazy deadlines in `ServerKit/SKApplication.m`, `SKRequest.m`, `SKRoute.m`, `SKRouter.m`, and `ServerKitCore/http.c`.
- New features added since the previous audit:
  - `ServerKit/SKHTTPClient.h/.m` (outbound HTTP client loaded through libcurl);
  - the local development MCP server and SDK inspection commands in `Deployment/Developer/`;
  - the new `SKApplication` controller/run API and production startup checks;
  - install, release and APT packaging changes in `install.sh`, `release.sh`, `scripts/`, `.github/workflows/release.yml`, and the untracked `Deployment/APT/` tree (source review only).
- The full Linux test matrix: HTTP framing and limits, routing, static files, WebSockets, sessions, CSRF/origin checks, application middleware, MCP, ViewKit, PostgreSQL integrations, and remote-call client behavior.
- Verification of the previous audit's dependencies and fixes: yyjson 0.13.0/SBOM, the ViewKit regression corpus, `llhttp` version/provenance hashes, and the current status of F-01 through F-05 and H-01 through H-04.

Out of scope:

- Application code, reverse-proxy configuration, operating-system/kernel hardening, and the internals of GNUstep, libobjc2, libdispatch, OpenSSL, libpq, libcurl, or PostgreSQL beyond their ServerKit integration.
- The user's uncommitted release/APT publication flow was reviewed at source level but not executed; it needs Docker, a signing key and the configured APT host.
- No production network, public TLS termination, real remote PostgreSQL server, or Autobahn Docker run was available.

### 2.2 Method

1. **Manual source review** of every changed or added runtime file in the audit range, including the new C epoll loop, the Objective-C owner/thread wrapper, connection lifetime and shutdown paths, parser reset/ownership, the header dictionary subclass, lazy routing, the outbound client, and the developer tools. Special attention was paid to pointer/descriptor ownership, generation-key reuse, late completions, and cross-request state.
2. **Linux build and test execution** on the Hetzner VM with a user-provisioned Swift/GNUstep toolchain:
   - out-of-tree RelWithDebInfo build with CTest;
   - full suite run once with the libdispatch default and again with `SERVERKIT_HTTP_TRANSPORT=epoll` forced for every test;
   - PostgreSQL integration suites run against an isolated PostgreSQL 16.16 user-owned cluster with `SK_REQUIRE_POSTGRES=1`.
3. **Sanitizer builds**: a separate Debug build with AddressSanitizer and UBSan changed/added code, running the full suite with epoll selected and PostgreSQL enabled. A sanitizer-instrumented SDK was then used to run the live fixture and a concurrent stress harness.
4. **Fuzzing**: the project's three libFuzzer targets (HTTP parser/wrapper including the new reset-for-next-request path, WebSocket frame parser, and WebSocket codec/reassembly) with AddressSanitizer and UBSan, using the repository seed corpora.
5. **Independent black-box testing**: a purpose-built `SKApplication` fixture with epoll explicitly selected, exercised over loopback with raw sockets and JSON validation. Tests covered keep-alive isolation, lazy captures, pipelined bytes, header/body reuse, Host/proxy policy, response backpressure, churn, abrupt closes, and descriptor counts. A separate fixture reproduced the F-03 timeout behavior, and an outbound-client probe tested the HTTP client's limits and TLS/redirect behavior.
6. **Multi-worker testing**: a two-worker epoll application was started through the normal supervisor/worker path, then three SIGHUP rolling replacements were performed, verifying each new worker reported epoll enabled and that shutdown left no workers.
7. **Static and dynamic analysis**: Clang static analyzer over the changed/added source files; a ThreadSanitizer build of the pure-C epoll core test.
8. **Remediation and dependency checks**: version/hash inspection for yyjson and llhttp, review of the ViewKit regression corpus, and a local smoke test of the development MCP server's default tool policy and production-environment rejection.

### 2.3 Limitations

- **Self-provisioned Linux toolchain.** The VM had no `sudo`, system CMake, Objective-C Clang, GNUstep or Docker. The audit used a user-level Swift 6.0.3 toolchain and GNUstep Base built with `--enable-libdispatch --disable-zeroconf --disable-tls --disable-xml --disable-xslt` because system development packages were unavailable. ServerKit's HTTP transport and the tested outbound client use raw sockets/llhttp and libcurl respectively, so those GNUstep feature switches do not affect the primary HTTP path; they could affect unrelated application code using Foundation TLS/XML/XSLT. The toolchain differs from the project CI container.
- **No Docker/Autobahn.** The repository's 105-case WebSocket conformance harness passed under epoll; the optional Autobahn suite was not run.
- **Loopback only/PostgreSQL 16.16.** Network and database tests were local; no remote TLS PostgreSQL server was exercised. The project's own connection-string/TLS policy tests were part of the passing integration suites.
- **No >4 GiB yyjson proof of concept.** F-01 was verified from the version, file hashes and SBOM, not by allocating the large numeric token. ServerKit's built-in HTTP body hard limit (1 GiB) is unchanged.
- **Custom SQL-injection harness not repeated.** The audit found no security-relevant SQL-generation changes in the range; the four PostgreSQL integration suites passed with strict no-skip enforcement. The prior audit's 23-check custom injection harness was not re-run.
- **Uncommitted release/APT code.** The modified workflows/scripts and untracked `Deployment/APT/` tree were inspected at source level only. No package was signed, published or installed from APT during this audit.
- **Full generated-app SDK packaging suite not run end-to-end.** The installed SDK was used to build independent fixtures, run the worker replacement test and smoke-test the development MCP defaults, and the repository CTest suite passed. The complete `scripts/test-cmake-sdk.sh` (relocated SDK archive, generated module applications, portable developer-tools script, deliberate test failure) was not executed in this audit.
- **ASan/UBSan configuration.** Leak detection was disabled. As in the previous audit, the full sanitizer run initially failed two targets because the project's RSS-threshold assertion for two concurrent 200 MiB uploads accounted for ASan allocator overhead; rerunning with ASan quarantine disabled passed all 46 tests. No AddressSanitizer or UBSan diagnostic was produced.
- **ThreadSanitizer coverage is limited to the pure-C epoll core.** The full Objective-C stack was not built with TSan. The epoll core test required ASLR to be disabled (`setarch -R`) because the TSan runtime on this kernel rejected the process memory layout; it then passed with no data-race report.
- **Analysis was time-boxed.** Fuzzing totaled about 9 minutes of execution and static analysis covered the changed/added files, not the complete tree. Absence of a crash or diagnostic is not proof of absence of bugs.
- No formal cryptographic proof, side-channel measurement, performance soak at production scale, or human review was performed.

## 3. Findings

### 3.1 Verified remediations from the previous audit

#### F-01 — Vendored `yyjson` 0.12.0 stack-buffer overflow (GHSA-f4vc-345x-4mvm) — Fixed

**Previous severity:** Medium upstream; Low effective reachability through ServerKit's built-in HTTP path.  
**Locations:** `ThirdParty/yyjson/yyjson.h`, `ThirdParty/yyjson/yyjson.c`, `ThirdParty/yyjson/SBOM.spdx.json`, `THIRD_PARTY_NOTICES.md`.

The vendored library now reports 0.13.0 (`YYJSON_VERSION_STRING "0.13.0"`). The SHA-256 of `ThirdParty/yyjson/yyjson.c` (`d2d58ef0...`) and `yyjson.h` (`ef803cda...`) match the recorded 0.13.0 hashes in `THIRD_PARTY_NOTICES.md`, and the SPDX 2.3 inventory records the upstream archive and checksum. The existing built-in HTTP body cap of 1 GiB still excludes the documented >4 GiB numeric-token trigger; no large-token test was attempted.

**Status: fixed and verified.** No remaining ServerKit dependency finding for yyjson.

#### F-02 — ViewKit HTML context scanner bypass — Fixed

**Previous severity:** Low.  
**Locations:** `ViewKit/VKFileTemplateRenderer.m`, `Tests/ServerKitTests/VKFileTemplateRendererTests.m`.

The rewritten HTML5-aware context scanner is covered by `testRejectsDynamicValuesInExecutableHTMLContexts`, which includes the exact prior reproductions (`<!--x--!>...` and the abrupt-comment variants) as well as additional raw-text, attribute-quoting and executable-context cases. The full test suite, including this suite, passed in the default build, with epoll forced, and under ASan/UBSan. I found no regression in the scanner's stated guarantee for the tested templates.

**Status: fixed and verified.**

### 3.2 Still-open findings

#### F-03 — `connectionTimeout` is not enforced across the body/streaming phases

**Severity:** Low.  
**Locations:** `ServerKitHTTP/SKHTTPServerConfiguration.h:102-104` (documented as “Maximum total time to read one request from an accepted connection”), `ServerKitCore/connection.c:4-31`, `ServerKitCore/transport.c:242-253`.

**Description.** `sk_enter()` clears all deadlines on every phase change and sets `SKHTTPDeadlineConnection` only when entering the Head phase (`connection.c:16`). Admission, Body and Streaming phases do not re-arm the connection deadline. The documented total-request budget therefore ends when headers complete; from then on the request is bounded only by the per-phase read/body/admission/upload deadlines.

**Reproduction on Linux/epoll (this audit).** A fixture was started with the main-thread `[app run]` path and `useEpoll=YES`, with:

- `connectionTimeout = 0.5 s`
- `requestHeaderTimeout = 5.0 s`
- `requestBodyTimeout = 2.0 s`

Results:

| Probe | Observed result |
| --- | --- |
| Partial headers, no completion | `408 Request Timeout` at **0.503 s** |
| Complete headers, `Content-Length: 4`, then one body byte | `408 Request Timeout` at **2.003 s** |

The 2.003 s body case exceeds the configured 0.5 s total connection limit. This is the same low-impact discrepancy reported in SK-AUDIT-2026-12-18-01; the new code has not changed it.

**Impact.** An application that relies on `connectionTimeout` as a total slow-request cap still allows slow body/streaming clients until `requestBodyTimeout` or the upload idle/total timeouts expire. It does not affect confidentiality or integrity, and all phases remain bounded by finite defaults.

**Recommendation.** Either preserve the original connection deadline (or the remaining budget) across Admission/Body/Streaming, or rename/re-document the property as a header-phase timeout. Add a regression test where `connectionTimeout < requestBodyTimeout` and assert the documented total-time behavior.

#### F-04 — `llhttp` remains at 9.4.3

**Severity:** Low (dependency-maintenance; no ServerKit exploit found).  
**Locations:** `ThirdParty/llhttp/include/llhttp.h:5-7`, `ThirdParty/llhttp/SERVERKIT-PROVENANCE.md:48-53`.

The vendored version is unchanged at 9.4.3; the four source/include SHA-256 values still match the provenance file. The provenance file itself says the pin must be reviewed before shipping. The previous report reviewed upstream [v9.4.4](https://github.com/nodejs/llhttp/releases/tag/release%2Fv9.4.4) and [v9.5.0](https://github.com/nodejs/llhttp/releases/tag/release%2Fv9.5.0). A brief external check during this audit found downstream reviews of v9.5.0 that did not identify a security fix ([Fedora update discussion](https://lists.fedoraproject.org/archives/list/devel@lists.fedoraproject.org/thread/EM6DO7K2S7JZ6DQC5UDA7DOBDERRK7RV/), [aiohttp PR #14581](https://github.com/aio-libs/aiohttp/pull/14581)), but that is not a substitute for the maintainer's own review; the maintenance item remains open.

ServerKit rejects `Transfer-Encoding` before framing, rejects HTTP/0.9, and does not re-enter the parser from app callbacks. No ServerKit-exploitable issue was found in this pass; this remains a dependency-review item.

**Recommendation.** Review the current upstream `llhttp` releases, update the vendored files and recorded hashes if appropriate, and rerun `http-strictness`, the parser fuzzer and the full test suite.

#### F-05 — Security policy and private reporting channel are absent

**Severity:** Informational.  
**Locations:** repository root (no `SECURITY.md` at `HEAD` or in the working tree), `docs/http-transport.md:162`.

The prior audit noted an uncommitted deletion of `SECURITY.md`; at this revision the file is simply absent from the tree. `docs/http-transport.md:162` still says the WebSocket codec rules are “listed in `SECURITY.md`”, so the documentation link is broken. No monitored security contact or private vulnerability-reporting route is defined. The new production-security sections in `developer_documentation.md` provide deployment guidance but are not a disclosure policy.

**Impact.** No demonstrated code-level impact; this is a governance and incident-response gap for a public project.

**Recommendation.** Restore and commit an up-to-date security policy with a private reporting channel, or remove the stale references if the project intentionally has no policy. Link it from the README and runtime documentation.

### 3.3 New findings

**None.** No new F-xx finding was identified in the new Linux epoll loop, parser/header reuse, verified path and lazy routing code, outbound HTTP client, developer MCP server, or the install/release changes.

## 4. Hardening observations

### H-01 — MCP schema validation can be CPU-amplified by `uniqueItems` (unchanged)

`MCPKit/MCPServer.m:203-211` still validates `uniqueItems` with an all-pairs linear scan over arrays. The tool schema is application-provided; with an unbounded schema and a large array, validation is quadratic before the tool handler starts. The prior audit measured 0.051 s at 1,000 items, 0.251 s at 3,000 and 0.662 s at 5,000; that code is unchanged. Bounded schemas are documented in `docs/mcp.md`, so this requires a specific tool-schema choice.

**Recommendation:** impose a validator work/element budget, use a hash-based uniqueness check where semantics allow it, and default to a safe `maxItems` when `uniqueItems` is configured.

### H-02 — CI, fuzzing and dependency monitoring gaps (unchanged)

The Linux workflow now runs the release-preparation checks and the Docker toolchain tests, and the user's uncommitted workflow moves APT publication to the signing machine with artifact/checksum verification. The prior gaps remain:

- the repository's libFuzzer targets are not run in CI;
- there is no full-project sanitizer job in CI (the transport cores have sanitizer coverage, but not the complete Objective-C application stack);
- there is no dependency/vulnerability monitoring or SBOM-update check;
- GitHub Actions and container images are not pinned by commit SHA/digest (`actions/checkout@v4`, `actions/upload-artifact@v4`, `actions/download-artifact@v4`, `ubuntu-24.04`, `ubuntu:24.04`, `postgres:16`).

The new epoll labels are present in the Linux test matrix and were run here, but the broader process gap remains.

### H-03 — Application-level responsibilities — addressed in documentation

The previous report called out WebSocket upgrade authorization outside HTTP middleware, middleware selection by the winning route, host validation not being authentication, opt-in CSRF/origin/rate-limit controls, raw SQL safety, and static-content responsibility. The current `developer_documentation.md` contains a production-security requirements section and a pre-deployment checklist covering those points (including the WebSocket upgrade boundary, winning-route middleware, trusted proxies, CSRF/origin, rate limits, raw parameterized SQL, secret logging, and static/ViewKit content).

**Status: addressed by documentation.** This is not a code change, and applications still need to implement those controls.

### H-04 — No automatic browser security headers (unchanged)

Responses still do not automatically add `Content-Security-Policy`, `X-Content-Type-Options: nosniff`, `Referrer-Policy` or HSTS. The documentation now emphasizes CSP for ViewKit/production, but the framework still leaves these headers to application middleware or the reverse proxy. HSTS must be set at the TLS terminator.

**Recommendation:** document explicit proxy/application header recipes (including `nosniff` and a conservative Referrer-Policy) and consider opt-in framework middleware for fixed header sets.

### H-05 — Outbound `SKHTTPClient` has no destination policy (new)

`SKHTTPClient` is a blocking libcurl-backed outbound client (`ServerKit/SKHTTPClient.h/.m`). It correctly restricts URL schemes to `http`/`https`, requires a host, restricts HTTP methods to uppercase ASCII letters, rejects CR/LF and colons in supplied headers, disables redirects, and relies on libcurl's verified TLS defaults. In this audit:

- a successful loopback `GET` was observed (the client does not block loopback/private destinations);
- a 302 response was returned as 302, and the redirect target was not contacted;
- a self-signed HTTPS peer was rejected with a transfer error;
- response bodies larger than `maximumResponseBytes` are rejected;
- libcurl itself rejected a response header section above its built-in 300 KiB limit, so response-header storage is bounded in the tested libcurl.

However, the client has no destination allowlist or private-address/DNS-rebinding protection, and libcurl continues to honour the process's proxy environment. Any application that passes a user-controlled URL (webhook tester, import-by-URL, link preview, avatar fetcher) can therefore reach loopback, link-local, cloud-metadata or internal network services. The documentation does not currently warn about this.

A smaller robustness point: the code ignores the return values of `curl_easy_setopt` and has no minimum libcurl-version check. On a libcurl lacking `CURLOPT_PROTOCOLS_STR`, that additional protocol filter would be a no-op; the initial `NSURL` scheme check and disabled redirects still constrain the request, so no exploit was demonstrated.

**Recommendation:** document that URLs must be trusted or validated; provide a destination allowlist/deny-private-address callback (including post-DNS checks) for applications that fetch user-supplied URLs; consider disabling unexpected proxy use by default or documenting it; and check `curl_easy_setopt` results / state a minimum libcurl version.

## 5. Verified security controls

| Area | What was tested / reviewed | Result |
| --- | --- | --- |
| Epoll selection and compatibility | Environment/default selection, explicit override, server stats, non-Linux rejection source path, startup log and `/proc` descriptors | Expressed selection works; fixture log reported `transport="epoll"` and showed `eventpoll`/`eventfd`; explicit non-Linux rejection is source-reviewed, not executable here |
| Epoll registration and stale events | Generation-keyed watch slots, descriptor replacement in `epoll-core` (two ready sockets replaced before batch consumption), process churn, FD stability | No stale-event delivery or use-after-free; `epoll-core` passed under ASan/UBSan and TSan; stress FDs 16 → 16 |
| Epoll mailbox, deadlines and shutdown | Bounded 128-task batches, eventfd wakeup, `stopping` drain, deadline scanning, force-close ordering, late-completion fallback | Full suite, independent fixture, ASan stress and clean SIGTERM shutdown; no hang or sanitizer report |
| Epoll lifecycle and inheritance | Per-thread loops, `EPOLL_CLOEXEC`/`EFD_CLOEXEC`, worker inherited TCP listener, rolling SIGHUP replacement | Two-worker test with epoll enabled passed three replacement cycles and left no workers; descriptor closure observed |
| Keep-alive parser reuse | Reuse only after `SK_COMPLETE`; header ownership transfer; body/header/cookie/JSON isolation; retained request fields after parser recycle; pipelined bytes | No cross-request leakage; repo tests, parser fuzz reset invariant, 48 live checks and 4,914 stress checks passed |
| Header snapshot / fast enumeration | `SKHTTPFields` transfers parser strings, caches values atomically, materializes canonical dictionary, is immutable after snapshot; concurrent lookup/enumeration tests | No race or use-after-free; tests pass under ASan/UBSan; app-level snapshot ownership verified |
| Verified path / reserved policy | Fast path for percent-free ASCII targets, full-policy fallback for punctuation/percent/Unicode; reserved paths, debug tree, `.well-known`, hidden files | Fast and full paths agree on the tested corpora; legitimate paths like `/debug/pprofile` and `/api/env` are not over-blocked |
| Lazy routing and request fields | Path captures for trailing slash, multiple and duplicate names, percent-encoded spellings, literal suffixes; lazy query decoding; lazy deadlines, JSON and cookies | Independent live checks and repo isolation tests passed; no state retained across parser resets |
| HTTP framing, limits and target validation | Full `SKHTTPServerSecurityTests` (framing, duplicate/ambiguous headers, Host, targets, limits, method policy, timeouts, pipelining, shutdown), under epoll and ASan | All passed; no request-smuggling or parser-memory finding |
| WebSocket | 105-case RFC 6455 harness with echo server using epoll; epoll websocket CTest fixture | 105/105 passed under epoll; ASan suite also passed |
| Outbound HTTP client | Scheme/method/header validation, CRLF rejection, 302 non-follow, self-signed TLS rejection, body limit, libcurl response-header limit, loopback reachability | Protections worked; no destination policy, recorded as H-05 |
| Developer MCP server | Local stdio-only operation, environment gate, explicit `--allow-project`/`--allow-tests`/`--allow-db` flags, topic strings not used as paths, parameterized schema query, default tool list | Smoke test exposed only `lookup_documentation` and `list_migrations`; an unrequested `run_tests` call returned “Unknown tool”; production environment was rejected with exit 64 |
| Install / release / APT | Source review of signed-APT source pin, installer checksum, release version regex, tag/SHA verification, SSH strict host-key options and package/index hash verification | No high-confidence issue found; publishing was not executed |
| Prior fixes / dependencies | yyjson 0.13.0 + hashes + SPDX; ViewKit regression corpus; llhttp 9.4.3 + provenance hashes | F-01/F-02 verified fixed; F-04 remains a maintenance item |

## 6. Test and static-analysis evidence

### 6.1 Builds and baseline suites

All runtime tests ran on the Hetzner VM as user `stephenbodnar`:

- **Build:** CMake RelWithDebInfo, Swift Clang 17.0.0 targeting x86_64 Linux, GNUstep 1.31.1. Build completed without errors.
- **Default full CTest:** **46/46 passed**, including 4 PostgreSQL integration tests (no skips).
- **Full CTest with `SERVERKIT_HTTP_TRANSPORT=epoll` exported for every test:** **46/46 passed**. This also ran all tests not carrying the `epoll` label on the epoll path and included the epoll-labeled application, security, WebSocket, smoke and core tests.
- **Strict PostgreSQL check:** `SK_REQUIRE_POSTGRES=1 ctest --test-dir build-linux -L postgres` → **4/4 passed**, 0 skipped.
- **WebSocket conformance with epoll:** **105 cases, 0 failed** (`scripts/test-websocket-conformance.sh`, echo server started with `SERVERKIT_HTTP_TRANSPORT=epoll`).
- **Transport/epoll fixture runtime evidence:** the independent fixture logged `ServerKitHTTP event=http_started ... transport="epoll"`; `/proc/<pid>/fd` contained `anon_inode:[eventpoll]` and `anon_inode:[eventfd]` descriptors, and the running process had dedicated event-loop threads alongside the control thread. The fixture's `/proc` view also showed `http_shutdown_completed` after SIGTERM.

### 6.2 Sanitizer and analysis results

- **ASan/UBSan build:** separate Debug build with `-fsanitize=address,undefined -fno-sanitize-recover=undefined`, full suite run with epoll exported and both the C and Objective-C code instrumented. With ASan's default quarantine, the initial run had two failed targets: `SKHTTPServerSecurityTests` and its epoll variant each tripped their own 64 MiB RSS-delta assertion in the two-concurrent-200 MiB-upload test. The log's logical buffered peak was 524,288 bytes; the RSS difference came from sanitizer allocator overhead. There were no AddressSanitizer or UBSan reports.
- **ASan/UBSan rerun with quarantine disabled:** **46/46 tests passed** (including PostgreSQL), with no sanitizer diagnostic, under epoll.
- **ASan/UBSan live fixture:** the sanitizer-instrumented fixture completed **48/48** live checks and **4,914/4,914** stress checks. There were no sanitizer diagnostics and the process exited cleanly on SIGTERM.
- **ThreadSanitizer:** the pure-C `epoll-core` test was compiled with `-fsanitize=thread` and passed with no data-race report (ASLR disabled with `setarch -R` for the TSan runtime).
- **Clang static analyzer:** 25 changed/added C and Objective-C source files were analyzed with the project include paths and GNUstep flags. After supplying the correct include path for `SKWebSocketFrame.h` and the `SK_SDK_VERSION` build macro, **no analyzer diagnostics** remained. No high-confidence memory-safety defect was reported.

### 6.3 Fuzzing

All targets used libFuzzer with AddressSanitizer and UBSan (no recovery) and the repository seed corpora.

| Target | Origin | Duration | Executions | Result |
| --- | --- | ---: | ---: | --- |
| WebSocket frame parser (`Tests/Fuzz/fuzz_websocket_frame.c`) | Project target | 181 s | 1,930,200 | No crash |
| Objective-C HTTP parser/wrapper (`Tests/Fuzz/fuzz_http_request_parser.m`) | Project target; includes reset-for-next-request invariant | 181 s | 3,026,125 | No crash or invariant failure |
| WebSocket codec/reassembly (`Tests/Fuzz/fuzz_websocket_codec.m`) | Project target | 181 s | 604,239 | No crash |
| **Total** | | **~9.1 min** | **5,560,564** | **No diagnostic** |

The final line of the fuzz log was `Transport fuzzing finished without findings`.

### 6.4 Live black-box tests

The independent fixture used the public SDK and a raw-socket client. The ASan-instrumented fixture was started through the main-thread `[app run]` path with `useEpoll=YES`.

- **48/48 live checks passed** on both the release fixture and the ASan fixture. Covered:
  - Host allow-listing (including 421 for a disallowed Host) and ignored `X-Forwarded-*` from an untrusted peer;
  - keep-alive isolation across requests with different Authorization, X-Marker, Cookie, query and body values;
  - lazy path captures (multiple parameters, duplicate names, literal suffix, trailing slash, percent-encoded path values) and lazy query decoding (`+`, percent escapes, empty values, duplicate keys);
  - lazy JSON parsing, body preservation, and parser reset after a JSON POST;
  - pipelined bytes arriving while a slow handler runs: first response served, second request not served;
  - `Connection: close` behavior and a 4 MiB response through the epoll write path;
  - 16 concurrent keep-alive clients.
- **4,914/4,914 stress checks passed** under ASan/UBSan:
  - eight concurrent threads performing repeated four-request keep-alive cycles with unique tokens, header/body isolation assertions, lazy JSON/path/query assertions and occasional `/slow` completions;
  - eight concurrent churn threads performing hundreds of RST/abrupt-close, pipelined and rapid connect/close cycles;
  - 32 idle/half-open sockets, and one 2 MiB response;
  - server descriptor count before/after stress: **16 → 16**; process stayed alive and exited 0 after SIGTERM.
- **F-03 reproduction:** main-thread epoll fixture, `connectionTimeout=0.5`, `requestHeaderTimeout=5`, `requestBodyTimeout=2`: slow header `408` at **0.503 s**; completed headers plus partial body `408` at **2.003 s**.
- **Outbound client checks:** **5/5 passed** — normal 200; 264 KiB response header section parsed with a 1 KiB body cap; oversized response-header storage rejected by libcurl; 302 not followed; self-signed TLS certificate rejected.

### 6.5 Multi-worker and shutdown evidence

The independent application was launched with `SERVERKIT_WORKERS=2` and epoll. The supervisor gave two direct child workers:

- initial children: 2, each reporting `epoll=true` via `/meta`;
- three SIGHUP rolling-replacement cycles: two new worker PIDs each time, no overlap with the old generation, all serving `/meta` with `epoll=true`;
- SIGTERM shutdown returned status **0**, and no worker processes remained.

The single-process fixtures also exited cleanly after SIGTERM, with `http_shutdown_completed`.

### 6.6 Dependency and remediation checks

- **yyjson:** `YYJSON_VERSION_STRING` is 0.13.0; SHA-256 of `yyjson.c` is `d2d58ef0...` and `yyjson.h` is `ef803cda...`, matching `THIRD_PARTY_NOTICES.md`; SPDX 2.3 SBOM is present.
- **ViewKit:** the repudiated legacy/abrupt comment payloads are present in `VKFileTemplateRendererTests` and the suite passes in the sanitizer and epoll runs.
- **llhttp:** version is 9.4.3; all four vendored file SHA-256 values match `SERVERKIT-PROVENANCE.md`. Its pin-review warning is still in place (F-04).
- **Security policy:** no `SECURITY.md` at `HEAD`; the stale reference at `docs/http-transport.md:162` remains (F-05).

## 7. Prioritized recommendations

| Priority | Recommendation | Reference |
| --- | --- | --- |
| P2 | Make `connectionTimeout` a true request-wide budget across head, admission, body and streaming phases, or rename/re-document the setting; add a test with `connectionTimeout < requestBodyTimeout` | F-03 |
| P2 | Review and update the pinned `llhttp` 9.4.3, record new hashes/provenance, and rerun strictness, parser fuzz and the full suite | F-04 |
| P2 | Restore a committed security policy with a private reporting channel and fix the stale `SECURITY.md` reference | F-05 |
| P2 | Add full-project ASan/UBSan, scheduled libFuzzer and dependency-monitoring CI jobs; pin GitHub Actions and container images to immutable digests | H-02 |
| P3 | Add MCP validator work/size limits and a non-quadratic `uniqueItems` implementation | H-01 |
| P3 | Document and, where appropriate, provide opt-in browser security-header middleware (CSP, `nosniff`, Referrer-Policy); keep HSTS at the TLS terminator | H-04 |
| P3 | Document/implement destination validation for `SKHTTPClient` when URLs can be user-influenced; provide a private-address deny/allow policy or post-DNS validation guideline; check libcurl option-setup returns and document a minimum version | H-05 (new) |
| P3 | Keep the epoll transport opt-in during a production canary and collect shutdown/latency/error metrics; retain the new epoll labels and worker-replacement coverage in CI | Epoll rollout |

No new P1 item was identified. The two P1 items from the previous report (F-01 and F-02) are resolved.

## 8. Conclusions

The new Linux epoll loop and the parser/routing/header optimizations survived focused review and adversarial testing. The full Linux test suite passed with epoll forced on, under ASan/UBSan, and with a sanitizer-instrumented live fixture; the two-worker rolling-restart path also worked with epoll. No request smuggling, cross-request parser leakage, use-after-free, descriptor leak, WebSocket framing failure or memory-safety finding was demonstrated in the tested paths. The previously identified yyjson and ViewKit defects are fixed and verified.

The audit's remaining open items are the same low-impact control/dependency/process issues already reported, plus the new SSRF-usage hardening note for the outbound client. None is a basis for blocking the opt-in epoll transport. The main follow-ups are to fix or re-document F-03, complete the llhttp maintenance review, restore a disclosure policy, and add permanent sanitizer/fuzzing/dependency CI. Overall residual risk at this revision is **Low**.

---

**Prepared by:** DeepSeek Harness autonomous agent (`lead`), model `deepseek-flash`, provider `deepseek-official`, reasoning effort `max`.  
**Date/time:** 2026-12-21, Asia/Bangkok (UTC+07:00).  
**Method summary:** source review of the changed stack, Linux/GNUstep builds, 46-test default/epoll/ASan+UBSan matrices, strict PostgreSQL integrations, 105 WebSocket cases, 5.56M libFuzzer executions, ASan live and concurrent stress fixtures, multi-worker rolling replacement, ThreadSanitizer on the epoll core, and Clang static analysis.  
**Report version:** 1.0 (final).

*This report is an AI-generated security assessment and should be reviewed by a qualified human before being used as the sole basis for a release or deployment decision.*
