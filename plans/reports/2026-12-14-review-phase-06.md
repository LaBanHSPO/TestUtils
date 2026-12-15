# Review report — phase 6 (MITM capture)

Date: 2026-12-14
Plan: `plans/261214-0924-testkit-ios-mvp/`
Status: **DONE WITH CONCERNS** (build + 166 tests green)

## Verification run by the controller

```
scripts/ci.sh
  xcodegen generate
  xcodebuild -scheme TestKit -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
  scripts/check-localizations.sh                       # 257 keys, en + vi
  python3 scripts/check-localization-coverage.py       # every key in code exists
  xcodebuild -scheme TestKitTests -destination '<iPhone sim>' test
                                                       # 166 tests, 0 failures
```

The first pass was not green: `MITMIntegrationTests.swift` had type errors, the
test helper handlers were not removable, body-capture futures were recorded
after the session snapshot, the 50 MB test collected the whole body in memory,
and the WebSocket requirement had no implementation or test. These were fixed
before this report:

- `MITMCaptureTracker` holds both body-capture futures and only then calls
  `SessionFinisher.finish()`, so `requestBodyCaptured`/`responseBodyCaptured`
  and truncation flags are never lost to a background file write.
- Client/upstream handlers are `RemovableChannelHandler`; the test collectors
  too.
- Streaming backpressure now resumes upstream `autoRead` from a
  `ClientWritabilityWatcher` on the client channel; the 50 MB test no longer
  deadlocks and the test client discards body bytes instead of accumulating
  50 MB.
- HTTP/1.1 upgrade (101) switches both TLS-decrypted legs to
  `MITMByteRelayHandler`; the handshake (status + headers) is captured and
  frames pass through. New integration test covers this.
- Detail screen: bodies load per tab (lazy), JSON has tree + pretty modes,
  form-urlencoded bodies render as a table.

## What phase 6 now covers

- Root CA (P-256, 10 years, CA:true, keyCertSign+cRLSign, SKI) in the shared
  Keychain as an opaque `SecKey`; public `ca.cer` in the App Group.
- On-the-fly leaf certs: fresh P-256 key, SAN (dNSName/iPAddress), serverAuth
  EKU, digitalSignature, AKI, 16-byte random serial, 366-day validity (inside
  iOS's 398-day limit). LRU cache of 200 NIOSSL contexts.
- CONNECT decryption for inspected, non-bypassed hosts; bypassed hosts keep the
  phase 5 byte tunnel; Apple floor still enforced by `InspectSettings`.
- Upstream leg uses `NIOSSLClientHandler` with full verification and default
  trust roots (tests pin a local root); ALPN `http/1.1` only.
- Body capture streams the first N bytes to
  `AppGroup/Library/Caches/bodies/<session>-req|resp.bin` through a one-thread
  `NonBlockingFileIO`; truncated is set on the first byte beyond the limit.
- Capture DB migration adds header rows, truncation flags, timing columns;
  janitor runs at proxy start and every 10 minutes (age + size, deletes body
  files with rows).
- Onboarding (en/vi) with share sheet + one-shot local Safari download, trust
  check through `SecTrustEvaluateWithError` on a throwaway leaf, persistent
  MITM banner.
- Session detail: headers (masked by default), bodies (raw/hex/JSON tree/pretty/
  image/form table, gzip/deflate/brotli display decode), timing, truncation.
- WebSocket upgrade handshake captured, frames relayed unchanged.

## Concerns / deviations

1. **`swift-certificates` / `swift-crypto` are not linked.** The plan's locked
   dependency decision named them, but a clean Xcode 26.2 build of the
   transitive `Crypto` package product fails (the `Crypto_*_PackageProduct`
   wrapper has no binary, so the `X509` product link fails). The implementation
   keeps the CA dependency-free with `Security`/`CryptoKit` plus a tested DER
   encoder. This is documented in README. Revisit when the Xcode/SwiftPM
   integration issue is fixed.
2. **SNI is not re-read from the ClientHello.** The leaf is issued for the
   CONNECT host, which is the common case; a client that sends a different SNI
   inside the tunnel would see a hostname mismatch. Add ClientHello parsing
   before widening the inspect list.
3. `CacheJanitor` is implemented inside `ProxyServer`/`SessionWriter` rather
   than as the named file in the phase plan; behaviour matches the checklist.
4. Device-only checklist (📱 trusted CA, real app request/response < 1 s,
   Apple host bypassed) still needs a real iPhone.

## Next

Phase 7: rewrite rules (rule sets, match model, header/body/status/map
local/map remote/delay/block, rule engine + JSONPath, editor and test-rule
diff).
