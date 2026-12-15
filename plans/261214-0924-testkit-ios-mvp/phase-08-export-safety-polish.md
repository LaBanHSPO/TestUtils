---
phase: 8
title: "Phase 8: Export-Safety-Polish"
status: done
priority: P2
effort: "2d"
dependencies: [7]
---

# Phase 8: Export-Safety-Polish

## Goal
Add cURL/HAR export, repeat request, pinning auto-bypass, sensitive-data masking, auto-clean and wipe, and optional breakpoints. Then close out the docs.

## Files to Create / Modify
- `Shared/Export/CurlBuilder.swift`: `curl -X METHOD 'url'` with every header as `-H 'Name: value'`, body through `--data-binary @-` heredoc or `$'...'` escaping, POSIX single-quote escaping (`'` → `'\''`), and `--compressed` when `Accept-Encoding` is present. Proxy hop headers are dropped. The sensitive-value prompt is passed in as a parameter.
- `Shared/Export/HARBuilder.swift`: HAR 1.2 (`log.version`, `creator`, `entries[]` with request/response/timings/cookies/headers/queryString/postData/content). The body is base64 when not UTF-8, and `content.comment = "truncated"` when truncated.
- `Shared/Masking.swift`: masks `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`, and JSON keys matching `/pass(word)?|secret|token|api[_-]?key/i`. Used by the UI (with a "Show sensitive" toggle) and by exports (a prompt asks "Include sensitive values?").
- App: session actions (Copy as cURL, copy URL, copy body, share, Export HAR selected/all through `ShareLink` of a temp file), `RepeatRequestView` (edit headers/body, send with `URLSession`, show the response; the request goes through the proxy if the host is inspected, which is fine and gets captured), Settings additions (body capture limit, cache max, retention days, Wipe all data → `sendProviderMessage("wipe")` plus delete the App Group capture files and the rule backups after confirmation).
- `PacketTunnel/Proxy/PinningDetector.swift`: count client-side TLS handshake failures per host (alert `unknown_ca`/`bad_certificate`/EOF right after ServerHello) within 10 min. After 3, add the host to `bypassDomains` (written by the extension to `AppGroup/auto-bypass.json`, which the app merges), log a session `bypassed (possible pinning)`, and post a Darwin notification. The app shows a one-time banner.
- Breakpoints (**optional, only if the user confirms they are in scope**): a rule action `breakpoint(phase)`. The extension parks the message and writes `pending-breakpoint-<id>.json`. The app is notified, the user edits and resumes through `sendProviderMessage("resume:<id>")` with edits saved in the file. 30 s timeout → continue unchanged. Max 5 parked messages.
- Docs: README final (setup, manual Xcode steps, pinned package versions, both modules' limitations, privacy statement, FORMERR choice, rule order semantics). Complete `HelpView` en/vi.

## Verification
- `scripts/ci.sh` green.
- Unit: cURL quoting (quotes, newlines, `$`, unicode, binary body) — **execute** the generated command with `/bin/sh -n` for syntax, and in an integration test actually run it via `Process` against the local test server where available (macOS host test; skip on device). HAR: validate against a bundled HAR 1.2 JSON schema subset (required keys and types). Masking cases. Pinning detector threshold and time window.
- 📱 Acceptance: Copy as cURL from a captured session, run on a Mac, gives the same response. A pinned app (e.g. one with known pinning) shows "bypassed (possible pinning)" after the retries and then works. Wipe clears everything. Turning the tunnel off restores default behaviour.

## Review focus (controller)
- Exports default to masked. Nothing leaves the device without an explicit share action. Grep for any `URLSession` use outside Repeat Request.
- The auto-bypass never removes the hard Apple floor and cannot grow without bound (cap 500).
- Run the full module 1 and module 2 acceptance list once more as the final gate.
