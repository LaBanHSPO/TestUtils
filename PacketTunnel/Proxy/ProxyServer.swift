import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import TestKitShared
import TunnelCore

/// The local HTTP/HTTPS proxy listener (127.0.0.1:9090 by default).
///
/// Bounded resources: one event loop thread, at most `maxConnections` client
/// connections, an idle timeout per tunnel, and a request timeout per HTTP
/// request. Sessions are recorded through the runtime's capture switch, so
/// "pause capture" never stops the proxy itself.
public final class ProxyServer {
    public struct Configuration {
        public var matchTable: MatchTable
        public var inspectSettings: InspectSettings
        public var captureDatabasePath: String?
        public var connectTimeout: TimeInterval
        public var requestTimeout: TimeInterval
        public var idleTimeout: TimeInterval
        public var maxConnections: Int

        public init(
            matchTable: MatchTable = MatchTable(entries: []),
            inspectSettings: InspectSettings = InspectSettings(),
            captureDatabasePath: String? = nil,
            connectTimeout: TimeInterval = 10,
            requestTimeout: TimeInterval = 30,
            idleTimeout: TimeInterval = 60,
            maxConnections: Int = TestKitConstants.maxProxyConnections
        ) {
            self.matchTable = matchTable
            self.inspectSettings = inspectSettings
            self.captureDatabasePath = captureDatabasePath
            self.connectTimeout = connectTimeout
            self.requestTimeout = requestTimeout
            self.idleTimeout = idleTimeout
            self.maxConnections = maxConnections
        }
    }

    public enum ProxyError: Error, Equatable {
        case notRunning
        case tooManyConnections
        case noPort
    }

    public let runtime: ProxyRuntime
    private let configuration: Configuration
    private let writer: SessionWriter?
    private let group: MultiThreadedEventLoopGroup
    private let connector: UpstreamConnector
    private let connectionLock = NSLock()
    private var activeConnections = 0
    private var serverChannel: Channel?

    public init(configuration: Configuration) throws {
        self.configuration = configuration
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        var writer: SessionWriter?
        if let path = configuration.captureDatabasePath {
            writer = try SessionWriter(path: path)
        }
        self.writer = writer
        self.runtime = ProxyRuntime(
            matchTable: configuration.matchTable,
            settings: configuration.inspectSettings,
            recorder: writer
        )
        self.connector = UpstreamConnector(
            group: group,
            runtime: runtime,
            connectTimeout: Self.timeAmount(configuration.connectTimeout)
        )
    }

    /// Starts listening and returns the bound port (useful with port 0 in tests).
    @discardableResult
    public func start(host: String = "127.0.0.1", port: UInt16 = TestKitConstants.proxyPort) throws -> UInt16 {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 128)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelInitializer { [weak self] channel in
                guard let self else {
                    return channel.eventLoop.makeFailedFuture(ProxyError.notRunning)
                }
                return self.initializeChild(channel)
            }

        let channel = try bootstrap.bind(host: host, port: Int(port)).wait()
        serverChannel = channel
        guard let localPort = channel.localAddress?.port else {
            try? channel.close().wait()
            throw ProxyError.noPort
        }
        return UInt16(localPort)
    }

    public func stop() {
        try? serverChannel?.close().wait()
        serverChannel = nil
        writer?.close()
        try? group.syncShutdownGracefully()
    }

    public func update(matchTable: MatchTable, settings: InspectSettings) {
        runtime.update(matchTable: matchTable, settings: settings)
    }

    public func flushSessions() {
        writer?.flushNow()
    }

    public func flushSessionsAndWait() {
        writer?.flushAndWait()
    }

    public func clearSessions() {
        writer?.deleteAll()
    }

    public var droppedSessionCount: Int {
        writer?.droppedCount ?? 0
    }

    // MARK: - Private

    private func initializeChild(_ channel: Channel) -> EventLoopFuture<Void> {
        guard reserveConnection() else {
            return channel.eventLoop.makeFailedFuture(ProxyError.tooManyConnections)
        }
        channel.closeFuture.whenComplete { [weak self] _ in
            self?.releaseConnection()
        }

        let handler = ProxyConnectionHandler(
            runtime: runtime,
            connector: connector,
            requestTimeout: Self.timeAmount(configuration.requestTimeout),
            idleTimeout: Self.timeAmount(configuration.idleTimeout),
            onSession: { [weak self] session in
                self?.runtime.record(session)
            }
        )

        return channel.pipeline.addHandler(
            ByteToMessageHandler(HTTPRequestDecoder(leftOverBytesStrategy: .forwardBytes)),
            name: ProxyPipelineNames.httpDecoder
        ).flatMap {
            channel.pipeline.addHandler(HTTPResponseEncoder(), name: ProxyPipelineNames.httpEncoder)
        }.flatMap {
            channel.pipeline.addHandler(handler, name: ProxyPipelineNames.handler)
        }
    }

    static func timeAmount(_ seconds: TimeInterval) -> TimeAmount {
        .nanoseconds(Int64(max(0, seconds) * 1_000_000_000))
    }

    private func reserveConnection() -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard activeConnections < configuration.maxConnections else { return false }
        activeConnections += 1
        return true
    }

    private func releaseConnection() {
        connectionLock.lock()
        activeConnections = max(0, activeConnections - 1)
        connectionLock.unlock()
    }
}

