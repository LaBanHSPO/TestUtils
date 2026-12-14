---
phase: 3
title: "Phase 3: Tunnel-Provider"
status: done
priority: P1
effort: "1.5d"
dependencies: [2]
---

# Phase 3: Tunnel-Provider

## Goal
Make the extension intercept DNS only for mapped domains, forward everything else to the upstream, hot-reload, and log cheaply. File ownership: `PacketTunnel/` only (may run in parallel with phase 4).

## Files to Create / Modify
- `PacketTunnel/PacketTunnelProvider.swift`
  - `startTunnel`: load the active profile and build the MatchTable. If `matchDomains` is empty, fail with a typed error `noEnabledEntries`, so the app shows its message. Settings: remote `127.0.0.1`, IPv4 `198.18.0.2/255.255.255.255`, `includedRoutes = [198.18.0.1/32]`, no excluded/default route, `NEDNSSettings(servers:["198.18.0.1"])`, `matchDomains`, `matchDomainsNoSearch = true`, MTU 1500. Start the read loop after settings apply.
  - Read loop: `packetFlow.readPackets` → per packet `IPv4UDPPacket.parse` → ignore non-UDP/non-53 → `DNSResolverLogic.decide` → write the answer or forward. Re-arm the read with no busy loop.
  - `handleAppMessage`: decode the command `reload`. Re-read the file, rebuild the table, and if the new list is empty call `cancelTunnelWithError(nil)` (the brief's "stop when last entry disabled"). Otherwise call `setTunnelNetworkSettings` again. Reply with an ack Data.
  - `stopTunnel`: cancel all forwarders, flush the log.
- `PacketTunnel/UpstreamForwarder.swift`: per-query `NWConnection(host: upstream, port: 53, using: .udp)`, send the raw DNS payload, receive one datagram, and wrap it back into IPv4/UDP to the original client address and port. 3 s timeout → SERVFAIL. Cap 64 in flight; beyond that, drop and log `dropped`. The key is `(clientPort, txid)` and duplicates replace the older entry. A single serial `DispatchQueue` owns all state.
- `PacketTunnel/LogFlusher.swift`: owns `QueryLogBuffer`. Dirty flag plus a 2 s debounce timer writes `query-log.json` atomically and posts the Darwin notification `com.pan.testkit.log-updated`. No write while clean, so the extension stays idle with no queries.
- `PacketTunnel/ExtensionLogger.swift`: `os.Logger` subsystem `com.pan.testkit.tunnel`.

## Verification
- `scripts/ci.sh` green (extension compiles; core logic is already tested).
- Add `Tests/ForwarderKeyingTests.swift` around the pure pending-map type extracted into `TunnelCore`: timeout, duplicate key, and the cap.
- 📱 Device checklist, given to the user:
  1. With no enabled entries, Connect shows the message and Settings › VPN never turns on.
  2. Map `stag-mm-oms.viettelpost.vn = 171.244.51.115`, connect, and Safari opens https://stag-mm-oms.viettelpost.vn.
  3. `x.stag-mm-oms.viettelpost.vn` shows the real upstream result or NXDOMAIN (check the query log shows `forwarded`).
  4. Other sites work, and Settings › VPN shows no data increase while browsing unmapped sites.
  5. Disabling the last entry while connected stops the tunnel.
  6. Disconnect restores normal behaviour.

## Review focus (controller)
- No route besides `198.18.0.1/32`, and `dnsSettings` is never set with empty `matchDomains`, at all three call sites (start, reload, and later phase 5).
- No per-query file write. Timers are cancelled on stop. No retain cycles in NWConnection handlers.
- Forwarded replies keep the upstream payload byte-for-byte (including the txid).
