# Implementation report — phases 1–5

Date: 2026-12-14
Plan: `plans/261214-0924-testkit-ios-mvp/`
Status: phases 1–5 **DONE** (build + tests green). Phases 6–8 not started.

## Verification (run by the controller)

```
xcodegen generate
xcodebuild -scheme TestKit -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build   # BUILD SUCCEEDED
scripts/check-localizations.sh                     # localizations ok (191 keys)
python3 scripts/check-localization-coverage.py     # every key used in code exists
xcodebuild -scheme TestKitTests -destination '<iPhone sim>' test                               # 143 tests, 0 failures
```

`scripts/ci.sh` runs exactly the sequence above and exits 0.

## What was built

- **Phase 1** — `project.yml` (XcodeGen): app + `PacketTunnel` appex, static
  frameworks `TestKitShared` / `TunnelCore` / `ProxyCore`, hosted `TestKitTests`,
  schemes, `Config/Base.xcconfig` as the single source of placeholder ids,
  entitlements (network extension, app group, keychain group), `scripts/ci.sh`,
  `.gitignore`, README skeleton. Device build verified; `PacketTunnel.appex`
  Info.plist carries the packet-tunnel extension point and principal class.
- **Phase 2** — `Shared/`: `HostEntry`, `Profile`/`ProfilesDocument`/`AppSettings`,
  `HostnameNormalizer` + in-house RFC 3492 `Punycode`, `IPValidator`,
  `ProfileValidator`/`HostEntryValidator`, `AppGroupStore`, `HostsFileCodec`,
  query-log model. `TunnelCore/`: `MatchTable`, `DNSMessage` (compression-pointer
  loop protection, 255-byte names, EDNS0 OPT echo, FORMERR for multi-question),
  `IPv4UDPPacket` (checksums), `DNSResolverLogic`, `QueryLogBuffer`.
  102 tests including 20k fuzz iterations, RFC 3492 vectors, byte-exact
  response/checksum fixtures generated outside the Swift code.
- **Phase 3** — Real `PacketTunnelProvider`: DNS-only settings (single
  `198.18.0.1/32` route, `matchDomains` only when non-empty), read loop,
  `UpstreamForwarder` (64 in flight, `(port, txid)` key, 3 s timeout → SERVFAIL,
  byte-for-byte relay), `LogFlusher` (2 s debounce, no write while clean),
  `ExtensionLogger`, `ForwarderPendingMap` in `TunnelCore` with keying tests.
- **Phase 4** — Full English/Vietnamese Hosts Mapper UI: home tool list,
  connect toggle with status, entries CRUD + swipe, entry editor with inline
  validation and punycode hint, `getaddrinfo` test button, profiles, hosts-file
  import/export with skipped-line report, query log with outcome badges,
  settings (upstream validation), help. `TunnelManager` + `TunnelControlling`
  seam; `HostsMapperViewModel` saves JSON first and reloads the extension only
  when connected (asserted on one event timeline in tests).
- **Phase 5** — `ProxyCore` (NIO, 1 event-loop thread): `ProxyServer` (128
  connection cap, request/idle timeouts), `ProxyConnectionHandler` (plain HTTP
  with origin-form rewrite + hop-header stripping, CONNECT switch to raw relay),
  `UpstreamConnector` (hosts mapping first, original host preserved),
  `TunnelRelayHandler` with backpressure, `ProxyRuntime` (reloadable config,
  capture pause), SQLite `SessionWriter`/`SessionReader` (WAL, bounded queue
  500, 1 s batched transaction, keyset pagination, SQL filters, Darwin
  notification). Extension applies `NEProxySettings` only for a non-empty
  inspect list, starts/stops the listener with the list, and handles
  `clearCapture`/`pause`/`resume`/`wipe` commands. App: Inspector home (inspect
  and bypass lists, capture pause, clear, authorized-use warning once) and the
  sessions list (search, filters, lazy paging, refresh notification).
  41 new tests: capture store batching/cap/pagination/filters and in-process
  proxy integration (plain GET, origin form, CONNECT echo, mapped host, reset →
  failed, timeout, bad target, paused capture).

## Notes / deviations

- `QueryLogEntry` and the capture store live in `Shared` (not `TunnelCore` /
  `ProxyCore`) so the app can read them without linking NIO.
- Shared errors are mapped to an app-owned `EntryValidationError`; a hosted test
  bundle links `TestKitShared` a second time, so shared enum errors created by
  app code cannot be downcast inside the test bundle.
- SPM static products are merged into the static frameworks by Xcode, so targets
  must not link the same package product twice (this caused duplicate NIO
  symbols and, during phase 5, a missing `Crypto` product framework; the fix is
  to declare each product once). **Before phase 6**, wire `X509`/`Crypto` into a
  single target chain and re-verify the test scheme on the Simulator.
- Capture DB is opened read-only per page by the app instead of being held open,
  which removes the `0xdead10cc` risk without a `scenePhase` dance.

## Remaining

- Phase 6 (MITM: CA/onboarding, leaf certs, TLS decryption, body capture, detail
  screen, cache janitor), phase 7 (rewrite rules + editor + test rule), phase 8
  (cURL/HAR export, repeat request, pinning auto-bypass, masking, wipe docs,
  optional breakpoints).
- Device-only checklists from phases 3, 4 and 5 (📱) still need a real device.
- Open questions from the plan remain: Apple Team ID, and whether breakpoints
  (phase 8, optional) are in scope.
