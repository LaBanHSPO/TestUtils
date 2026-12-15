import Foundation
import NIOSSL
import TestKitShared

/// Per-host server TLS contexts built from freshly issued leaf certificates.
///
/// Thread-confined to the proxy event loop (there is exactly one). Bounded LRU
/// (max 200 hosts) so a long session against many hosts cannot grow memory
/// without bound.
public final class LeafCertCache {
    private let authority: CertificateAuthority
    private let capacity: Int
    private var contexts: [String: NIOSSLContext] = [:]
    private var order: [String] = []

    public init(authority: CertificateAuthority, capacity: Int = 200) {
        self.authority = authority
        self.capacity = max(1, capacity)
    }

    public var count: Int { contexts.count }

    /// Returns a cached context for `hostname`, issuing a leaf on first use.
    public func context(for hostname: String) throws -> NIOSSLContext {
        let key = hostname.lowercased()
        if let existing = contexts[key] {
            touch(key)
            return existing
        }

        let leaf = try authority.issueLeaf(hostname: hostname)
        let certificate = try NIOSSLCertificate(bytes: Array(leaf.certificateDER), format: .der)
        let privateKey = try NIOSSLPrivateKey(bytes: Array(leaf.privateKeyDER), format: .der)

        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)],
            privateKey: .privateKey(privateKey)
        )
        // HTTP/2 is intentionally not offered: one codec keeps the pipeline and
        // the rewrite rules simple.
        configuration.applicationProtocols = ["http/1.1"]
        configuration.minimumTLSVersion = .tlsv12

        let context = try NIOSSLContext(configuration: configuration)
        contexts[key] = context
        order.append(key)
        evictIfNeeded()
        return context
    }

    private func touch(_ key: String) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }

    private func evictIfNeeded() {
        while order.count > capacity, let oldest = order.first {
            order.removeFirst()
            contexts.removeValue(forKey: oldest)
        }
    }
}

/// Upstream TLS contexts, built once (loading system trust roots is blocking).
public enum UpstreamTLS {
    /// Certificate verification is always on; `trustRoots` is overridden only
    /// by integration tests to pin a local test CA.
    public static func makeContext(trustRoots: [NIOSSLCertificate]? = nil) throws -> NIOSSLContext {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.certificateVerification = .fullVerification
        configuration.applicationProtocols = ["http/1.1"]
        configuration.minimumTLSVersion = .tlsv12
        if let trustRoots, !trustRoots.isEmpty {
            configuration.trustRoots = .certificates(trustRoots)
        } else {
            configuration.trustRoots = .default
        }
        return try NIOSSLContext(configuration: configuration)
    }
}
