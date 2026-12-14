---
phase: 4
title: "Phase 4: HostsMapper-UI"
status: done
priority: P1
effort: "2d"
dependencies: [2]
---

# Phase 4: HostsMapper-UI

## Goal
Build the complete module 1 app UI in English and Vietnamese. File ownership: `App/` only (may run in parallel with phase 3). Talks to the extension only through `TunnelManager` plus App Group files.

## Files to Create
- `App/Tunnel/TunnelManager.swift` (`@MainActor ObservableObject`): load or create a single `NETunnelProviderManager` (provider bundle id from Constants, `serverAddress` "TestKit"). Observe `NEVPNStatusDidChange`. `connect()` refuses with a localized message when there are no enabled entries. `reload()` saves JSON first, then `sendProviderMessage("reload")`, and only if connected. Map `NEVPNError` and the extension's `noEnabledEntries` into readable strings.
- `App/Home/HomeView.swift`: tool list. Hosts Mapper card first; placeholder cards "SSL pinning check", "HTTP inspector", "Port scan" (disabled, "Coming soon").
- `App/HostsMapper/`
  - `HostsMapperView` + `HostsMapperViewModel`: big Connect/Disconnect toggle, status text, error banner, active profile picker (one-tap switch, which triggers a reload), and an entry list with swipe to disable/delete.
  - `EntryEditView`: hostname, IPv4, optional IPv6, enabled, note. Inline validation through `HostnameNormalizer`/`IPValidator`/`ProfileValidator`. The punycode result is shown when it differs.
  - `EntryTestButton`: `getaddrinfo` on a background thread with `AF_UNSPEC`. Shows resolved addresses and ✅/❌ against the mapped IP, with a note that the DNS cache may delay results.
  - `ProfilesView`: add, rename, delete (the active one cannot be deleted), duplicate.
  - `ImportExportView`: paste text or pick a file, preview the parsed entries plus a skipped-lines report (line no., text, reason), then confirm to merge into the active profile with duplicate handling shown. Export through `ShareLink` (a `.txt` file and plain text).
  - `QueryLogView`: reads `query-log.json` and refreshes on the Darwin notification. Newest first, with an outcome badge.
  - `SettingsView`: upstream DNS (validated IPv4/IPv6; rejects `198.18.0.0/15`, loopback, and empty) and Clear logs (deletes the file plus `sendProviderMessage("clearLogs")`).
  - `HelpView`: all module 1 known limitations plus the FORMERR choice in plain words.
- `App/Resources/Localizable.xcstrings`: every user-facing string in en + vi. No hard-coded literals in views (use `String(localized:)`/`LocalizedStringKey`).
- `README.md`: fill in Usage and Known limitations (module 1).

## Verification
- `scripts/ci.sh` green.
- `Tests/HostsMapperViewModelTests.swift`: with a fake `TunnelControlling` protocol, test connect refusal on empty, reload-after-save ordering, and the profile switch triggering a reload.
- Script check: every key in `Localizable.xcstrings` has a non-empty `vi` value (add it to `ci.sh`).
- 📱 Run on device with VoiceOver labels on the main toggle; verify Vietnamese UI with the device language set to Vietnamese.

## Review focus (controller)
- The app never edits extension-owned files except through the documented commands.
- The save → reload order is strict, and the reload is skipped when disconnected.
- No business logic duplicated from `Shared/` (validation is reused, not reimplemented).
