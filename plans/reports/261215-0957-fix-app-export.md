# Fix report: app export, masking, phase 8 remainder (2026-12-15)

Scope: app side only. PacketTunnel/**, Shared/Rules/**, Shared/SessionStore.swift and
Shared/AutoBypassStore.swift were not modified.

| # | Item | Files | Tests |
|---|---|---|---|
| 1 | HAR masked by default, "Include sensitive values?" prompt before every HAR/cURL export, temp files deleted when the share sheet closes (completion and swipe-down), request `postData` base64 labelled (`encoding` + `comment`), compressed bodies decoded before masking, **Export HAR (all)** for the current filter, paged 100 at a time and streamed with `HARStreamWriter` | `Shared/Export/HARBuilder.swift`, `App/Inspector/SessionExporter.swift` (new), `App/Support/ExportSharing.swift` (new), `App/Inspector/SessionDetailView.swift`, `App/Inspector/SessionsListView.swift` | `ExportTests` (masking default, include-sensitive, binary postData, stream writer + HAR 1.2 subset check, empty stream), `InspectorFeatureTests` (240 sessions / 230 matching filter across 3 pages, no duplicates, masked; include-sensitive; no-match error leaves no files; single export masks JSON body; leftover folders purged) |
| 2 | cURL: `-X 'METHOD'` quoted, include-sensitive option from the prompt, binary/NUL/control-char bodies go to a sibling file with `--data-binary '@file'` (script + body file shared together), truncated body noted as a shell comment | `Shared/Export/CurlBuilder.swift`, `App/Inspector/SessionExporter.swift` | `ExportTests`: quotes, newlines, `$`, backticks, unicode, NUL binary, control chars, masked query/form; every command validated with `/bin/sh -n` via `posix_spawn` (runs on the Simulator; skips if spawning is impossible) plus a negative control proving the check rejects bad quoting. `InspectorFeatureTests`: pasteboard vs. files result |
| 3 | Masking: token-like query params (explicit list + JSON key pattern, case-insensitive, percent-decoded names) in displayed URLs (detail, list rows, copy URL) and exports; form-urlencoded bodies; detail form table now uses the shared rule | `Shared/Masking.swift`, `App/Inspector/SessionDetailView.swift`, `App/Inspector/SessionsListView.swift` | `MaskingTests` (new, 6 tests) |
| 4 | Rule editor shows `RuleValidator` errors (localized en+vi) and disables Save while invalid; no clamping in the UI | `App/Inspector/RuleEditorView.swift`, `Localizable.xcstrings` | Validator logic already covered in `RuleEngineTests`; keys checked by CI localization scripts |
| 5 | Repeat Request: prefilled method/URL/headers (hop headers dropped) and body; edit headers/text body; binary sent byte-exact; truncated or missing body blocks Send with an explanation; ephemeral `URLSession` (no cookies, cache, credentials), response status/headers (masked toggle)/body (5 MB cap). Only `URLSession` use in the app | `App/Inspector/RepeatRequestViewModel.swift` (new), `App/Inspector/RepeatRequestView.swift` (new), `SessionDetailView.swift` | `InspectorFeatureTests`: prefill + send, truncated, missing body, binary, validation incl. CRLF header injection, session configuration, CONNECT not repeatable |
| 6 | Settings: body limit 256 KB/1 MB/5 MB/10 MB, cache 100/200/500 MB, retention 1/3/7/14 days, each saved then `reload`; cache usage (DB + WAL/SHM + bodies) | `App/Inspector/InspectorViewModel.swift`, `App/Inspector/InspectorHomeView.swift` | `InspectorFeatureTests`: save-then-reload, no-op on same value, cache usage |
| 7 | Auto-bypass: Darwin observer, one-time app-wide banner per host (announced set in UserDefaults), list in Inspector home with remove (then `reload`) | `InspectorViewModel.swift`, `InspectorHomeView.swift`, `App/Inspector/AutoBypassBanner.swift` (new), `App/TestKitApp.swift` | `InspectorFeatureTests`: banner once per host, remove reloads |
| 8 | Wipe all data (after the existing confirmation, text updated) also clears `auto-bypass.json` and Map Local files; with the tunnel up sends `wipe` then `reload` | `InspectorViewModel.swift`, `Localizable.xcstrings` | `InspectorFeatureTests`: wipe connected / disconnected |
| 9 | Docs: pinning auto-bypass, masking + export prompt, rule order, Map Remote query behaviour, breakpoints not in MVP | `README.md`, `App/HostsMapper/HelpView.swift`, `Localizable.xcstrings` (en + vi) | CI localization checks |

Also fixed: a force unwrap in the JSON tree view (`dictionary[childKey]!`).

## Verification

`scripts/ci.sh` (device build, localization completeness + coverage, Simulator tests): see final
`scripts/ci.sh` exit 0, "CI green": 257 tests, 0 failures (was 219). The `/bin/sh -n` checks ran for real on the Simulator (none skipped).

## Notes / open points

- Masking is best-effort for formats it understands (headers, query, JSON, form). Binary or
  multipart bodies are exported as-is in masked mode; documented in README limitations.
- **Copy body** in session detail still copies the raw body (no prompt); it is a clipboard action,
  not a file export. Say if it should go through the prompt too.
- The phase file and plan status were not edited (outside this task's file ownership).
