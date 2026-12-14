import SwiftUI
import TestKitShared

struct HostsMapperView: View {
    @EnvironmentObject private var model: HostsMapperViewModel
    @State private var activeSheet: HostsSheet?

    private enum HostsSheet: Identifiable {
        case newEntry
        case editEntry(HostEntry)
        case profiles
        case importExport
        case queryLog
        case settings
        case help

        var id: String {
            switch self {
            case .newEntry: return "new"
            case .editEntry(let entry): return "edit-\(entry.id.uuidString)"
            case .profiles: return "profiles"
            case .importExport: return "import-export"
            case .queryLog: return "query-log"
            case .settings: return "settings"
            case .help: return "help"
            }
        }
    }

    var body: some View {
        List {
            Section {
                connectionCard
            }

            Section {
                profileRow
            } header: {
                Text("hosts.profile.header")
            }

            Section {
                if model.entries.isEmpty {
                    Text("hosts.entries.empty")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                } else {
                    ForEach(model.entries) { entry in
                        Button {
                            activeSheet = .editEntry(entry)
                        } label: {
                            EntryRow(entry: entry)
                        }
                        .tint(.primary)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                Task { await model.deleteEntry(id: entry.id) }
                            } label: {
                                Label("common.delete", systemImage: "trash")
                            }
                            Button {
                                Task { await model.setEntryEnabled(entry.id, enabled: !entry.enabled) }
                            } label: {
                                Label(
                                    entry.enabled ? "common.disable" : "common.enable",
                                    systemImage: entry.enabled ? "pause.circle" : "play.circle"
                                )
                            }
                            .tint(.orange)
                        }
                    }
                }
            } header: {
                Text("hosts.entries.header")
            } footer: {
                Text("hosts.entries.footer")
            }

            Section {
                Text("hosts.privacy.note")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("hosts.title")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("hosts.addEntry") { activeSheet = .newEntry }
                    Button("hosts.importExport") { activeSheet = .importExport }
                    Button("hosts.queryLog") { activeSheet = .queryLog }
                    Button("hosts.settings") { activeSheet = .settings }
                    Button("hosts.profiles.manage") { activeSheet = .profiles }
                    Button("hosts.help") { activeSheet = .help }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(Text("hosts.menu"))
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .newEntry:
                EntryEditView(entry: nil)
            case .editEntry(let entry):
                EntryEditView(entry: entry)
            case .profiles:
                ProfilesView()
            case .importExport:
                ImportExportView()
            case .queryLog:
                QueryLogView()
            case .settings:
                SettingsView()
            case .help:
                HelpView()
            }
        }
        .alert(
            "common.error",
            isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { isPresented in
                    if !isPresented { model.alertMessage = nil }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                model.alertMessage = nil
            }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }

    // MARK: - Pieces

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("hosts.connection.title")
                        .font(.headline)
                    Text(LocalizedStringKey(model.statusKey))
                        .font(.subheadline)
                        .foregroundStyle(model.isConnected ? .green : .secondary)
                }
                Spacer(minLength: 12)
                Button {
                    Task { await model.toggleConnection() }
                } label: {
                    Text(model.isConnected ? "hosts.disconnect" : "hosts.connect")
                        .font(.body.weight(.semibold))
                        .frame(minWidth: 104)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(model.isConnected ? .red : .accentColor)
                .disabled(model.connectionState.isBusy)
                .accessibilityLabel(Text(model.isConnected ? "hosts.disconnect" : "hosts.connect"))
                .accessibilityHint(Text("hosts.connect.hint"))
            }

            if model.enabledEntriesCount == 0 {
                Text("hosts.empty.warning")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Text("hosts.connection.detail")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var profileRow: some View {
        HStack {
            Text("hosts.profile.active")
            Spacer()
            Menu {
                ForEach(model.profiles) { profile in
                    Button {
                        Task { await model.selectProfile(id: profile.id) }
                    } label: {
                        if profile.id == model.activeProfileID {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
                Divider()
                Button("hosts.profiles.manage") { activeSheet = .profiles }
            } label: {
                HStack(spacing: 4) {
                    Text(model.activeProfile.name)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption)
                }
            }
            .accessibilityLabel(Text("hosts.profile.active"))
        }
    }
}

private struct EntryRow: View {
    let entry: HostEntry

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.enabled ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(entry.enabled ? Color.green : Color.secondary)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.hostname)
                    .font(.body.monospaced())
                Text(addressText)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                if !entry.note.isEmpty {
                    Text(entry.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .opacity(entry.enabled ? 1 : 0.55)
        .accessibilityElement(children: .combine)
    }

    private var addressText: String {
        switch (entry.ipv4OrNil, entry.ipv6OrNil) {
        case let (ipv4?, ipv6?): return "\(ipv4) · \(ipv6)"
        case let (ipv4?, nil): return ipv4
        case let (nil, ipv6?): return ipv6
        case (nil, nil): return ""
        }
    }
}

#Preview {
    NavigationStack {
        HostsMapperView()
    }
    .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
}
