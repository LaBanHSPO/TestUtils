---
title: "TestKit iOS MVP — Hosts Mapper + Traffic Inspector"
description: "SwiftUI toolbox app with a PacketTunnel extension: DNS-only host mapping (module 1) and a local MITM proxy for selected domains (module 2)."
status: in-progress
priority: P1
effort: "~12-15 agent-days"
tags: [ios, network-extension, dns, mitm, swiftui]
created: 2026-12-14
---

# TestKit iOS MVP

## Overview

Greenfield repo (only an initial commit). The full requirement text the user gave is the source of truth and is saved verbatim in [requirements.md](./requirements.md). Phase files add decisions and order; they never relax a requirement there. Implementer agents execute one phase at a time. The controller session reviews each phase before the next one starts (see "Review protocol").

## Locked architecture decisions (reviewer-owned; do not change without asking)

1. **Testable cores as static frameworks** with no NetworkExtension import: `TestKitShared` (models, App Group storage, hostname normalization), `TunnelCore` (DNS parse/build, IPv4/UDP, MatchTable, log ring buffer), `ProxyCore` (module 2, NIO-based). The app and the extension stay thin. Unit and integration tests run on the iOS Simulator against these frameworks. NE behaviour itself is checked by hand on a device.
2. **Tunnel start condition** = at least one enabled host entry **or** at least one inspect domain. `dnsSettings` is set **only** when the host match-domain list is non-empty, and `proxySettings` is set **only** when the inspect list is non-empty. Neither is ever set with an empty `matchDomains`. This extends rule 3 of the brief to the two-module case.
3. **Dependencies**: module 1 phases (1–4) add zero packages. From phase 5 on, SPM packages pinned with `exactVersion` in project.yml: swift-nio, swift-nio-ssl, swift-certificates, swift-crypto (plus swift-asn1, which swift-certificates pulls in). NIO and NIOSSL link only into `ProxyCore`/extension. The app links swift-certificates/swift-crypto for CA generation. This is the brief's module 2 allowance, read narrowly.
4. **NIO footprint**: one `MultiThreadedEventLoopGroup(numberOfThreads: 1)`. No `NIOTransportServices` (it is not on the allowed list).
5. **Capture store**: SQLite through the system `libsqlite3` (not third-party) in the App Group, with bodies as files under `Caches/bodies/`. The extension is the only writer. The app opens it read-only, plus delete/wipe through a provider message. This is how pagination from disk works.
6. **App↔extension signalling**: `sendProviderMessage` for app→ext commands (`reload`, `wipe`, `pause`, and so on, JSON-encoded command names, no payload data per brief). A Darwin notification (`CFNotificationCenter` Darwin center) for ext→app "logs/sessions updated".
7. **DNS forwarding**: one `NWConnection` (UDP) per in-flight query, at most 64 concurrent (drop beyond that), each with a 3 s timer that replies SERVFAIL. The pending map is keyed by `(clientPort, txid)`. Upstream DNS may not be `198.18.0.0/15` or loopback; it is validated in Settings.

## Phases

| # | Phase | Status |
|---|-------|--------|
| 1 | [Phase 1: Project-Scaffold](./phase-01-project-scaffold.md) | Done (implemented, verified) |
| 2 | [Phase 2: DNS-Core](./phase-02-dns-core.md) | Done (implemented, verified) |
| 3 | [Phase 3: Tunnel-Provider](./phase-03-tunnel-provider.md) | Done (implemented, verified) |
| 4 | [Phase 4: HostsMapper-UI](./phase-04-hostsmapper-ui.md) | Done (implemented, verified) |
| 5 | [Phase 5: Proxy-Passthrough](./phase-05-proxy-passthrough.md) | Done (implemented, verified) |
| 6 | [Phase 6: MITM-Capture](./phase-06-mitm-capture.md) | Done (reviewed 2026-12-15, fixes verified) |
| 7 | [Phase 7: Rewrite-Rules](./phase-07-rewrite-rules.md) | Done (reviewed 2026-12-15, fixes verified) |
| 8 | [Phase 8: Export-Safety-Polish](./phase-08-export-safety-polish.md) | Done (breakpoints excluded; reviewed 2026-12-15) |

Dependencies: 1 → 2 → {3, 4 can run in parallel: 3 owns `PacketTunnel/`, 4 owns `App/`; `Shared/` is frozen after phase 2, and changes there go through the controller} → 5 → 6 → 7 → 8.

## Review protocol (controller)

For every phase the implementer ends with `Status: DONE | DONE_WITH_CONCERNS | BLOCKED | NEEDS_CONTEXT` and a short report in `plans/reports/`. The controller then:
1. Runs the phase's Verification commands itself (build + tests). It does not trust the report.
2. Reviews the diff against requirements.md and this plan's locked decisions, using the phase's "Review focus" list.
3. Records findings in `plans/reports/<date>-review-phase-NN.md`. A blocker sends the phase back to the same implementer with the findings. The next phase starts only after a clean review.
4. Device-only checks (marked 📱) go to the user as a manual checklist, since an NE cannot run on the Simulator.

Standard verification commands (defined in phase 1, `scripts/ci.sh`):
- `xcodegen generate`
- `xcodebuild -scheme TestKit -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build`
- `xcodebuild -scheme TestKitTests -destination 'platform=iOS Simulator,name=<installed iPhone>' test`

## Success Criteria

- [ ] All module 1 acceptance criteria in requirements.md pass (unit tests in CI plus 📱 device checklist).
- [ ] All module 2 acceptance criteria pass (integration tests in CI plus 📱 device checklist).
- [ ] README and the in-app Help list every known limitation from both modules, in English and Vietnamese UI strings.
- [ ] No phase merged with failing build, failing tests, or open review blockers.

## Open questions for the user

1. Apple Team ID for signing. The plan uses `DEVELOPMENT_TEAM` from an untracked `Config/Signing.xcconfig`, which the user fills in.
2. Is installing XcodeGen with `brew install xcodegen` on this Mac acceptable? It is not installed now.
3. Are breakpoints (phase 8, optional) in or out of this MVP? The plan treats them as last and skippable.

<!-- slug: testkit-ios-mvp -->
