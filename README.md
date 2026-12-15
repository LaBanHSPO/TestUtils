# TestKit

iOS toolbox for mobile testing and security. Module 1 is **Hosts Mapper**: map
`hostname -> IP` on iPhone like `/etc/hosts`. Module 2 is the **Traffic
Inspector**: a local HTTP/HTTPS proxy that captures, inspects and rewrites
traffic for the domains you choose. Breakpoints are not part of this MVP.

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
| 6 | Root CA, MITM decryption, body capture to disk, session detail | done |
| 7 | Rewrite rules (header/body/status/map local/map remote/delay/block) | done with concerns |
| 8 | cURL/HAR export, repeat request, pinning auto-bypass, masking, wipe, capture settings | done (breakpoints out of MVP scope) |

HTTPS traffic for inspected domains is decrypted after the user trusts the
TestKit Root CA; sessions show request/response headers, bodies (up to the
capture limit), timing, WebSocket handshakes and a browser/CLI-style detail
screen. Ordered rewrite rules can edit headers, bodies (regex and JSON path),
status, delay, block, Map Local and Map Remote. Copy as cURL, HAR export (one
session or the whole filtered list), repeat request and masked-by-default
exports are available from the session screens.

## Requirements

- Xcode 15 or newer (developed against Xcode 26.3), iOS 16+ device
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`
- A paid Apple Developer account (Network Extensions entitlement)

Pinned packages (module 2), resolved with `exactVersion` in `project.yml`:

| Package | Version |
|---|---|
| swift-nio | 2.106.0 |
| swift-nio-ssl | 2.38.1 |
| swift-atomics / swift-collections / swift-system (transitive) | 1.3.1 / 1.7.7 / 1.9.1 |

The root CA and leaf certificates are built with the system `Security` and
`CryptoKit` frameworks plus a small, tested DER encoder in `Shared/`
(`CertificateDER.swift`). An earlier attempt to link `swift-certificates` and
`swift-crypto` hit an Xcode package-product wrapper problem (the transitive
`Crypto` product framework was not linked on a clean build), so the MVP keeps
the CA dependency-free. The root private key still only exists as an opaque
`SecKey` in the shared Keychain; it is never serialized to a file.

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

## Xcode Cloud

The generated `TestKit.xcodeproj` (shared schemes and `Package.resolved`) and the
generated `Info.plist` files are committed, so Xcode Cloud can read the project
when a workflow is created. `project.yml` stays the source of truth:
`ci_scripts/ci_post_clone.sh` installs XcodeGen and regenerates the project on
every cloud build. After editing `project.yml`, run `xcodegen generate` and
commit the regenerated project too.

Suggested workflows:

- **Test**: scheme `TestKitTests`, action *Test* on an iOS Simulator (iPhone).
- **Archive**: scheme `TestKit`, action *Archive* for iOS. Xcode Cloud signs
  with automatic signing and your team, which is why `Config/Signing.xcconfig`
  is not needed in the cloud. The App IDs still need the capabilities listed
  below.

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

## Usage — Traffic Inspector (module 2, phase 6)

1. Open **Traffic Inspector** and add one or more **inspect domains**
   (`api.example.com`). Only those domains are routed to the local proxy
   (127.0.0.1:9090) by the system; everything else stays direct.
2. The **Bypass** list is tunneled but never decrypted. Apple domains
   (`apple.com`, `icloud.com`, `mzstatic.com`, …) are a hard floor that the
   extension always re-adds.
3. Open **Certificate** and follow the four steps: export/share `ca.cer` (or
   use the one-shot local Safari download), install the profile, enable full
   trust in Settings > General > About > Certificate Trust Settings, then tap
   **Check trust**. The app issues a throwaway leaf and asks the system trust
   evaluator, so no guessing is involved.
4. Connect the tunnel (from Hosts Mapper). Plain HTTP is proxied with the
   request line rewritten to origin form and `Proxy-*` hop headers removed.
   `CONNECT` is a byte tunnel for bypassed hosts and a TLS-interception pipeline
   (`decrypted`) for inspected hosts when the CA is trusted and present.
   **Pause capture** keeps proxying but stops writing sessions.
5. **Sessions** lists method, host, path, status, duration, bytes, state
   (`decrypted` / `bypassed` / `tunnel` / `failed`) with search plus filters for
   method, status class and "rewritten only". Rows page from disk 100 at a time.
6. Tap a session for Overview / Request / Response / Timing. Headers and bodies
   load lazily; JSON has tree and pretty views, bodies have raw/hex/image/
   form-urlencoded views, gzip/deflate/brotli are decoded for display, and
   Authorization/Cookie/password-like values are masked unless "show sensitive"
   is on.
7. WebSocket handshakes are captured (status 101 + headers) and frames pass
   through unchanged.
8. **Clear sessions** deletes the capture database (through the extension while
   it runs, directly on disk when it does not).
9. **Capture limits** (Traffic Inspector): body capture limit (256 KB / 1 MB /
   5 MB / 10 MB), cache size cap (100 / 200 / 500 MB) and retention (1 / 3 / 7 /
   14 days). Each change is saved to `inspect-settings.json` and followed by a
   `reload` command; the screen also shows the cache currently in use.
10. **Wipe all data** (after a confirmation) deletes sessions, bodies, the query
    log, the pinning auto-bypass list and every Map Local file.

### Export and masking

- Authorization, Proxy-Authorization, Cookie and Set-Cookie headers, token-like
  query parameters (`token`, `access_token`, `api_key`, `apikey`, `key`,
  `password`, `secret`, `sig`, `signature`, case-insensitive, plus any name
  matching `pass(word)?|secret|token|api[_-]?key`) and password-like JSON /
  form-urlencoded fields are masked on screen until **Show sensitive values**.
- Every export (**Copy as cURL**, **Export HAR**, **Export HAR (all)** from the
  sessions list) first asks **Include sensitive values?**. Masked is the
  default; including them makes the cURL command runnable as-is.
- cURL quotes every argument with POSIX single quotes (including `-X 'METHOD'`).
  A body that is not plain UTF-8 text (binary, NUL or control bytes) is written
  to a sibling file and sent with `--data-binary @file`; the script and the body
  file are shared together.
- HAR 1.2: non-UTF-8 bodies are base64 with `encoding: "base64"` on both
  `response.content` and `request.postData` (the latter is an extension, noted in
  its `comment`); compressed bodies are decoded first; truncated captures carry
  `comment: "truncated"`. **Export HAR (all)** exports the current filter, paged
  from disk and streamed into the file.
- Exported files are written to a temporary folder and deleted as soon as the
  share sheet closes.

### Repeat request

**Repeat request** in a session opens an editor pre-filled with the method, URL,
headers and captured body. Headers and text bodies can be edited; binary bodies
are sent byte-exact; a body that was truncated at capture cannot be repeated (the
editor explains why). The request is sent with an ephemeral `URLSession` (no
cookie storage, no cache) and the status, headers and body (first 5 MB) are
shown. If the host is inspected, the repeat goes through the proxy and is
captured too.

### SSL pinning auto-bypass

After 3 client-side TLS handshake failures for one host within 10 minutes, the
extension adds the host to `auto-bypass.json` (at most 500 hosts), records a
`bypassed` session with error `possible pinning`, and posts a Darwin
notification. The app shows a one-time banner "<host> was bypassed (possible
SSL pinning)" and lists auto-bypassed hosts in Traffic Inspector; removing one
reloads the extension so the host is decrypted again. The Apple floor is never
affected.

Capture data lives in `group.com.pan.testkit/capture.sqlite` (WAL) and body
prefixes in `Library/Caches/bodies/`. The extension is the only writer and
batches writes (bounded queue, 1 s flush); the app opens the database read-only
per page, so it never holds a lock while suspended. A janitor runs at proxy
start and every 10 minutes: sessions older than the retention window and the
oldest rows (with their body files) are removed until the cache is under its
size cap.

## Usage — Rewrite rules (module 2, phase 7)

1. Open **Traffic Inspector > Rewrite rules**. Rule sets are ordered lists; the
   active set is used by the extension (a profile may point at a set, otherwise
   the document's active set applies).
2. A rule matches on scheme, host (exact or `*.example.com`), path (exact /
   prefix / regex), method, query, header value or body text.
   **Order semantics:** every enabled matching rule applies, from top to bottom,
   and the actions inside a rule run in order, each seeing the result of the
   previous one. Map Local and Block answer immediately and skip every later
   action and rule. Delays add up (capped at 60 s).
3. Request and response actions are separate: add/replace/remove header,
   replace body (full, regex with `$1` captures, JSON path set/delete), set
   status, Map Local (serve a file from `MapLocal/` without connecting
   upstream), Map Remote (scheme/host/port/path), delay and block (status or
   drop). Map Local and Block short-circuit the rest of that request.
   **Map Remote and the query:** a Map Remote path keeps the original query
   string unless the path itself contains `?`, in which case the query after
   `?` replaces the original one.
   The editor validates regexes, status codes (100–599) and delays (0–60000 ms)
   and keeps **Save** disabled while any value is invalid; nothing is clamped
   silently.
4. Body actions buffer up to the capture limit. Larger bodies pass through
   unchanged and the session records `rewriteSkipped(tooLarge)`.
5. In a session, **Create rule from this request** pre-fills host/path/method.
   **Test rules** applies the active set to the captured response and shows a
   before/after status, header and body view.
6. Header changes recompute `Content-Length` and remove `Transfer-Encoding` /
   `Content-Encoding` when the body is edited.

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

- HTTPS bodies appear only after the TestKit Root CA is installed **and**
  fully trusted; otherwise inspected hosts keep their usual TLS connection and
  only CONNECT metadata is recorded.
- The CA private key lives in the shared Keychain. Removing the app also removes
  the ability to decrypt old captures; reinstall creates a new root, which must
  be trusted again.
- Each body is stored up to the configured limit (1 MB by default) and marked
  truncated beyond it.
- Apps that ignore the system proxy (raw sockets, some native networking stacks,
  QUIC/HTTP3, non-HTTP protocols) are not captured. The proxy only handles TCP
  HTTP/1.1.
- WebSocket frames are passed through but not parsed in this MVP.
- Response body rewrites change what the client receives, but the body file
  stores the original response prefix; a full before/after body diff is not in
  this MVP.
- Map Remote currently keeps the upstream TLS pipeline; a scheme change from
  HTTPS to plain HTTP is not supported.
- Breakpoints (pausing a request or response to edit it live) are **not**
  included in this MVP.
- Masking is best-effort: it covers the header names, parameter names and
  JSON/form keys listed above, not secrets embedded in other formats (for
  example a binary or multipart body).
- The proxy closes the decrypted client connection after one HTTP response;
  HTTP/2 and HTTP/3 clients fall back or fail.
- Only one VPN configuration is active at a time on iOS.
- Private Relay and DNS-over-HTTPS apps can bypass the DNS mapper.

## Privacy

All data stays on the device. There is no analytics and no tracking; the only
network traffic is your own DNS queries, the upstream DNS server you configure,
and the proxied requests. Only test apps and environments you are authorised to
test.
