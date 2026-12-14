---
phase: 2
title: "Phase 2: DNS-Core"
status: done
priority: P1
effort: "2d"
dependencies: [1]
---

# Phase 2: DNS-Core

## Goal
Build pure, fully unit-tested logic for everything the tunnel decides: models and storage, hostname normalization, the match table, hosts-file import/export, the DNS packet codec, and the IPv4/UDP codec. No NetworkExtension.

## Files to Create
**Shared/** (`TestKitShared`)
- `HostEntry.swift`: `id`, `hostname` (normalized), `ipv4`, `ipv6?`, `enabled`, `note`.
- `Profile.swift`: `id`, `name`, `entries`. `ProfilesDocument` holds `profiles` + `activeProfileID` + `settings` (`upstreamDNS = "1.1.1.1"`).
- `HostnameNormalizer.swift`: lowercase, strip one trailing dot, IDN→punycode per label (implement RFC 3492 encode in-house, since there are no deps and Foundation has no public API for it), and validate LDH labels (1–63 chars, total ≤253). Wildcards are allowed only as a leading `*.` label.
- `IPValidator.swift`: IPv4 / IPv6 via `inet_pton`.
- `ProfileValidator.swift`: rejects duplicate normalized hostnames within one profile with a clear error that lists the duplicates.
- `AppGroupStore.swift`: reads and writes `profiles.json` and `active-profile.json` (the extension reads only the latter) atomically (`Data.write(options: .atomic)`) in the App Group container. Codable JSON, never UserDefaults.
- `HostsFileCodec.swift`: parse hosts format (comments, inline `#`, several hostnames per line, IPv6 lines, blank lines). Output is entries plus `[SkippedLine(lineNumber, text, reason)]`. One IP line with IPv4 and an IPv6 line for the same hostname merge into a single entry. Export uses the same format with the note as a comment.

**PacketTunnel/Core/** (`TunnelCore`)
- `MatchTable.swift`: built from enabled entries. `lookup(name) -> HostEntry?` gives exact first, then the longest wildcard suffix; a wildcard never matches its apex. `matchDomains: [String]` is deduplicated suffixes (`*.a.com` → `a.com`) and may be empty, and the caller enforces the guard.
- `DNSMessage.swift`: parse header, questions (name decoding with compression pointers, a jump limit plus visited-offset set to reject loops, a 255-byte name cap), and an OPT RR in the additional section. Builders: `answer(A/AAAA, ttl 60)`, `emptyNoError`, `servFail`, `formErr`. An OPT in the query is echoed as a minimal OPT (UDP size 1232, no options). `RD` is copied and `RA` is set. **Multiple questions → FORMERR** (documented in a code comment and README).
- `IPv4UDPPacket.swift`: parse IPv4 (version 4, IHL, total length, protocol 17, ignore fragments) and UDP (dst port 53). Build reply packets with swapped addresses and ports, an IPv4 header checksum, and a UDP checksum with pseudo-header (0 → 0xFFFF).
- `DNSResolverLogic.swift`: pure decision `decide(query, table) -> .answer(Data) | .forward | .drop`, following rule 4 of the brief exactly (type 65 and all other types for a mapped host → empty NOERROR).
- `QueryLogBuffer.swift`: ring buffer of 200 `QueryLogEntry(time, domain, type, outcome: mapped/forwarded/dropped/failed)`.

**Tests/**
- One test file per item in the brief's "DNS parser requirements and tests" list, plus MatchTable, HostsFileCodec (with line numbers in the report), ProfileValidator duplicates, punycode vectors (`bücher.de` → `xn--bcher-kva.de`, the RFC 3492 sample strings), and ring buffer overflow.
- Fixtures: real captured DNS queries as hex (an iOS-style A query with OPT, a type 65 query). Malformed fuzz: random truncations of valid packets must return nil, never crash. Loop it 10k times with a seeded RNG.

## Verification
- `scripts/ci.sh` green, with the new tests visibly counted in the output.

## Review focus (controller)
- Every bounds check uses safe indexing, with no `!`/force-unwrap on packet data.
- The checksum test verifies against an independently computed value, not a round-trip of the same function.
- The wildcard-apex case and `x.api.example.com` with only `api.example.com` mapped both give `.forward`.
- After this phase `Shared/` is frozen for phases 3 and 4.
