import Foundation
import NetworkExtension
import os
import UIKit
import TestKitShared

/// Wraps the single `NETunnelProviderManager` configuration for the app.
///
/// The app only ever saves the profile JSON and then sends a `reload` command;
/// it never writes extension-owned state (the query log, the capture store).
@MainActor
final class TunnelManager: NSObject, TunnelControlling {
    private(set) var state: TunnelConnectionState = .idle {
        didSet {
            if state != oldValue {
                stateDidChange?()
            }
        }
    }

    var stateDidChange: (() -> Void)?

    private var manager: NETunnelProviderManager?
    private var statusObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private let logger = Logger(subsystem: TestKitConstants.appLogSubsystem, category: "tunnel")

    override init() {
        super.init()
        // The status notification can be missed while the app is suspended, so
        // the bar would stay on "connecting". Re-read the real status on return.
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let manager = self.manager else { return }
                self.apply(status: manager.connection.status)
            }
        }
    }

    deinit {
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
        }
    }

    /// Loads or creates the VPN configuration. Safe to call repeatedly.
    func prepare() async {
        if manager == nil {
            await loadManager()
        }
    }

    // MARK: - TunnelControlling

    func start() async {
        if manager == nil {
            await loadManager()
        }
        guard let manager else {
            state = .failed(TunnelErrorCode.unknown.localizationKey)
            return
        }
        do {
            manager.isOnDemandEnabled = false
            try manager.connection.startVPNTunnel()
            state = .connecting
        } catch {
            logger.error("start failed: \(error.localizedDescription)")
            state = .failed(Self.localizationKey(for: error))
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
        state = .disconnecting
    }

    func reloadExtension() async {
        await sendProviderMessage(TestKitConstants.Command.reload)
    }

    func sendCommand(_ name: String) async {
        await sendProviderMessage(name)
    }

    // MARK: - Private

    private func loadManager() async {
        do {
            let existing = try await NETunnelProviderManager.loadAllFromPreferences()
            let manager = existing.first ?? NETunnelProviderManager()
            manager.localizedDescription = TestKitConstants.vpnConfigurationName

            if manager.protocolConfiguration == nil {
                let proto = NETunnelProviderProtocol()
                proto.providerBundleIdentifier = TestKitConstants.extensionBundleID
                proto.serverAddress = TestKitConstants.vpnServerAddress
                manager.protocolConfiguration = proto
            }
            manager.isEnabled = true
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()

            self.manager = manager
            observe(manager)
            apply(status: manager.connection.status)
        } catch {
            logger.error("loading tunnel manager failed: \(error.localizedDescription)")
            state = .failed(Self.localizationKey(for: error))
        }
    }

    private func observe(_ manager: NETunnelProviderManager) {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: manager.connection,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.apply(status: self.manager?.connection.status ?? .invalid)
            }
        }
    }

    private func apply(status: NEVPNStatus) {
        switch status {
        case .invalid, .disconnected:
            state = .idle
        case .connecting:
            state = .connecting
        case .connected, .reasserting:
            // Reasserting is a network change on a live tunnel; traffic still flows.
            state = .connected
        case .disconnecting:
            state = .disconnecting
        @unknown default:
            state = .idle
        }
    }

    private func sendProviderMessage(_ name: String) async {
        if manager == nil {
            await loadManager()
        }
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected
        else { return }

        let data = ProviderCommand(name: name).encoded()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            do {
                try session.sendProviderMessage(data) { reply in
                    if let reply, let command = try? JSONDecoder().decode(ProviderCommand.self, from: reply),
                       command.success == false {
                        self.logger.error("provider command \(name) failed: \(command.message ?? "")")
                    }
                    continuation.resume()
                }
            } catch {
                self.logger.error("sendProviderMessage \(name) failed: \(error.localizedDescription)")
                continuation.resume()
            }
        }
    }

    /// Maps errors that cross the extension boundary to localization keys.
    static func localizationKey(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == TestKitConstants.tunnelErrorDomain,
           let code = TunnelErrorCode(rawValue: nsError.code) {
            return code.localizationKey
        }
        if nsError.domain == NEVPNErrorDomain {
            return "tunnel.error.nevpn"
        }
        return TunnelErrorCode.unknown.localizationKey
    }
}
