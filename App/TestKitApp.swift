import SwiftUI

@main
struct TestKitApp: App {
    @StateObject private var hostsModel: HostsMapperViewModel
    @StateObject private var inspectorModel: InspectorViewModel

    init() {
        // Both areas share one tunnel, so the connection bar and the inspector agree on its state.
        let tunnel = TunnelManager()
        _hostsModel = StateObject(
            wrappedValue: HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: tunnel)
        )
        _inspectorModel = StateObject(
            wrappedValue: InspectorViewModel(tunnel: tunnel)
        )
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                HomeView()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ConnectionBar()
            }
            .environmentObject(hostsModel)
            .environmentObject(inspectorModel)
        }
    }
}
