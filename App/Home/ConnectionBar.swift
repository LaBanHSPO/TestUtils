import SwiftUI

/// Shared bottom bar: one place to connect or disconnect the tunnel for every
/// tool, plus compact status icons. The MITM and auto-bypass notices are icons;
/// tapping one expands its explanation above the bar so the screen keeps its
/// space and nothing overlaps the navigation bar.
struct ConnectionBar: View {
    @EnvironmentObject private var hosts: HostsMapperViewModel
    @EnvironmentObject private var inspector: InspectorViewModel
    @State private var expanded: Notice?

    private enum Notice {
        case mitm
        case bypass
    }

    var body: some View {
        VStack(spacing: 0) {
            if let notice = visibleNotice {
                noticeRow(notice)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            controls
        }
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .animation(.easeInOut(duration: 0.2), value: visibleNotice)
        .onAppear { inspector.refreshRootCA() }
        .alert(
            "common.error",
            isPresented: Binding(
                get: { hosts.alertMessage != nil },
                set: { isPresented in
                    if !isPresented { hosts.alertMessage = nil }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                hosts.alertMessage = nil
            }
        } message: {
            Text(hosts.alertMessage ?? "")
        }
    }

    // MARK: - State

    private var bypassHost: String? { inspector.autoBypassBannerHost }

    /// The expanded notice only shows while its condition still holds.
    private var visibleNotice: Notice? {
        switch expanded {
        case .mitm where inspector.isMITMActive: return .mitm
        case .bypass where bypassHost != nil: return .bypass
        default: return nil
        }
    }

    private func toggle(_ notice: Notice) {
        expanded = (expanded == notice) ? nil : notice
    }

    // MARK: - Pieces

    private var controls: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(hosts.isConnected ? Color.green : Color.secondary)
                        .frame(width: 9, height: 9)
                    Text(LocalizedStringKey(hosts.statusKey))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(hosts.isConnected ? .green : .primary)
                        .lineLimit(1)
                }
                Text("hosts.step2.enabledCount \(hosts.enabledEntriesCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            if inspector.isMITMActive {
                badge(
                    symbol: "lock.open.display",
                    tint: .orange,
                    label: Text("mitm.banner.active"),
                    isSelected: expanded == .mitm
                ) { toggle(.mitm) }
            }

            if let host = bypassHost {
                badge(
                    symbol: "lock.trianglebadge.exclamationmark",
                    tint: .yellow,
                    label: Text(bypassMessage(host)),
                    isSelected: expanded == .bypass
                ) { toggle(.bypass) }
            }

            Button {
                Task { await hosts.toggleConnection() }
            } label: {
                Text(hosts.isConnected ? "hosts.disconnect" : "hosts.connect")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(hosts.isConnected ? .red : .accentColor)
            .disabled(hosts.connectionState.isBusy)
            .accessibilityHint(Text("hosts.connect.hint"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func badge(
        symbol: String,
        tint: Color,
        label: Text,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(isSelected ? 0.28 : 0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func noticeRow(_ notice: Notice) -> some View {
        HStack(alignment: .top, spacing: 8) {
            switch notice {
            case .mitm:
                Image(systemName: "lock.open.display")
                    .font(.caption)
                Text("mitm.banner.active")
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            case .bypass:
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                Text(bypassMessage(bypassHost ?? ""))
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    inspector.autoBypassBannerHost = nil
                    expanded = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("common.dismiss"))
            }
        }
        .foregroundStyle(notice == .mitm ? Color.orange : Color.primary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background((notice == .mitm ? Color.orange : Color.yellow).opacity(notice == .mitm ? 0.14 : 0.25))
        .accessibilityElement(children: .combine)
    }

    private func bypassMessage(_ host: String) -> String {
        String(format: String(localized: "autoBypass.banner"), host)
    }
}
