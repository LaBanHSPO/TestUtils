---
phase: 1
title: "Phase 1: Project-Scaffold"
status: done
priority: P1
effort: "0.5d"
dependencies: []
---

# Phase 1: Project-Scaffold

## Goal
Get a generated Xcode project (app, extension, three static framework cores, test target) that builds for device without signing and runs an empty test suite on the Simulator.

## Files to Create
- `project.yml`: XcodeGen spec. Targets:
  - `TestKit` (application, iOS 16, bundle `com.pan.testkit`), sources `App/`, embeds `PacketTunnel`.
  - `PacketTunnel` (app-extension, bundle `com.pan.testkit.PacketTunnel`, `NSExtensionPointIdentifier = com.apple.networkextension.packet-tunnel`, principal class `$(PRODUCT_MODULE_NAME).PacketTunnelProvider`).
  - `TestKitShared` (`library.static` framework, sources `Shared/`), linked by app and extension.
  - `TunnelCore` (`library.static`, sources `PacketTunnel/Core/`), linked by extension and tests. It must not `import NetworkExtension`.
  - `TestKitTests` (bundle.unit-test, sources `Tests/`, hosted by `TestKit` so the App Group is available, depends on both cores).
  - Schemes `TestKit` and `TestKitTests`.
  - Bundle ids, team, and app group come from `Config/Base.xcconfig` (placeholders) plus untracked `Config/Signing.xcconfig` (`DEVELOPMENT_TEAM`). Commit `Config/Signing.example.xcconfig`.
- `App/TestKit.entitlements` and `PacketTunnel/PacketTunnel.entitlements`: `com.apple.developer.networking.networkextension = [packet-tunnel-provider]`, `com.apple.security.application-groups = [group.com.pan.testkit]`, `keychain-access-groups = [$(AppIdentifierPrefix)com.pan.testkit.shared]` (added now so phase 6 needs no capability change).
- `App/TestKitApp.swift` (placeholder home), `PacketTunnel/PacketTunnelProvider.swift` (stub that calls completion with an error "not implemented"), `Shared/Constants.swift` (app group id, file names, virtual IPs `198.18.0.1`/`198.18.0.2`, port 9090, keychain group). Every placeholder string lives in exactly one place.
- `App/Resources/Localizable.xcstrings` with `en` + `vi` and one sample key.
- `Tests/SmokeTests.swift` with one trivial test.
- `scripts/ci.sh`: `xcodegen generate`, device build with `CODE_SIGNING_ALLOWED=NO`, Simulator test (pick the first available iPhone simulator via `xcrun simctl list devices available -j`).
- `.gitignore` (`*.xcodeproj`, `DerivedData`, `Config/Signing.xcconfig`, `.build`).
- `README.md` skeleton: requirements, `brew install xcodegen`, generate, and a **manual Xcode steps** section (team selection, enabling Network Extensions › Packet Tunnel, App Groups, Keychain Sharing on both App IDs in the developer portal, and regenerating provisioning profiles). Include a placeholder "Known limitations" heading.

## Tasks & Steps
1. Install XcodeGen if missing (`brew install xcodegen`). Ask the controller first if brew is unavailable.
2. Write the files above. Keep the `.xcodeproj` out of git.
3. Run `scripts/ci.sh` until green.

## Verification
- `scripts/ci.sh` exits 0.
- `plutil -p` on the built `PacketTunnel.appex/Info.plist` shows the correct extension point.

## Review focus (controller)
- The extension's principal class string resolves. Entitlement keys are spelled exactly right.
- `TunnelCore` has no NetworkExtension import. The static framework targets are not embedded (static libraries must not be copied into the bundle).
- No hand-written `.pbxproj` is committed.
