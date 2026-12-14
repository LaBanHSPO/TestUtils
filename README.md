# TestKit

iOS toolbox for mobile testing and security. Module 1 is **Hosts Mapper**: map
`hostname -> IP` on iPhone like `/etc/hosts`. Module 2 is the **Traffic
Inspector**: a local HTTP proxy with metadata capture for the domains you
choose (decryption/rewrite/HAR are the remaining phases, see "Status").

- Swift 5.9+, SwiftUI, iOS 16+
- App + PacketTunnel Network Extension, data shared through an App Group
- Module 1: no third-party dependencies. Module 2: pinned Swift packages (below)

## Status

| Phase | Scope | State |
|---|---|---|
| 1 | Project scaffold (XcodeGen, 3 static cores, device build + tests) | done |
| 2 | DNS core (normalizer, punycode, match table, DNS + IPv4/UDP codecs, hosts file) | done |
| 3 | Packet tunnel provider (DNS-only, forwarding, hot reload, query log) | done |
| 4 | Hosts Mapper UI (en + vi, profiles, import/export, query log, settings, help) | done |
| 5 | Local proxy + CONNECT tunnel + metadata capture + sessions list | done |
| 6 | Root CA, MITM decryption, body capture to disk, session detail | not started |
| 7 | Rewrite rules (header/body/status/map local/map remote/delay/block) | not started |
| 8 | cURL/HAR export, repeat request, pinning auto-bypass, masking, wipe | not started |

So today HTTPS sessions appear with metadata only (`tunnel`/`bypassed`); bodies
and the detail screen arrive with phase 6.

## Requirements

- Xcode 15 or newer (developed against Xcode 26.3), iOS 16+ device
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- A paid Apple Developer account (Network Extensions entitlement)

Pinned packages (module 2), resolved with `exactVersion` in `project.yml`:

| Package | Version |
|---|---|
| swift-nio | 2.106.0 |
| swift-nio-ssl | 2.38.1 |
| swift-certificates | 1.22.0 |
| swift-crypto | 5.2.0 |
| swift-asn1 (transitive) | 1.7.6 |
| swift-atomics / swift-collections / swift-system (transitive) | 1.3.1 / 1.7.7 / 1.9.1 |

## Generate the project

```bash
brew install xcodegen
cp Config/Signing.example.xcconfig Config/Signing.xcconfig   # fill in DEVELOPMENT_TEAM
xcodegen generate
open TestKit.xcodeproj
```

`Config/Base.xcconfig` is the single source of truth for the placeholder
identifiers (`com.pan.testkit`, `com.pan.testkit.PacketTunnel`,
`group.com.pan.testkit`, keychain group `com.pan.testkit.shared`).
`Config/Signing.xcconfig` is untracked.

## Build and test

```bash
scripts/ci.sh
```

The script generates the project, builds the app for a device without signing,
checks that every localized key exists in both English and Vietnamese and that
every key used in code is in the catalog, and runs the unit and in-process proxy
integration tests on the first available iPhone simulator. A Network Extension
cannot run on the Simulator, so tunnel behaviour is verified on a real device
with the checklist for each phase.

## Manual Xcode steps (capabilities and signing)

1. Select the `TestKit` target → Signing & Capabilities → choose your team.
2. Repeat for the `PacketTunnel` target with the same team.
3. In the Apple Developer portal, for **both** App IDs (app and extension):
   - enable **Network Extensions** and tick **Packet Tunnel**;
   - enable **App Groups** and create `group.com.pan.testkit`, adding it to both;
   - enable **Keychain Sharing** with `com.pan.testkit.shared` on both App IDs.
4. Regenerate the provisioning profiles (`Xcode → Settings → Accounts →
   Download Manual Profiles`, or let automatic signing refresh them).
5. Connect a device, run the `TestKit` scheme, then open the app and follow the
   device checklist for the current phase.

## Usage — Hosts Mapper (module 1)

1. Open **Hosts Mapper**. The app creates a `Default` profile on first launch.
2. Tap **Add entry** (or the ⋯ menu): hostname, IPv4, optional IPv6, note.
   - `api.example.com` matches exactly that name.
   - `*.example.com` matches subdomains only, **not** `example.com` itself.
   - International names are stored as punycode (`bücher.de` → `xn--bcher-kva.de`).
3. Tap **Connect**. Only DNS for the mapped suffixes is captured; all data
   traffic keeps its normal route. With no enabled entries the app refuses to
   connect and says why.
4. Use the **Test mapping** button on an entry to see what `getaddrinfo` returns
   (it goes through the tunnel, so a mismatch usually means a DNS cache).
5. **Profiles** (Staging, UAT…) switch with one tap and reload the extension.
6. **Import / export** handles hosts files (`#` comments, several names per
   line, IPv6 lines) and reports every skipped line with its line number.
7. **Query log** shows the last 200 DNS queries as mapped / forwarded / dropped
   / failed. **Settings** changes the upstream DNS (default `1.1.1.1`) and clears
   the log. **Help** contains the same limitations as below.

### DNS behaviour worth knowing

- A mapped host answers `A` with the mapped IPv4, `AAAA` with the mapped IPv6
  (or an empty NOERROR when none is set), TTL 60 seconds.
- For a mapped host, `HTTPS`/`SVCB` (type 65) and every other record type get an
  empty NOERROR and are never forwarded, because the real answer would leak the
  real IP inside `ipv4hint`.
- Names that reach the tunnel but are not mapped (suffix matching is not exact,
  e.g. `x.api.example.com` when only `api.example.com` is mapped) are forwarded
  to the upstream DNS and relayed byte-for-byte; a 3 s timeout replies SERVFAIL.
- A query with more than one question is answered with **FORMERR** (documented
  choice; normal clients never send one).
- The tunnel starts when there is at least one enabled host entry **or** at
  least one inspect domain. `dnsSettings` is only applied when the host list is
  non-empty, so DNS is never captured for an empty list. Disabling the last
  entry and the last inspect domain stops the tunnel.

## Usage — Traffic Inspector (module 2, phase 5)

1. Open **Traffic Inspector** and add one or more **inspect domains**
   (`api.example.com`). Only those domains are routed to the local proxy
   (127.0.0.1:9090) by the system; everything else stays direct.
2. The **Bypass** list is tunneled but never decrypted. Apple domains
   (`apple.com`, `icloud.com`, `mzstatic.com`, …) are a hard floor that the
   extension always re-adds.
3. Connect the tunnel (from Hosts Mapper). Plain HTTP requests are proxied with
   the request line rewritten to origin form and `Proxy-*` hop headers removed.
   `CONNECT` is passed through as a byte tunnel. **Pause capture** keeps proxying
   but stops writing sessions.
4. **Sessions** lists method, host, path, status, duration, bytes, state
   (`tunnel` / `bypassed` / `failed`) with search plus filters for method,
   status class and "rewritten only". Rows page from disk 100 at a time.
5. **Clear sessions** deletes the capture database (through the extension while
   it runs, directly on disk when it does not).

Capture data lives in `group.com.pan.testkit/capture.sqlite` (WAL). The
extension is the only writer and batches writes (bounded queue, 1 s flush); the
app opens it read-only per page, so it never holds a lock while suspended.

## Known limitations — Hosts Mapper

- iOS allows only one VPN at a time: this conflicts with a company VPN or
  another tool such as Surge.
- DNS cache: right after connecting, apps may still use the old IP until the TTL
  expires. Tip: toggle Airplane mode or restart the app.
- Not covered: iCloud Private Relay, apps or browsers with their own DNS-over-
  HTTPS (for example Chrome Secure DNS), and apps that connect to a hard-coded
  IP.
- A Network Extension does not run on the Simulator; test on a real device.
- The DNS reply path does not implement TCP fallback, so responses larger than
  the advertised UDP size are not retried over TCP.

## Known limitations — Traffic Inspector

- Phase 5 records metadata only: HTTPS bodies need the MITM phase.
- Apps that ignore the system proxy (raw sockets, some native networking stacks,
  QUIC/HTTP3, non-HTTP protocols) are not captured. The proxy only handles TCP
  HTTP/1.1.
- The proxy closes the client connection after each plain HTTP response instead
  of keeping it alive; HTTP/2 and HTTP/3 clients fall back or fail.
- Only one VPN configuration is active at a time on iOS.
- Private Relay and DNS-over-HTTPS apps can bypass the DNS mapper.

## Privacy

All data stays on the device. There is no analytics and no tracking; the only
network traffic is your own DNS queries, the upstream DNS server you configure,
and the proxied requests. Only test apps and environments you are authorised to
test.
