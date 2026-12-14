---
phase: 7
title: "Phase 7: Rewrite-Rules"
status: todo
priority: P1
effort: "2.5d"
dependencies: [6]
---

# Phase 7: Rewrite-Rules

## Goal
Add ordered rewrite rules in rule sets (switchable per profile), applied in the proxy pipeline, with a rule editor and a "Test rule" diff.

## Files to Create / Modify
- `Shared/Rules/RuleModels.swift`: `RuleSet(id, name, rules)`, `Rule(id, name, enabled, match, requestActions, responseActions)`, `Match(scheme?, host: exact|wildcard, path: exact|prefix|regex, method?, queryParam?(name, value?), header?(name, valueContains?), bodyContains?)`, `Action` enum: `addHeader`, `replaceHeader`, `removeHeader`, `replaceBody(full|regex(find, replace)|jsonSet(path, value)|jsonDelete(path))`, `setStatus`, `mapLocal(status, headers, bodyFileRef)`, `mapRemote(scheme?, host?, port?, path?)`, `delay(ms)`, `block(status | dropConnection)`. `Profile` gains `ruleSetID?` (a migration default of nil keeps old JSON decodable).
- `Shared/Rules/RuleEngine.swift` (pure, so it can be tested): `firstMatching`/ordered application. **All enabled matching rules apply in list order.** `mapLocal` and `block` short-circuit. Request-phase and response-phase action lists are separate.
- `Shared/Rules/JSONPath.swift`: a minimal subset that is enough for `$.a.b`, `$.a[0].b`, and `$['key']`. Set and delete only, with clear errors for unsupported syntax. `JSONSerialization` with `.fragmentsAllowed`; key order preserved is not required.
- `Shared/Rules/HTTPMessageEditor.swift`: header edits. After any body change, recompute `Content-Length`, remove `Transfer-Encoding: chunked` when the new body is fixed-size, and remove `Content-Encoding` when the body was decoded for editing (the edited body goes out uncompressed).
- Proxy integration (`PacketTunnel/Proxy/RewriteStage.swift`): when the matching rule has a body action, buffer that message **up to the body capture limit**. If the body exceeds the limit, skip the body action, pass it through unchanged, and mark the session `rewriteSkipped(tooLarge)`. Header and status actions apply without buffering. Store before/after snapshots (headers plus the captured body) for the diff. Set `hasRewrite`.
- `mapRemote`: change the upstream target and update the Host header. Map Local is served from `AppGroup/MapLocal/<file>`.
- App: `RuleSetsView`, `RuleEditorView` (match and action builders, drag to reorder), "Create rule from this request" in the session detail (prefilled host/path/method), "Test rule" (runs `RuleEngine` against the stored session and shows a side-by-side or unified diff of headers and body), and the "Rewritten" diff tab in `SessionDetailView`. Rule changes save JSON, then `sendProviderMessage("reload")`.

## Verification
- `scripts/ci.sh` green.
- Unit: rule matching (host exact/wildcard, path exact/prefix/regex, method, query, header, body contains, order/priority), `JSONPath` set/delete including `$.data.items[0].price = 0`, regex replace with capture groups, header add/replace/remove case-insensitivity, Content-Length recompute plus TE removal, oversized-body skip.
- Integration: rule `$.data.items[0].price = 0` on a local server response → the client receives 0 and the session stores a before/after. `mapLocal` makes no upstream connection (assert the test server hit count is 0). `delay` 500 ms is measurable. `block(dropConnection)` closes the connection.
- 📱 Acceptance: the price rule changes what Safari/an app receives, and the diff shows.

## Review focus (controller)
- Rule evaluation stays off the hot path for non-matching sessions (match on host/method/path before any buffering).
- User regexes are compiled once on reload, and an invalid regex is rejected in the editor rather than crashing the extension.
- The order semantics are documented in the Help text and match the tests.
