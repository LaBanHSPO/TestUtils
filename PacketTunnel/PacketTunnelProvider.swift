import Foundation
import NetworkExtension
import TestKitShared
import TunnelCore
import ProxyCore

/// DNS-only packet tunnel plus the optional local proxy for inspected domains.
///
/// Start condition: at least one enabled host entry **or** at least one inspect
/// domain. `dnsSettings` is set only when the host match list is non-empty and
/// `proxySettings` only when the inspect list is non-empty; neither is ever set
/// with an empty `matchDomains`.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let stateQueue = DispatchQueue(label: "com.pan.testkit.tunnel.state")
    private let logger = ExtensionLogger()

    private lazy var store = AppGroupStore()
    private lazy var logFlusher = LogFlusher(queue: stateQueue, store: store, logger: logger)

    private var forwarder: UpstreamForwarder?
    private var proxyServer: ProxyServer?
    private var certificateAuthority: CertificateAuthority?
    private var matchTable = MatchTable(entries: [])
    private var settings = AppSettings()
    private var inspectSettings = InspectSettings()
    private var rules: [Rule] = []
    private var capturePaused = false
    private var isReading = false
    private var isStopped = false

    // MARK: - Tunnel lifecycle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        stateQueue.async { [weak self] in
            guard let self else { return }
            do {
                let active = try self.store.loadActiveProfile()
                let profile = active?.profile ?? Profile(name: "Default")
                self.settings = active?.settings ?? AppSettings()
                self.inspectSettings = self.store.loadInspectSettings()
                self.rules = self.loadRules(for: profile)
                self.matchTable = MatchTable(entries: profile.enabledEntries)
                self.loadCertificateAuthority()

                let inspectDomains = self.inspectSettings.normalizedInspectDomains
                guard !self.matchTable.isEmpty || !inspectDomains.isEmpty else {
                    self.logger.error("refusing to start: no host entries and no inspect domains")
                    throw TunnelProviderError.noEnabledEntries.nsError
                }

                self.forwarder = UpstreamForwarder(
                    queue: self.stateQueue,
                    upstreamHost: self.settings.upstreamDNS,
                    logger: self.logger
                )
                self.isStopped = false

                try self.startProxyIfNeeded()
                self.applyNetworkSettings { error in
                    if error == nil {
                        self.logger.info(
                            "tunnel started: \(self.matchTable.matchDomains.count) match domains, "
                                + "\(inspectDomains.count) inspect domains"
                        )
                    }
                    completionHandler(error)
                }
            } catch {
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        stateQueue.async { [weak self] in
            self?.stopEverything(reason: reason)
            completionHandler()
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let commandName = ProviderCommand.decode(messageData) ?? ""
        stateQueue.async { [weak self] in
            guard let self else {
                completionHandler?(nil)
                return
            }
            switch commandName {
            case TestKitConstants.Command.reload:
                self.reload { error in
                    if let error {
                        self.logger.error("reload failed: \(error.localizedDescription)")
                    }
                    completionHandler?(
                        ProviderCommand.ack(success: error == nil, message: error?.localizedDescription).encoded()
                    )
                }

            case TestKitConstants.Command.clearLogs:
                self.logFlusher.clear()
                completionHandler?(ProviderCommand.ack(success: true).encoded())

            case TestKitConstants.Command.clearCapture:
                self.proxyServer?.clearSessions()
                completionHandler?(ProviderCommand.ack(success: true).encoded())

            case TestKitConstants.Command.pause:
                self.capturePaused = true
                self.proxyServer?.runtime.setPaused(true)
                completionHandler?(ProviderCommand.ack(success: true).encoded())

            case TestKitConstants.Command.resume:
                self.capturePaused = false
                self.proxyServer?.runtime.setPaused(false)
                completionHandler?(ProviderCommand.ack(success: true).encoded())

            case TestKitConstants.Command.wipe:
                self.wipeAllData()
                completionHandler?(ProviderCommand.ack(success: true).encoded())

            default:
                completionHandler?(
                    ProviderCommand.ack(success: false, message: "unsupported command").encoded()
                )
            }
        }
    }

    // MARK: - Settings

    /// Builds the network settings. Rule 3 of the brief is enforced here: the
    /// DNS part is skipped when the host list is empty, and the proxy part is
    /// skipped when the inspect list is empty.
    private func makeNetworkSettings() throws -> NEPacketTunnelNetworkSettings {
        let inspectDomains = inspectSettings.normalizedInspectDomains
        guard !matchTable.isEmpty || !inspectDomains.isEmpty else {
            throw TunnelProviderError.noEnabledEntries.nsError
        }

        let networkSettings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        let ipv4 = NEIPv4Settings(
            addresses: [TestKitConstants.tunnelAddress],
            subnetMasks: ["255.255.255.255"]
        )
        if !matchTable.isEmpty {
            // Only the virtual DNS server goes through the tunnel.
            ipv4.includedRoutes = [
                NEIPv4Route(
                    destinationAddress: TestKitConstants.virtualDNSAddress,
                    subnetMask: "255.255.255.255"
                )
            ]
        } else {
            ipv4.includedRoutes = []
        }
        ipv4.excludedRoutes = []
        networkSettings.ipv4Settings = ipv4

        if !matchTable.isEmpty {
            let dns = NEDNSSettings(servers: [TestKitConstants.virtualDNSAddress])
            dns.matchDomains = matchTable.matchDomains
            dns.matchDomainsNoSearch = true
            networkSettings.dnsSettings = dns
        }

        // Proxy settings only when the list is non-empty AND a listener is
        // running, so apps are never pointed at a dead 127.0.0.1 port.
        if !inspectDomains.isEmpty, proxyServer != nil {
            let proxy = NEProxySettings()
            proxy.httpEnabled = true
            proxy.httpsEnabled = true
            let proxyServer = NEProxyServer(
                address: "127.0.0.1",
                port: Int(TestKitConstants.proxyPort)
            )
            proxy.httpServer = proxyServer
            proxy.httpsServer = proxyServer
            proxy.matchDomains = inspectDomains
            networkSettings.proxySettings = proxy
        }

        networkSettings.mtu = NSNumber(value: TestKitConstants.tunnelMTU)
        return networkSettings
    }

    private func applyNetworkSettings(completion: @escaping (Error?) -> Void) {
        let networkSettings: NEPacketTunnelNetworkSettings
        do {
            networkSettings = try makeNetworkSettings()
        } catch {
            completion(error)
            return
        }
        setTunnelNetworkSettings(networkSettings) { [weak self] error in
            guard let self else { return }
            self.stateQueue.async {
                guard error == nil else {
                    completion(error)
                    return
                }
                self.logFlusher.start()
                self.startReadLoopIfNeeded()
                completion(nil)
            }
        }
    }

    /// Re-reads the active profile and the inspect settings, then re-applies.
    /// When both lists are empty the tunnel is cancelled (brief rule 3).
    private func reload(completion: @escaping (Error?) -> Void) {
        // A reload that races a stop (both lists emptied, then re-enabled
        // before teardown) must not re-apply settings on a stopped tunnel.
        guard !isStopped else {
            completion(nil)
            return
        }
        let active: ActiveProfile?
        do {
            active = try store.loadActiveProfile()
        } catch {
            completion(error)
            return
        }
        let profile = active?.profile ?? Profile(name: "Default")
        settings = active?.settings ?? AppSettings()
        inspectSettings = store.loadInspectSettings()
        rules = loadRules(for: profile)
        matchTable = MatchTable(entries: profile.enabledEntries)
        loadCertificateAuthority()
        forwarder?.updateUpstreamHost(settings.upstreamDNS)

        let hasDNS = !matchTable.isEmpty
        let hasProxy = !inspectSettings.normalizedInspectDomains.isEmpty

        guard hasDNS || hasProxy else {
            logger.info("no match domains and no inspect domains after reload; stopping tunnel")
            stopEverything(reason: nil)
            cancelTunnelWithError(nil)
            completion(nil)
            return
        }

        var proxyError: Error?
        do {
            try startProxyIfNeeded()
            proxyServer?.update(matchTable: matchTable, settings: inspectSettings, rules: rules)
            if !hasProxy {
                stopProxy()
            }
        } catch {
            // Keep Hosts Mapper updates working: apply the DNS part even when
            // the proxy listener cannot start. `makeNetworkSettings` leaves the
            // proxy out while no listener is running.
            logger.error("proxy failed to start on reload: \(error.localizedDescription)")
            proxyError = error
            guard hasDNS else {
                completion(error)
                return
            }
        }

        applyNetworkSettings { error in
            completion(error ?? proxyError)
        }
    }

    private func startProxyIfNeeded() throws {
        let inspectDomains = inspectSettings.normalizedInspectDomains
        guard !inspectDomains.isEmpty else { return }
        if proxyServer != nil { return }

        var mitm: MITMConfiguration?
        if let certificateAuthority {
            mitm = MITMConfiguration(
                certificateAuthority: certificateAuthority,
                bodiesDirectoryPath: BodyStore(appGroup: store).directory.path,
                rules: rules,
                mapLocalDirectoryPath: store.mapLocalDirectory.path
            )
        }

        let configuration = ProxyServer.Configuration(
            matchTable: matchTable,
            inspectSettings: inspectSettings,
            captureDatabasePath: store.url(for: TestKitConstants.FileName.captureDatabase).path,
            mitm: mitm,
            rules: rules,
            autoBypassStore: AutoBypassStore(appGroup: store)
        )
        let server = try ProxyServer(configuration: configuration)
        server.runtime.setPaused(capturePaused)
        do {
            _ = try server.start(port: TestKitConstants.proxyPort)
        } catch {
            server.stop()
            throw error
        }
        proxyServer = server
        logger.info("local proxy listening on 127.0.0.1:\(TestKitConstants.proxyPort)")
    }

    private func loadRules(for profile: Profile) -> [Rule] {
        let document = store.loadRulesDocument()
        if let ruleSetID = profile.ruleSetID,
           let set = document.sets.first(where: { $0.id == ruleSetID }) {
            return set.rules
        }
        return document.activeSet?.rules ?? []
    }

    /// Loads the shared root CA. Absent or unreadable means "metadata only":
    /// the proxy keeps working with CONNECT tunnels.
    private func loadCertificateAuthority() {
        do {
            certificateAuthority = try CertificateAuthority.load(store: KeychainCAPrivateKeyStore(), appGroup: store)
        } catch {
            certificateAuthority = nil
            logger.error("could not load root CA: \(error.localizedDescription)")
        }
    }

    private func stopProxy() {
        proxyServer?.stop()
        proxyServer = nil
    }

    private func wipeAllData() {
        proxyServer?.clearSessions()
        logFlusher.clear()
        store.clearQueryLog()
        BodyStore(appGroup: store).deleteAll()
    }

    // MARK: - Packet loop

    private func startReadLoopIfNeeded() {
        guard !isReading, !isStopped else { return }
        isReading = true
        readNextBatch()
    }

    private func readNextBatch() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            self.stateQueue.async {
                for (index, packet) in packets.enumerated() {
                    let family = index < protocols.count ? protocols[index].int32Value : AF_INET
                    self.handlePacket(Data(packet), family: family)
                }
                if self.isReading {
                    self.readNextBatch()
                }
            }
        }
    }

    private func handlePacket(_ data: Data, family: Int32) {
        guard family == AF_INET else { return }
        guard let packet = IPv4UDPPacket.parse([UInt8](data)) else { return }
        guard packet.destinationPort == TestKitConstants.dnsPort else { return }
        guard matchTable.isEmpty == false else { return }
        guard let query = DNSMessage.parse(Data(packet.payload)) else {
            logger.debug("dropped malformed DNS query from port \(packet.sourcePort)")
            return
        }

        let question = query.question
        let domain = question?.name ?? ""
        let typeName = question.map { DNSTypeNumber.name(for: $0.type) } ?? "?"

        switch DNSResolverLogic.decide(query, table: matchTable) {
        case .answer(let response):
            let entry = matchTable.lookup(domain)
            sendResponse(response, to: packet)
            logFlusher.append(QueryLogEntry(
                domain: domain,
                type: typeName,
                outcome: .mapped,
                detail: entry?.ipv4OrNil ?? entry?.ipv6OrNil
            ))

        case .forward:
            forward(query, packet: packet, domain: domain, typeName: typeName)

        case .drop:
            logFlusher.append(QueryLogEntry(domain: domain, type: typeName, outcome: .dropped))
        }
    }

    private func forward(_ query: DNSMessage, packet: UDPPacket, domain: String, typeName: String) {
        guard let forwarder else {
            logFlusher.append(QueryLogEntry(domain: domain, type: typeName, outcome: .dropped))
            return
        }
        forwarder.forward(packet: packet, transactionID: query.id) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let payload):
                // An IPv4 datagram carries at most 65507 bytes of UDP payload;
                // a larger upstream reply (possible over IPv6) cannot be
                // relayed, so answer SERVFAIL instead of tripping the builder.
                guard payload.count <= IPv4UDPPacket.maxUDPPayload else {
                    self.sendResponse(query.servFailResponse(), to: packet)
                    self.logFlusher.append(QueryLogEntry(
                        domain: domain,
                        type: typeName,
                        outcome: .failed,
                        detail: "upstream reply too large"
                    ))
                    return
                }
                self.sendResponse(payload, to: packet)
                self.logFlusher.append(QueryLogEntry(
                    domain: domain,
                    type: typeName,
                    outcome: .forwarded,
                    detail: self.settings.upstreamDNS
                ))
            case .failure(let error):
                switch error {
                case .cancelled:
                    return
                case .capacityExceeded:
                    self.logFlusher.append(QueryLogEntry(
                        domain: domain,
                        type: typeName,
                        outcome: .dropped,
                        detail: "too many queries in flight"
                    ))
                case .timedOut, .connectionFailed:
                    self.sendResponse(query.servFailResponse(), to: packet)
                    self.logFlusher.append(QueryLogEntry(
                        domain: domain,
                        type: typeName,
                        outcome: .failed,
                        detail: error == .timedOut ? "timeout" : "upstream error"
                    ))
                }
            }
        }
    }

    private func sendResponse(_ payload: Data, to packet: UDPPacket) {
        let reply = UDPPacket(
            sourceAddress: packet.destinationAddress,
            destinationAddress: packet.sourceAddress,
            sourcePort: packet.destinationPort,
            destinationPort: packet.sourcePort,
            payload: [UInt8](payload)
        )
        let bytes = IPv4UDPPacket.build(reply)
        packetFlow.writePackets([Data(bytes)], withProtocols: [NSNumber(value: AF_INET)])
    }

    // MARK: - Teardown

    private func stopEverything(reason: NEProviderStopReason?) {
        isStopped = true
        isReading = false
        forwarder?.cancelAll()
        forwarder = nil
        stopProxy()
        logFlusher.stop()
        if let reason {
            logger.info("tunnel stopped, reason \(reason.rawValue)")
        }
    }
}

/// Typed errors surfaced to the app (mapped to localized strings there).
enum TunnelProviderError: LocalizedError {
    case noEnabledEntries

    var errorCode: TunnelErrorCode {
        switch self {
        case .noEnabledEntries: return .noEnabledEntries
        }
    }

    var errorDescription: String? {
        "tunnel error \(errorCode.rawValue)"
    }

    /// Bridged as NSError so the app can read the code from `NEVPNError` /
    /// `connection.error` without importing the extension module.
    var nsError: NSError {
        NSError(
            domain: TestKitConstants.tunnelErrorDomain,
            code: errorCode.rawValue,
            userInfo: [NSLocalizedDescriptionKey: errorDescription ?? "tunnel error"]
        )
    }
}
