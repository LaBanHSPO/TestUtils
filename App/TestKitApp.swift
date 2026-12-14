import SwiftUI

@main
struct TestKitApp: App {
    @StateObject private var hostsModel: HostsMapperViewModel
    @StateObject private var inspectorModel: InspectorViewModel

    init() {
        // One connection object per area keeps the VPN status observation simple.
        _hostsModel = StateObject(
            wrappedValue: HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager())
        )
        _inspectorModel = StateObject(
            wrappedValue: InspectorViewModel(tunnel: TunnelManager())
        )
    }

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                HomeView()
            }
            .environmentObject(hostsModel)
            .environmentObject(inspectorModel)
        }
    }
}
