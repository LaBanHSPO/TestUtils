# Requirements (verbatim user brief, 2026-12-14)

> Source of truth for every phase. Plan files add order and decisions, they never relax anything here.

# Role
You are a senior iOS engineer. Build the MVP of an iOS app "TestKit" (working name): a toolbox for mobile testing and security. First module: "Hosts Mapper" - map hostname -> IP on iPhone like /etc/hosts, simple and easy to use (a simpler alternative to Surge's [Host]).

# Constraints
- Swift 5.9+, SwiftUI, iOS 16+, no third-party dependencies in the app.
- Paid Apple Developer account available. Use a Network Extension: NEPacketTunnelProvider (entitlement com.apple.developer.networking.networkextension = packet-tunnel-provider).
- Targets: App + PacketTunnel extension. Share data via App Group using Codable JSON files (not UserDefaults.standard).
- Placeholders (easy to replace): bundle id com.pan.testkit, extension com.pan.testkit.PacketTunnel, App Group group.com.pan.testkit.
- UI: English + Vietnamese (Localizable.xcstrings).
- Project creation: provide an XcodeGen project.yml (preferred) so the project is generated, not hand-written .xcodeproj. Also give manual Xcode steps for capabilities and signing.

# Core design (follow exactly)
Do NOT route user traffic through the tunnel. Only intercept DNS for mapped domains.
1. startTunnel builds NEPacketTunnelNetworkSettings (tunnelRemoteAddress "127.0.0.1"). IPv4 settings: address 198.18.0.2, includedRoutes = ONLY the virtual DNS IP 198.18.0.1/32. No default route, so all data traffic goes direct.
2. NEDNSSettings(servers: ["198.18.0.1"]), matchDomains = suffixes derived from enabled entries (wildcard "*.a.com" -> "a.com"), matchDomainsNoSearch = true.
3. NEVER start the tunnel with an empty matchDomains (it would capture ALL DNS and break the phone). If there are no enabled entries: do not start, show a message; if running and the last entry gets disabled: stop the tunnel.
4. matchDomains is suffix-based, so queries for unmapped names can also reach the tunnel (e.g. x.api.example.com when only api.example.com is mapped, or the apex when a wildcard is mapped). Handle every query that arrives:
   - Mapped host (exact or wildcard): A -> mapped IPv4, TTL 60. AAAA -> mapped IPv6 if provided, else NOERROR with empty answer. HTTPS/SVCB (type 65) and all other types -> NOERROR with empty answer (do NOT forward these: the real answer would carry ipv4hint with the real IP).
   - Not mapped: forward the original query over UDP with NWConnection to the upstream DNS (configurable in Settings, default 1.1.1.1), relay the response back to the client. Timeout 3s -> reply SERVFAIL. Support multiple in-flight queries (match by transaction id + client port).
5. Read packets from packetFlow, parse IPv4/UDP port 53, answer or forward, rebuild IPv4 + UDP headers with correct checksums, write back with packetFlow.writePackets.

# Matching rules
- Case-insensitive, strip the trailing dot, convert IDN to punycode before matching and before building matchDomains.
- Exact entry matches only that name. Wildcard "*.example.com" matches subdomains only, NOT the apex "example.com" (the apex must be added as its own entry if wanted).
- Priority: exact match > longest wildcard suffix.
- Duplicate hostnames within one profile: reject on save with a clear error.

# Updating entries while running
App writes the active profile as JSON to the App Group, then calls sendProviderMessage("reload") (no data inside the message). The extension re-reads the file, rebuilds the match table, and calls setTunnelNetworkSettings again with the new matchDomains (apply the empty-list rule from point 3).

# DNS parser requirements and tests
Handle and unit-test each: name compression pointers (reject loops), EDNS0 OPT record in the query (echo a minimal OPT in the response), multiple questions (answer the first or return FORMERR, document the choice), truncated or malformed packets (drop silently, never crash), non-DNS UDP and non-UDP packets (ignore), checksum correctness for IPv4 and UDP, wildcard and priority matching, IDN/punycode, trailing dot, uppercase names.

# Features (MVP)
- Entries: hostname (exact or *.wildcard), IPv4, optional IPv6, enabled toggle, note. Add / edit / delete / swipe to disable. Validate hostname and IPs.
- Big Connect/Disconnect switch + status (NEVPNStatus) + readable errors.
- "Test" button per entry: resolve with getaddrinfo and show whether the result equals the mapped IP.
- Import/export in hosts format: "#" comments, several hostnames on one line, IPv6 lines, blank lines. Show a report of skipped/invalid lines with line numbers. Share via paste and share sheet.
- Profiles (e.g. Staging, UAT): one active at a time, switch with one tap.
- Query log: last 200 DNS queries (time, domain, type, mapped / forwarded / dropped). Ring buffer in the extension, flushed to the App Group in debounced batches (e.g. every 2s), never one write per query. Keep extension memory low (limit about 50 MB).
- Settings: upstream DNS (default 1.1.1.1), clear logs.
- Home screen = list of tools. Hosts Mapper first; placeholder cards for future tools (SSL pinning check, HTTP inspector, Port scan).

# Project structure
- App/ (SwiftUI views, ViewModels, TunnelManager wrapping NETunnelProviderManager)
- PacketTunnel/ (PacketTunnelProvider, DNSPacket parse/build, IPv4/UDP builder, UpstreamForwarder, MatchTable)
- Shared/ (models, App Group storage, constants, hostname normalization)
- Tests/ (unit tests above)
- project.yml (XcodeGen), README.md

# Known limitations (must be written in README and in an in-app Help screen)
- iOS allows only one VPN at a time: it conflicts with a company VPN or Surge.
- DNS cache: right after connecting, apps may still use the old IP until TTL expires. Tip: toggle Airplane mode or restart the app.
- Not covered: iCloud Private Relay, apps/browsers with their own DNS-over-HTTPS (e.g. Chrome Secure DNS), apps that connect by hardcoded IP.
- Network Extension does not run on the Simulator, test on a real device.

# Acceptance criteria
- With "stag-mm-oms.viettelpost.vn = 171.244.51.115" enabled and connected, Safari on the iPhone opens https://stag-mm-oms.viettelpost.vn (hostname unchanged, TLS/SNI works).
- With only that entry mapped, a subdomain such as x.stag-mm-oms.viettelpost.vn still resolves through the upstream (or returns the real NXDOMAIN), not a fake empty answer. Other websites work normally.
- With no enabled entries the tunnel does not start and DNS is not affected.
- Disconnecting restores default behavior. No data traffic goes through the tunnel, extension idle when there are no queries.
- All unit tests pass.

# Module 2: Traffic Inspector (capture + rewrite, MITM)

## Architecture change (supersedes "no traffic through the tunnel" ONLY for inspected domains)
- Keep the Hosts Mapper DNS logic as is.
- Add a local HTTP/HTTPS proxy server inside the PacketTunnel extension (listen on 127.0.0.1:<port>, e.g. 9090). Configure NEPacketTunnelNetworkSettings.proxySettings (httpEnabled, httpsEnabled, server 127.0.0.1:port) with matchDomains = the user's "Inspect domains" list, so ONLY those domains go through the proxy. Everything else stays direct. Do NOT implement a userspace TCP/IP stack.
- Never start proxy mode with an empty inspect list (same empty-list guard as DNS).
- Hosts Mapper integration: when the proxy opens the upstream connection for a host that has a hosts mapping, connect to the mapped IP while keeping the original hostname for SNI and the Host header.
- Dependencies allowed for this module: swift-nio, swift-nio-ssl, swift-nio-http2 only if needed, swift-certificates, swift-crypto. Pin versions in project.yml.

## HTTP handling
- HTTP/1.1 proxying with CONNECT tunneling. On the MITM side advertise ONLY http/1.1 via ALPN (do not negotiate h2) to keep it simple. Upstream can use h1 too.
- WebSocket: pass through (capture the handshake, do not parse frames in MVP).
- Streaming: never buffer a full body in memory. Capture at most N bytes of each request/response body (default 1 MB, configurable), stream the rest through untouched, mark "truncated" in the UI. Compressed bodies (gzip/br/deflate): decode only for display.
- Hard budget: extension memory under 50 MB. Use bounded queues, backpressure, and write captured bodies to files in the App Group container (cache folder, auto-cleanup by age/size, default max 200 MB).

## MITM / certificates
- On first run the app generates a Root CA (ECDSA P-256, 10 years, CN "TestKit Root CA <random suffix>"). Store the private key in the Keychain (shared access group between app and extension), never export it.
- Extension generates leaf certs per hostname on the fly (SAN = hostname, 1 year max, cache in memory with LRU, max 200).
- In-app onboarding screen with step-by-step guide: export CA (.cer via share sheet or local download), install profile in Settings, then enable full trust in Settings > General > About > Certificate Trust Settings. Provide a "Check trust" button that verifies the CA is trusted (SecTrustEvaluate on a generated test leaf).
- "Bypass MITM" list (domains tunneled but NOT decrypted, only CONNECT metadata is logged: host, port, bytes, duration). Auto-add a domain to the bypass list when a TLS handshake fails repeatedly (likely SSL pinning) and tell the user.
- Default bypass: *.apple.com, *.icloud.com and other Apple domains. Never decrypt them.

## Capture UI
- Sessions list: method, status, host, path, duration, size, time, app-level badge (decrypted / bypassed / failed). Search and filters (host, method, status class, text, has-rewrite). Pause/resume capture, clear.
- Detail screen: Request / Response tabs with Overview, Headers, Body (pretty-printed JSON with collapse, raw, hex, image preview, form-urlencoded as table), Timing, and "Rewritten" diff if a rule applied.
- Actions: Copy as cURL (must be runnable as-is), copy URL, copy body, share, "Create rule from this request", "Repeat request" (send again, optionally edit headers/body first, show response), Export HAR (selected or all).
- Large lists must stay smooth (lazy loading, pagination from disk, not all in memory).

## Rewrite rules (hooks)
- Rule = match + actions, enabled toggle, order matters, grouped in Rule Sets that can be switched per Profile.
- Match: scheme, host (exact/wildcard), path (exact/prefix/regex), method, query param, header, body contains.
- Actions (request phase and/or response phase):
  - Add / replace / remove header
  - Replace body: full replacement, or regex find/replace, or JSON path set/delete (e.g. $.data.price = 0)
  - Change status code
  - Map Local: respond with a saved file/body (no upstream call)
  - Map Remote: rewrite URL (scheme/host/port/path) to another endpoint
  - Delay (ms) and Block (return a chosen status or drop the connection)
- Rule editor with a "Test rule" button that runs the rule against a captured session and shows the before/after diff.
- Breakpoints (phase 2, optional): pause a matched request/response, let the user edit and resume, with a timeout (default 30s, then pass through unchanged).
- Content-Length / Transfer-Encoding must be recomputed after body changes.

## Safety and privacy
- All data stays on device. No analytics, no network calls except the proxied traffic. Show a clear warning that the user must only inspect their own apps/environments they are authorized to test.
- Mask by default in the UI: Authorization, Cookie, Set-Cookie, password-like JSON fields (toggle "show sensitive"). Exports (HAR, cURL) ask whether to include sensitive values.
- Auto-clear captured data after N days (default 3) and a one-tap "Wipe all data".
- Add a status banner in-app whenever MITM is active.

## Known limitations (add to README and in-app Help)
- Apps that ignore the system proxy (raw sockets, some native networking stacks, QUIC/HTTP3, non-HTTP protocols) are not captured. Tip: some apps fall back to HTTP/2 or HTTP/3 over QUIC; the proxy only handles TCP HTTP/1.1.
- Apps with SSL pinning cannot be decrypted (they will fail or be bypassed).
- Only one VPN configuration is active at a time on iOS.
- Private Relay and DoH-based apps can bypass the DNS mapper.

## Tests
- Unit tests: rule matching (host/path/regex/priority), JSON path edit, regex replace, header edit, Content-Length recompute, body truncation, cURL generation (quoting/escaping), HAR export schema, leaf-cert generation (SAN, validity), CA trust check.
- Integration tests with a local test server: HTTP, HTTPS via MITM, WebSocket handshake, large body (50 MB) streaming with the memory budget respected, gzip body, connection reset, timeout.

## Acceptance criteria
- With "api.example.com" in the Inspect list and the CA trusted, opening an app/Safari page that calls api.example.com shows the full request/response (headers + body) in the list within 1s, and "Copy as cURL" reproduces the same response.
- A rule "replace $.data.items[0].price with 0" changes what the app receives, and the session detail shows a before/after diff.
- Domains not in the Inspect list are not proxied and keep working normally. Apple domains are never decrypted.
- A pinned app produces a "bypassed (possible pinning)" entry instead of breaking silently.
- A 50 MB download through the proxy stays under the extension memory budget and the app does not crash.
- Turning the tunnel off restores default behavior.

## Phases (each compiles and passes tests before the next)
5. Local proxy (HTTP + CONNECT passthrough, no MITM) + capture metadata + sessions list.
6. CA generation, onboarding, leaf certs, MITM decrypt, body capture to disk, detail screen.
7. Rewrite rules (header/body/status/map local/map remote/delay/block) + rule editor + test rule.
8. Copy as cURL, repeat request, HAR export, bypass auto-detection, masking, auto-clean, breakpoints (optional).
