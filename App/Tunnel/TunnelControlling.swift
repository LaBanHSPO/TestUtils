import Foundation

/// Connection state shown in the UI, independent of NetworkExtension so it can
/// be faked in tests.
enum TunnelConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case disconnecting
    /// Carries a localization key for the failure.
    case failed(String)

    var isConnected: Bool { self == .connected }
    var isBusy: Bool { self == .connecting || self == .disconnecting }

    var localizationKey: String {
        switch self {
        case .idle: return "hosts.status.idle"
        case .connecting: return "hosts.status.connecting"
        case .connected: return "hosts.status.connected"
        case .disconnecting: return "hosts.status.disconnecting"
        case .failed(let key): return key
        }
    }
}

/// The surface the Hosts Mapper view model needs from the tunnel. `TunnelManager`
/// is the production implementation; tests use a recording fake so the
/// save-then-reload ordering is observable.
@MainActor
protocol TunnelControlling: AnyObject {
    var state: TunnelConnectionState { get }
    var stateDidChange: (() -> Void)? { get set }

    func start() async
    func stop()
    func reloadExtension() async
    func sendCommand(_ name: String) async
}
