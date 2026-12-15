---
phase: 6
title: "Phase 6: MITM-Capture"
status: done
priority: P1
effort: "3d"
dependencies: [5]
---

# Phase 6: MITM-Capture

## Goal
Add a Root CA with onboarding, on-the-fly leaf certs, TLS decryption for inspected non-bypassed hosts, streamed body capture to disk, and the session detail screen.

## Files to Create / Modify
- `Shared/CertificateAuthority.swift` (swift-certificates + swift-crypto, shared by app and extension):
  - `generateRoot()`: P-256, validity now−1 day to +10 years, CN `TestKit Root CA <6 random hex>`, BasicConstraints CA:true critical, KeyUsage keyCertSign+cRLSign critical, SubjectKeyIdentifier.
  - Keychain: the private key is stored as `kSecClassKey` (raw P-256 representation) with access group `$(AppIdentifierPrefix)com.pan.testkit.shared`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synchronizable. The CA cert DER goes in the App Group (`ca.cer`; it is public). No export path for the key anywhere in the code.
  - `issueLeaf(hostname)`: a fresh P-256 key per leaf (or one shared leaf key for memory), validity now−1 day to **+365 days** (iOS rejects server certs over 398 days), SAN dNSName = hostname (or iPAddress for IP literals), EKU serverAuth, KeyUsage digitalSignature, AuthorityKeyIdentifier, random 16-byte serial.
- `PacketTunnel/Proxy/LeafCertCache.swift`: LRU with max 200, thread-confined to the event loop.
- `PacketTunnel/Proxy/MITMHandler.swift`: on CONNECT, if the host matches inspect and not bypass, reply `200`, then add a server-side `NIOSSLServerHandler` with the leaf for the CONNECT host (use the SNI when present), ALPN `["http/1.1"]` only, then the HTTP/1.1 codec. Upstream uses a `NIOSSLClientHandler` with the system trust roots, `serverHostname` = original host, ALPN `http/1.1`, TCP to the mapped IP if any. A bypassed host keeps the phase 5 tunnel path.
- `PacketTunnel/Proxy/BodyCapture.swift`: streams each body part to the client/upstream immediately. Copies the first `bodyCaptureLimit` bytes to `AppGroup/Library/Caches/bodies/<sessionId>-{req,resp}.bin` through a `NonBlockingFileIO` thread pool of size 1. Sets `truncated` when the limit is exceeded. Never holds more than one chunk per direction in memory.
- `PacketTunnel/Proxy/CacheJanitor.swift`: at tunnel start and every 10 min, delete sessions and bodies older than `retentionDays`, then the oldest until under `cacheMaxBytes`.
- `CaptureStore`: add `headers` tables (request/response, name/value/order), `truncated` flags, and timing columns (connect, TLS, TTFB, total).
- App:
  - `App/Inspector/CertificateOnboardingView.swift`: step-by-step guide (en/vi). Export `ca.cer` through `ShareLink`; there is also an optional "Install via Safari" route (a tiny one-shot local HTTP server in the app serving `ca.cer` with `application/x-x509-ca-cert`, stopped after download). Then the Settings › General › VPN & Device Management → install steps, then Certificate Trust Settings → full trust. "Check trust" button: issue a test leaf for `trust-check.testkit.invalid`, `SecTrustCreateWithCertificates` with SSL policy for that name, **without** setting anchors, then `SecTrustEvaluateWithError`. Trusted means it passed.
  - `SessionDetailView`: Request/Response tabs → Overview, Headers, Body (JSON pretty-print with collapsible nodes, Raw, Hex for the first 64 KB, image preview, form-urlencoded table; gzip/deflate decoded with Compression/zlib for display only, br through `COMPRESSION_BROTLI`), and Timing. The body loads lazily from the file.
  - Persistent "MITM active" banner on all screens while the tunnel runs with a non-empty inspect list and the CA exists.

## Verification
- `scripts/ci.sh` green.
- Unit: `LeafCertTests` (SAN, EKU, validity ≤ 398 days, chain verifies against the root with swift-certificates `Verifier`), `CATrustCheckTests` (untrusted root → reports not trusted, with no crash on the Simulator), `BodyCaptureTests` (truncation boundary at exactly N, N+1).
- Integration: HTTPS through MITM against a local NIOSSL test server, with the test injecting a custom upstream trust root. Gzip body round-trip. WebSocket handshake captured, then frames passed through. **50 MB streaming download**: assert `task_vm_info.phys_footprint` growth < 20 MB during transfer.
- 📱 With `api.example.com`-style host inspected and the CA trusted, the request/response with body appears within 1 s. Apple domains show `bypassed`.

## Review focus (controller)
- The private key never leaves the Keychain (grep for any export/serialization of the key to file or share).
- The default Apple bypass is enforced in the extension even if the user removes it from the UI list (hard floor).
- The upstream TLS keeps certificate verification on. The MITM side never weakens upstream validation.
- Memory: no `collect(upTo:)` of whole bodies; check every handler.
