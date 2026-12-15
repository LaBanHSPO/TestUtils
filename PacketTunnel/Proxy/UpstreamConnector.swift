import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import TestKitShared

/// Where an upstream connection actually goes, and what hostname must be kept
/// for the Host header (and, in phase 6, for SNI).
public struct UpstreamTarget: Equatable, Sendable {
    public let host: String
    public let port: Int
    /// Mapped IP from the hosts table, or the hostname itself.
    public let connectHost: String

    public init(host: String, port: Int, connectHost: String) {
        self.host = host
        self.port = port
        self.connectHost = connectHost
    }
}

/// Opens upstream TCP connections, resolving through the hosts match table
/// first so a mapped host connects to its mapped IP while the original hostname
/// is kept for the Host header/SNI.
public final class UpstreamConnector {
    private let group: EventLoopGroup
    private let runtime: ProxyRuntime
    private let connectTimeout: TimeAmount

    public init(
        group: EventLoopGroup,
        runtime: ProxyRuntime,
        connectTimeout: TimeAmount = .seconds(10)
    ) {
        self.group = group
        self.runtime = runtime
        self.connectTimeout = connectTimeout
    }

    public func resolve(host: String, port: Int) -> UpstreamTarget {
        if let entry = runtime.matchTable.lookup(host),
           let address = entry.ipv4OrNil ?? entry.ipv6OrNil {
            return UpstreamTarget(host: host, port: port, connectHost: address)
        }
        return UpstreamTarget(host: host, port: port, connectHost: host)
    }

    public func connect(
        host: String,
        port: Int,
        on eventLoop: EventLoop
    ) -> EventLoopFuture<(channel: Channel, target: UpstreamTarget)> {
        let target = resolve(host: host, port: port)
        return connect(target: target, on: eventLoop).map { ($0, target) }
    }

    public func connect(target: UpstreamTarget, on eventLoop: EventLoop) -> EventLoopFuture<Channel> {
        let bootstrap = ClientBootstrap(group: group)
            .channelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .connectTimeout(connectTimeout)
        return bootstrap.connect(host: target.connectHost, port: target.port)
    }
}

/// Parses the different URI forms a proxy receives.
public struct ProxyRequestTarget: Equatable, Sendable {
    public let scheme: String
    public let host: String
    public let port: Int
    public let path: String
    /// Path + query in origin form for the upstream request line.
    public let originForm: String

    public init(scheme: String, host: String, port: Int, path: String, originForm: String) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.path = path
        self.originForm = originForm
    }

    /// CONNECT `host:port`.
    public static func parseConnect(uri: String) -> (host: String, port: Int)? {
        let parts = uri.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let hostPart = parts.first, !hostPart.isEmpty else { return nil }
        let port = parts.count > 1 ? Int(parts[1]) ?? 443 : 443
        return (String(hostPart), port)
    }

    /// Plain HTTP: absolute-form (`http://host:port/path`) or origin-form with a
    /// Host header.
    public static func parse(requestHead head: HTTPRequestHead) -> ProxyRequestTarget? {
        let uri = head.uri
        if let range = uri.range(of: "://") {
            let scheme = String(uri[uri.startIndex..<range.lowerBound]).lowercased()
            let remainder = String(uri[range.upperBound...])
            let splitIndex = remainder.firstIndex(where: { $0 == "/" || $0 == "?" })
            let authority = splitIndex.map { String(remainder[..<$0]) } ?? remainder
            let path = splitIndex.map { String(remainder[$0...]) } ?? "/"
            guard let (host, port) = parseAuthority(authority, defaultPort: scheme == "https" ? 443 : 80) else {
                return nil
            }
            let originForm = path.hasPrefix("/") ? path : "/" + path
            return ProxyRequestTarget(
                scheme: scheme,
                host: host,
                port: port,
                path: originForm,
                originForm: originForm
            )
        }

        // Origin form: the Host header carries the authority.
        guard let hostHeader = head.headers.first(name: "Host"),
              let (host, port) = parseAuthority(hostHeader, defaultPort: 80)
        else { return nil }
        let originForm = uri.hasPrefix("/") ? uri : "/" + uri
        return ProxyRequestTarget(
            scheme: "http",
            host: host,
            port: port,
            path: originForm,
            originForm: originForm
        )
    }

    static func parseAuthority(_ authority: String, defaultPort: Int) -> (host: String, port: Int)? {
        // IPv6 literal: [::1]:8080
        if authority.hasPrefix("["), let closing = authority.firstIndex(of: "]") {
            let host = String(authority[authority.index(after: authority.startIndex)..<closing])
            let rest = authority[authority.index(after: closing)...]
            let port = rest.hasPrefix(":") ? Int(rest.dropFirst()) ?? defaultPort : defaultPort
            return (host, port)
        }
        let parts = authority.split(separator: ":", maxSplits: 1)
        guard let hostPart = parts.first, !hostPart.isEmpty else { return nil }
        let port = parts.count > 1 ? Int(parts[1]) ?? defaultPort : defaultPort
        return (String(hostPart), port)
    }
}

/// Headers that must not be forwarded to the origin server.
public enum ProxyHeaderPolicy {
    public static let hopByHopHeaders: Set<String> = [
        "proxy-connection",
        "proxy-authorization",
        "proxy-authenticate",
        "connection",
        "keep-alive"
    ]

    /// Strips hop-by-hop headers and forces `Connection: close`. When
    /// `allowUpgrade` is true (the decrypted path, which can splice a 101
    /// response into a byte relay) and the request carries an `Upgrade`
    /// header, `Connection: Upgrade` is sent instead so WebSocket handshakes
    /// reach the origin intact.
    public static func sanitizedHeaders(_ headers: HTTPHeaders, allowUpgrade: Bool = false) -> HTTPHeaders {
        var result = HTTPHeaders()
        for (name, value) in headers {
            if hopByHopHeaders.contains(name.lowercased()) { continue }
            result.add(name: name, value: value)
        }
        let isUpgrade = allowUpgrade && headers.first(name: "Upgrade").map { !$0.isEmpty } == true
        result.replaceOrAdd(name: "Connection", value: isUpgrade ? "Upgrade" : "close")
        return result
    }
}
