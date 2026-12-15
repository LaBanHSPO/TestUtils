import Foundation
import NIOCore
import NIOPosix
import NIOHTTP1
import NIOSSL
import TestKitShared
import TunnelCore

/// Optional TLS-interception configuration (phase 6). Present only when a root
/// CA exists; without it the proxy stays metadata-only.
public struct MITMConfiguration {
    public var certificateAuthority: CertificateAuthority
    /// Directory where body files are written (App Group `Library/Caches/bodies`).
    public var bodiesDirectoryPath: String?
    /// Extra trust roots for the upstream leg; production leaves this nil so the
    /// system roots are used. Integration tests pin a local CA here.
    public var upstreamTrustRoots: [NIOSSLCertificate]?
    /// Rewrite rules from the active rule set.
    public var rules: [Rule]
    /// Directory containing Map Local fixture files.
    public var mapLocalDirectoryPath: String?

    public init(
        certificateAuthority: CertificateAuthority,
        bodiesDirectoryPath: String?,
        upstreamTrustRoots: [NIOSSLCertificate]? = nil,
        rules: [Rule] = [],
        mapLocalDirectoryPath: String? = nil
    ) {
        self.certificateAuthority = certificateAuthority
        self.bodiesDirectoryPath = bodiesDirectoryPath
        self.upstreamTrustRoots = upstreamTrustRoots
        self.rules = rules
        self.mapLocalDirectoryPath = mapLocalDirectoryPath
    }
}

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
        public var mitm: MITMConfiguration?
        public var rules: [Rule]
        /// `auto-bypass.json` (pinning auto-bypass). Nil disables persistence;
        /// detection still bypasses the host for the life of the listener.
        public var autoBypassStore: AutoBypassStore?
        public var connectTimeout: TimeInterval
        public var requestTimeout: TimeInterval
        public var idleTimeout: TimeInterval
        public var maxConnections: Int

        public init(
            matchTable: MatchTable = MatchTable(entries: []),
            inspectSettings: InspectSettings = InspectSettings(),
            captureDatabasePath: String? = nil,
            mitm: MITMConfiguration? = nil,
            rules: [Rule] = [],
            autoBypassStore: AutoBypassStore? = nil,
            connectTimeout: TimeInterval = 10,
            requestTimeout: TimeInterval = 30,
            idleTimeout: TimeInterval = 60,
            maxConnections: Int = TestKitConstants.maxProxyConnections
        ) {
            self.matchTable = matchTable
            self.inspectSettings = inspectSettings
            self.captureDatabasePath = captureDatabasePath
            self.mitm = mitm
            self.rules = rules
            self.autoBypassStore = autoBypassStore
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
    private let mitmContext: MITMContext?
    private let bodies: BodyStore?
    private let threadPool: NIOThreadPool?
    private let janitorQueue = DispatchQueue(label: "com.pan.testkit.capture.janitor")
    private let pinningDetector: PinningDetector
    private var janitorTimer: DispatchSourceTimer?
    private let connectionLock = NSLock()
    private var activeConnections = 0
    private var serverChannel: Channel?

    public init(configuration: Configuration, pinningDetector: PinningDetector = PinningDetector()) throws {
        self.configuration = configuration
        self.pinningDetector = pinningDetector
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        var writer: SessionWriter?
        if let path = configuration.captureDatabasePath {
            writer = try SessionWriter(path: path)
        }
        self.writer = writer
        // The rules live in the runtime (not in the MITM context) so `update`
        // applies them to the next request. `rules` wins; the MITM field is the
        // older spelling of the same thing.
        let initialRules = configuration.rules.isEmpty ? (configuration.mitm?.rules ?? []) : configuration.rules
        self.runtime = ProxyRuntime(
            matchTable: configuration.matchTable,
            settings: configuration.inspectSettings,
            rules: initialRules,
            recorder: writer
        )
        if let store = configuration.autoBypassStore {
            runtime.setAutoBypassHosts(store.load().map(\.host))
        }
        self.connector = UpstreamConnector(
            group: group,
            runtime: runtime,
            connectTimeout: Self.timeAmount(configuration.connectTimeout)
        )

        if let mitm = configuration.mitm {
            let threadPool = NIOThreadPool(numberOfThreads: 1)
            threadPool.start()
            self.threadPool = threadPool
            let fileIO = NonBlockingFileIO(threadPool: threadPool)
            let bodies = mitm.bodiesDirectoryPath.map {
                BodyStore(directory: URL(fileURLWithPath: $0, isDirectory: true))
            }
            self.bodies = bodies
            let upstreamContext = try UpstreamTLS.makeContext(trustRoots: mitm.upstreamTrustRoots)
            self.mitmContext = MITMContext(
                leafCertCache: LeafCertCache(authority: mitm.certificateAuthority),
                upstreamTLSContext: upstreamContext,
                fileIO: fileIO,
                bodies: bodies,
                mapLocalDirectoryPath: mitm.mapLocalDirectoryPath
            )
        } else {
            self.threadPool = nil
            self.bodies = nil
            self.mitmContext = nil
        }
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
        startJanitor()
        return UInt16(localPort)
    }

    public func stop() {
        janitorTimer?.cancel()
        janitorTimer = nil
        try? serverChannel?.close().wait()
        serverChannel = nil
        writer?.close()
        try? group.syncShutdownGracefully()
        if let threadPool {
            try? threadPool.syncShutdownGracefully()
        }
    }

    /// Applies new settings/rules to the next request and re-reads
    /// `auto-bypass.json` (the app may have removed hosts from it).
    public func update(matchTable: MatchTable, settings: InspectSettings, rules: [Rule]? = nil) {
        runtime.update(matchTable: matchTable, settings: settings, rules: rules)
        if let store = configuration.autoBypassStore {
            runtime.setAutoBypassHosts(store.load().map(\.host))
        }
    }

    public func flushSessions() {
        writer?.flushNow()
    }

    public func flushSessionsAndWait() {
        writer?.flushAndWait()
    }

    public func clearSessions() {
        writer?.deleteAll()
        bodies?.deleteAll()
    }

    /// Runs the retention/size janitor now (also called on a 10 minute timer).
    public func runJanitorNow() {
        runJanitor()
    }

    public var droppedSessionCount: Int {
        writer?.droppedCount ?? 0
    }

    // MARK: - Janitor

    private func startJanitor() {
        runJanitor()
        let timer = DispatchSource.makeTimerSource(queue: janitorQueue)
        timer.schedule(deadline: .now() + 600, repeating: 600)
        timer.setEventHandler { [weak self] in
            self?.runJanitor()
        }
        timer.resume()
        janitorTimer = timer
    }

    private func runJanitor() {
        guard let writer else { return }
        let settings = runtime.settings
        writer.prune(
            retentionDays: settings.retentionDays,
            maxBytes: settings.cacheMaxBytes,
            bodies: bodies
        )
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
            mitm: mitmContext,
            requestTimeout: Self.timeAmount(configuration.requestTimeout),
            idleTimeout: Self.timeAmount(configuration.idleTimeout),
            onSession: { [weak self] session in
                self?.runtime.record(session)
            },
            onClientHandshake: { [weak self] host, port, succeeded in
                self?.handleClientHandshake(host: host, port: port, succeeded: succeeded)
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

    // MARK: - Pinning auto-bypass

    private func handleClientHandshake(host: String, port: Int, succeeded: Bool) {
        if succeeded {
            pinningDetector.recordSuccess(host: host)
            return
        }
        guard pinningDetector.recordFailure(host: host) else { return }
        runtime.addAutoBypassHost(host)
        runtime.record(CapturedSession(
            scheme: "https",
            method: "CONNECT",
            host: host,
            port: port,
            path: "",
            state: .bypassed,
            error: "possible pinning"
        ))
        // File I/O and the notification stay off the event loop.
        let store = configuration.autoBypassStore
        janitorQueue.async {
            try? store?.add(host: host, date: Date())
            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(TestKitConstants.Notification.autoBypassAdded as CFString),
                nil,
                nil,
                true
            )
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

