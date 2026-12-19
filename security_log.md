# ServerKit Security Log

This log records security work on ServerKit: audits, fixes and other security
actions. Newest entries are at the top. Each entry gives a short overview
followed by the details needed to judge it, including who or what did the
work. Many entries are produced by AI agents; where that is the case the
model, provider and reasoning settings are listed, and whether a human
reviewed the result.

Every entry starts with one line giving the LLM model, its reasoning level
and the date, so readers can see at a glance who or what did the work.

## Current status

| | |
| --- | --- |
| Last audit | 2026-12-18 ([SK-AUDIT-2026-12-18-01](SECURITY_AUDIT_REPORT.md)) |
| Open Critical / High findings | None |
| Fixed since last audit | F-01 (yyjson upgrade, now with an SPDX inventory), F-02 (ViewKit HTML context scanner) |
| Still open from last audit | F-03 `connectionTimeout` scope (Low), F-04 `llhttp` update (Low), F-05 security policy and private reporting channel (Informational), hardening items H-01 to H-04 |
| Reporting a vulnerability | No private reporting channel is defined yet (see F-05) |

---

## 2026-12-18 · Fix verification and dependency inventory

**Model:** GPT-6 Astra (OpenAI Codex) · **Reasoning:** medium · **Date:** 2026-12-18

An independent check confirmed the F-01 and F-02 fixes. The ViewKit
regression tests failed against the audited renderer and passed after the
fix. The bundled yyjson sources matched upstream 0.13.0 byte for byte, and a
new [SPDX inventory](ThirdParty/yyjson/SBOM.spdx.json) records the source
archive and its checksum, as the audit recommended. All 37 CTest targets
passed on macOS, with 37 individual PostgreSQL cases skipped because no
integration database was configured. The yyjson digit-limit fix was checked
with a long decimal test and source review. No token larger than 4 GiB was
exercised and nothing was run on Linux.

| Detail | Value |
| --- | --- |
| Type | Verification and dependency inventory |
| Date | 2026-12-18 |
| Performed by | OpenAI Codex agent (AI) |
| LLM | GPT-6 Astra |
| LLM provider | OpenAI |
| Reasoning effort | medium |
| Human reviewer | None |
| Scope | F-01 and F-02 fixes; new `ThirdParty/yyjson/SBOM.spdx.json`; README link to this log |

---

## 2026-12-18 · Fix: yyjson upgrade and ViewKit context scanner (F-01, F-02)

**Model:** Claude Opus 5.5 (Anthropic) · **Reasoning:** medium · **Date:** 2026-12-18  
**Model:** GPT-6 Astra (OpenAI Codex) · **Reasoning:** medium · **Date:** 2026-12-18

The audit below found no Critical or High issues, so the two findings it
named as blocking a security sign-off were treated as the urgent fixes. The
vendored `yyjson` JSON library is now 0.13.0, which fixes the integer
truncation and stack-buffer overflow in GHSA-f4vc-345x-4mvm (F-01). The
vendored files were checked byte for byte against the upstream 0.13.0 tag,
their SHA-256 hashes are recorded in `THIRD_PARTY_NOTICES.md`, and the
transport core tests now assert the library version at startup.

ViewKit's HTML context scanner was rewritten to follow the HTML5 tokenizer
(F-02). It now recognises every comment ending a browser accepts (`-->`,
`--!>`, `<!-->`, `<!--->`), treats quotes inside unquoted attribute values as
literal characters, handles `<!...>` and `<?...>` markup as bogus comments,
treats a `<` that cannot start a tag as text, and treats `title`, `textarea`,
`iframe`, `noscript`, `noembed`, `noframes`, `xmp` and `plaintext` as
raw-text elements where dynamic values are refused. Both reproductions from
the audit, and further variants, are regression tests.

| Detail | Value |
| --- | --- |
| Type | Fix |
| Date | 2026-12-18 |
| Findings addressed | F-01 (Medium upstream), F-02 (Low) from SK-AUDIT-2026-12-18-01 |
| Performed by | Claude Code agent (AI), with the yyjson upgrade and first regression tests from an OpenAI Codex agent (AI) |
| LLM | Claude Opus 5.5 (`claude-opus-5-5`); GPT-6 Astra |
| LLM provider | Anthropic; OpenAI |
| Reasoning effort | medium |
| Human reviewer | None yet |
| Scope | `ThirdParty/yyjson`, `THIRD_PARTY_NOTICES.md`, `ViewKit/VKFileTemplateRenderer.m`, `developer_documentation.md`, and tests in `Tests/ServerKitTests` and `Tests/TransportCores` |
| Verification | yyjson files verified by SHA-256 against the upstream 0.13.0 tag. Full non-PostgreSQL suite on macOS (AppleClang 21.0.0, CMake RelWithDebInfo): 33/33 tests passed, including VKFileTemplateRendererTests, SKJSONTests and core-tests. Transport core tests: llhttp strictness 22 checks and WebSocket frames 133 checks, 0 failures. PostgreSQL integration suites and Linux were not run for this change. |
| Not addressed | F-03, F-04, F-05 and H-01 to H-04 remain open |

---

## 2026-12-18 · Audit: full security assessment (SK-AUDIT-2026-12-18-01)

**Model:** DeepSeek Flash v4.1 1214 (deepseek-official) · **Reasoning:** max · **Date:** 2026-12-18

An AI-driven security audit covered the HTTP/1 parser and transport,
routing, static files, WebSockets, sessions and CSRF, MCP, ViewKit templates,
and the PostgreSQL data layer at revision `c87a5d1`. It combined manual
source review, Clang static analysis, full AddressSanitizer/UBSan test runs,
about 40.6 million libFuzzer executions, 163 live black-box HTTP checks, 105
WebSocket conformance cases and 23 SQL-injection checks against a local
PostgreSQL database. No Critical or High-severity defect was found, and no
request smuggling, path traversal, SQL injection, session forgery or
authentication bypass was found in the tested paths.

The audit reported five findings. The most important were a known
memory-safety bug in the bundled `yyjson` 0.12.0 (GHSA-f4vc-345x-4mvm, not
reachable through the built-in HTTP layer because of its 1 GiB body limit)
and a bypass of ViewKit's HTML context scanner through legacy comment
endings. The others were a `connectionTimeout` that does not cover the body
phase, an `llhttp` version two releases behind upstream, and a missing
security policy and private reporting channel. Overall residual risk was
rated Low to moderate. Testing ran on macOS only; Linux-specific code was
reviewed but not executed.

| Detail | Value |
| --- | --- |
| Type | Security audit |
| Date | 2026-12-18 (testing window 10:27–10:48, UTC+07:00) |
| Report | [SECURITY_AUDIT_REPORT.md](SECURITY_AUDIT_REPORT.md) (ID SK-AUDIT-2026-12-18-01, final) |
| Performed by | DeepSeek Harness autonomous security agent (AI) |
| LLM | DeepSeek Flash v4.1 1214 (`deepseek-flash`) |
| LLM provider | `deepseek-official` |
| Reasoning effort | `max` |
| Human reviewer | None |
| Revision audited | `c87a5d1` (project version 0.3.0) |
| Scope | ServerKitCore, ServerKitHTTP, ServerKit, DatabaseKit, PostgresKit, ViewKit, MCPKit, ServerKitMCP, build and deployment configuration, dependency provenance |
| Out of scope | Application code, reverse proxy, OS hardening, internals of GNUstep, libobjc2, libdispatch, OpenSSL and libpq |
| Findings | 0 Critical, 0 High, 1 Medium (upstream dependency), 3 Low, 1 Informational, plus 4 hardening observations |
