# Controller review — TestKit MVP after "implementation done"

Date: 2026-12-15
Plan: `plans/261214-0924-testkit-ios-mvp/`
Final verdict: **CI green (257 tests); all review blockers and majors fixed; module 1 and module 2 code complete except the device checks.** Verdict at handover: **not done.** CI was red, and module 2 had 2 blockers and 10 major defects. Phase 8 was only partly implemented (the implementer's own report says so).

## 1. CI as handed over

`scripts/ci.sh` exited 65. `ProxyIntegrationTests.testOriginFormRequestUsesHostHeader` failed in the full run but passed alone.

The cause was the test infrastructure. `TestTCPServer` bound a wildcard `NWListener`. The Simulator shares the Mac's network stack, and a host process bound specifically to `127.0.0.1` on the same port won the connection. The 404 reply carried a `Date` header that our proxy never emits.

**Fixed:** test servers now bind to `127.0.0.1` with no address reuse, so a collision fails at bind instead of misrouting (`Tests/TestTCPSupport.swift`). CI is green afterwards, with 189 tests.

## 2. Module 1 (DNS tunnel), independent review: 1 major, 5 minor, all fixed by the controller

| # | Finding | Fix |
|---|---|---|
| M | The app refused Connect when only inspect domains existed, so proxy-only mode was unreachable, contrary to locked decision 2. | `HostsMapperViewModel.connect` also accepts `store.hasInspectDomains()`. New test. |
| m | An upstream reply over 65507 bytes (possible over IPv6) hit `precondition` in `IPv4UDPPacket.build` and crashed the extension. | SERVFAIL plus a `failed` log entry when the payload exceeds `IPv4UDPPacket.maxUDPPayload`. |
| m | A proxy start failure during reload skipped `applyNetworkSettings`, so Hosts Mapper changes were lost. | DNS settings are applied anyway. Proxy settings are added only while a listener is actually running. |
| m | A reload racing a stop could re-apply settings on a stopped tunnel. | `guard !isStopped` at the top of `reload`. |
| m | `::ffff:127.0.0.1` / `::ffff:198.18.0.1` passed upstream DNS validation. | IPv4-mapped IPv6 is unwrapped before the range checks. New tests. |
| m | Edits made while the tunnel was connecting were not pushed. | Reload is sent while connecting as well. |

Open, device-only: forwarded replies larger than the MTU (1500) are written unchanged; confirm with a large TXT record on a device.

## 3. Module 2 (proxy/MITM/rules/export), independent review: delegated to a fix agent

Blockers: (1) every decrypted request's query string is re-encoded, which corrupts `%26`/`%2B` and breaks signed URLs; (2) HAR export writes secrets unmasked with no prompt, and the temp file is never deleted.

Major: upload hang when the body overflows after upstream connects; no upload backpressure in decrypted mode; the decrypted-connection timeout never fires; the WebSocket upgrade is broken because `Connection: Upgrade` is stripped; rule reloads are ignored for decrypted traffic; header-only response rules buffer whole responses (SSE stalls); rule status/delay values can trap the extension; the cache janitor can wipe all history and is quadratic; the plain-HTTP response tail is truncated on close.

Verified OK: upstream TLS verification, ALPN http/1.1 only, leaf validity and SAN, CA key stays in the Keychain, Apple hard bypass, hosts-mapped upstream keeping SNI/Host, Content-Length/TE handling, Map Local confinement, SQLite binding and read-only app access.

Fix ownership:
- **Proxy engine agent:** blocker 1, every major item, LIKE escaping, regex compile-once, `RuleValidator`, and the SSL pinning auto-bypass (`AutoBypassStore`).
- **App/export agent (next):** blocker 2 (HAR masking plus prompt plus temp-file cleanup), cURL include-sensitive option and POSIX quoting, masking of query and form tokens, rule editor validation, Repeat Request, Settings for capture limit/cache/retention, and the auto-bypass banner.

## 3b. Proxy engine fixes: verified by the controller

The fix agent reported all 12 items fixed (`plans/reports/261215-0941-fix-proxy-engine.md`). The controller re-ran `scripts/ci.sh` independently: exit 0, **219 tests, 0 failures**.

Spot-checked in code:
- The query is forwarded byte-for-byte unless a rule changes the path or query (`MITMHandler.requestURI`).
- Auto-bypassed hosts are excluded from decryption (`ProxyRuntime.shouldDecrypt`).

Accepted deviations:
- Upload backpressure has no dedicated test, because the socket buffer cannot be filled reliably on the Simulator.
- Pinning auto-bypass matches the exact host only.
- `mapRemote` with a path now keeps the original query.

## 3c. App/export fixes: verified by the controller

The fix agent's report is `plans/reports/261215-0957-fix-app-export.md`. The controller re-ran `scripts/ci.sh`: exit 0, **257 tests, 0 failures**, and every localization key has en + vi.

Delivered:
- HAR and cURL exports are masked by default, with a prompt before each export; temp files are cleaned up.
- cURL output is POSIX-safe, and binary bodies go to a separate file.
- Query strings and form bodies are masked.
- The rule editor validates input.
- Repeat Request uses the only `URLSession` in the app (checked with grep).
- Settings cover the capture limit, cache size and retention.
- The auto-bypass banner and list are in place.
- Wipe also clears the auto-bypass list and Map Local files.
- README and Help are updated in en + vi.

Accepted: "Copy body" is a clipboard action with no prompt (the brief only requires the prompt for HAR and cURL exports). Masking of binary and multipart bodies is best-effort, and this is documented.

## 4. Still outside CI

- 📱 Device checklists for phases 3–8.
- Open questions to the user: Apple Team ID, and whether breakpoints are in scope.
