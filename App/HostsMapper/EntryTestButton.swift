import Foundation
import SwiftUI
import TestKitShared

/// Resolves a hostname through the system resolver (so it observes the tunnel)
/// and compares the answer with the mapped IP.
struct EntryTestButton: View {
    let entry: HostEntry

    private enum Phase: Equatable {
        case idle
        case running
        case finished([String])
        case failed
    }

    @State private var phase: Phase = .idle

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Task { await runTest() }
            } label: {
                Label("hosts.entry.test.button", systemImage: "stethoscope")
            }
            .disabled(phase == .running)

            switch phase {
            case .idle:
                EmptyView()
            case .running:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("hosts.entry.test.running")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            case .finished(let addresses):
                VStack(alignment: .leading, spacing: 4) {
                    Text(resultText(addresses: addresses))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(isMatch(addresses) ? .green : .red)
                    if !addresses.isEmpty {
                        Text(addresses.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Text("hosts.entry.test.cacheNote")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .failed:
                Text("hosts.entry.test.failed")
                    .font(.callout)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
    }

    private func isMatch(_ addresses: [String]) -> Bool {
        let expected = [entry.ipv4OrNil, entry.ipv6OrNil].compactMap { $0 }
        return addresses.contains { expected.contains($0) }
    }

    private func resultText(addresses: [String]) -> String {
        if addresses.isEmpty { return String(localized: "hosts.entry.test.failed") }
        return isMatch(addresses)
            ? String(localized: "hosts.entry.test.match")
            : String(localized: "hosts.entry.test.mismatch")
    }

    private func runTest() async {
        phase = .running
        let hostname = entry.hostname.hasPrefix("*.") ? String(entry.hostname.dropFirst(2)) : entry.hostname
        let addresses = await Task.detached(priority: .userInitiated) {
            HostnameResolver.resolve(hostname)
        }.value
        phase = addresses.isEmpty ? .failed : .finished(addresses)
    }
}

/// `getaddrinfo` wrapper used by the entry test button.
enum HostnameResolver {
    static func resolve(_ hostname: String) -> [String] {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &hints, &result) == 0, let first = result else {
            return []
        }
        defer { freeaddrinfo(first) }

        var addresses: [String] = []
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        var guardCounter = 0
        while let info = pointer, guardCounter < 64 {
            guardCounter += 1
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                info.pointee.ai_addr,
                info.pointee.ai_addrlen,
                &host,
                socklen_t(host.count),
                nil,
                0,
                NI_NUMERICHOST
            ) == 0 {
                let address = String(cString: host)
                if !addresses.contains(address) {
                    addresses.append(address)
                }
            }
            pointer = info.pointee.ai_next
        }
        return addresses
    }
}
