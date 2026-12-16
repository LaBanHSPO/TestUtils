import SwiftUI

/// Home screen: a list of tools. Hosts Mapper is real; the other cards are
/// disabled placeholders for the next modules.
struct HomeView: View {
    var body: some View {
        List {
            Section {
                NavigationLink {
                    HostsMapperView()
                } label: {
                    ToolRow(
                        symbol: "network",
                        titleKey: "home.hostsMapper.title",
                        subtitleKey: "home.hostsMapper.subtitle"
                    )
                }
            }

            Section("home.comingSoon") {
                ToolRow(
                    symbol: "lock.shield",
                    titleKey: "home.sslPinning.title",
                    subtitleKey: "home.comingSoon.subtitle",
                    isDisabled: true
                )
                NavigationLink {
                    InspectorHomeView()
                } label: {
                    ToolRow(
                        symbol: "arrow.left.arrow.right.circle",
                        titleKey: "home.httpInspector.title",
                        subtitleKey: "home.httpInspector.subtitle"
                    )
                }
                ToolRow(
                    symbol: "magnifyingglass.circle",
                    titleKey: "home.portScan.title",
                    subtitleKey: "home.comingSoon.subtitle",
                    isDisabled: true
                )
            }
        }
        .navigationTitle("home.title")
        // Only the root screen carries the bar; pushed screens keep their full height.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            ConnectionBar()
        }
    }
}

private struct ToolRow: View {
    let symbol: String
    let titleKey: LocalizedStringKey
    let subtitleKey: LocalizedStringKey
    var isDisabled = false

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(isDisabled ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleKey)
                    .font(.body.weight(.medium))
                Text(subtitleKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 4)
        .opacity(isDisabled ? 0.6 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isDisabled ? [.isStaticText] : [])
    }
}

#Preview {
    NavigationStack {
        HomeView()
    }
    .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
    .environmentObject(InspectorViewModel(tunnel: TunnelManager()))
}
