---
phase: 5
title: "Phase 5: Proxy-Passthrough"
status: done
priority: P1
effort: "2d"
dependencies: [3, 4]
---

# Phase 5: Proxy-Passthrough

## Goal
Add a local HTTP proxy with CONNECT pass-through (no decryption) for inspect domains only, metadata capture into SQLite, and a sessions list in the app.

## Files to Create / Modify
- `project.yml`: add SPM packages with `exactVersion` (look up the latest stable tags at implementation time and record them in README): swift-nio, swift-nio-ssl, swift-certificates, swift-crypto. Add a `ProxyCore` static framework (sources `PacketTunnel/Proxy/`) depending on NIOCore/NIOPosix/NIOHTTP1. It has no NetworkExtension import.
- `Shared/InspectSettings.swift` (controller-approved Shared change): `inspectDomains`, `bypassDomains` (default Apple list: `apple.com`, `icloud.com`, `mzstatic.com`, `apple-cloudkit.com`, `cdn-apple.com`, `itunes.apple.com`, `push.apple.com`), `bodyCaptureLimit = 1 MB`, `cacheMaxBytes = 200 MB`, `retentionDays = 3`, `captureEnabled`.
- `PacketTunnel/Proxy/ProxyServer.swift`: NIO `ServerBootstrap` on `127.0.0.1:9090`, a 1-thread event loop group, max 128 concurrent connections, idle timeout 60 s.
- `PacketTunnel/Proxy/HTTPProxyHandler.swift`: plain HTTP/1.1 forward (absolute-form URI → origin-form, strip `Proxy-*` hop headers). `CONNECT host:port` → raw bidirectional TCP glue, with backpressure via `autoRead` toggling on writability. WebSocket upgrade over plain HTTP is passed through after the handshake is captured.
- `PacketTunnel/Proxy/UpstreamConnector.swift`: resolve the target through the hosts MatchTable first (mapped IP), else system DNS. Keeps the original host for the Host header and (phase 6) SNI.
- `PacketTunnel/Proxy/CaptureStore.swift`: SQLite (`import SQLite3`) at `AppGroup/capture.sqlite`, WAL mode. Table `sessions(id, startedAt, durationMs, scheme, method, host, port, path, status, reqBytes, respBytes, state[decrypted|bypassed|failed|tunnel], hasRewrite, error)`. Writes are batched through a bounded queue (max 500 pending; beyond that, drop and count) and flushed every 1 s in one transaction, then a Darwin notification `com.pan.testkit.sessions-updated`. The DB is closed when the tunnel stops.
- `PacketTunnelProvider.swift`: tunnel start condition per plan decision 2. Build `NEProxySettings` (`httpEnabled`, `httpsEnabled`, server `127.0.0.1:9090`, `matchDomains = inspectDomains` normalized, `excludeSimpleHostnames`) only when the list is non-empty. The DNS settings rule is unchanged. `reload` applies both lists and stops the tunnel if both become empty. Start or stop the proxy server on demand.
- `App/Inspector/`: `InspectorHomeView` (inspect-domain list editor, capture pause/resume, clear), `SessionsListView` + `SessionsStore` (read-only SQLite, pages of 100 by `startedAt DESC`, `List` with lazy loading on scroll, search/filter on host/method/status class/text/has-rewrite run as SQL `WHERE`). Replace the Home "HTTP inspector" placeholder with the real card.
- `README.md` / `HelpView`: module 2 limitations, plus the authorized-use warning shown on first open of the Inspector.

## Verification
- `scripts/ci.sh` green.
- `Tests/ProxyIntegrationTests.swift` (Simulator, in-process): start `ProxyServer` on an ephemeral port plus a local NIO HTTP test server. Cover plain GET through the proxy, CONNECT to a local TLS-less echo server, upstream connection reset → session `failed`, upstream timeout, and that a mapped host connects to the mapped IP (the test server is bound to 127.0.0.2 or a different port, with the mapping pointing there).
- `Tests/CaptureStoreTests.swift`: batch flush, bounded queue drop, pagination order.
- 📱 With `example.com` inspected, Safari shows `tunnel` sessions for https and full metadata for http. A non-inspected site does not appear. Wi-Fi proxy settings stay untouched.

## Review focus (controller)
- The proxy is never configured with an empty `matchDomains`. DNS-only mode is unchanged when the inspect list is empty (rerun the phase 3 device checklist).
- No unbounded buffers: check every `ByteBuffer` accumulation path.
- SQLite access in the app is read-only and every statement is finalized. Watch for `0xdead10cc` (the app holding a lock on the App Group file while suspended): the app closes the DB on `scenePhase == .background`.
