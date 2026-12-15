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
            if model.profiles.count > 1 {
                Section {
                    profileRow
                }
            }

            Section {
                if model.entries.isEmpty {
                    emptyState
                } else {
                    ForEach(model.entries) { entry in
                        EntryRow(
                            entry: entry,
                            isEnabled: Binding(
                                get: { entry.enabled },
                                set: { newValue in
                                    Task { await model.setEntryEnabled(entry.id, enabled: newValue) }
                                }
                            ),
                            onOpen: { activeSheet = .editEntry(entry) }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                Task { await model.deleteEntry(id: entry.id) }
                            } label: {
                                Label("common.delete", systemImage: "trash")
                            }
                        }
                    }
                }

                Button {
                    activeSheet = .newEntry
                } label: {
                    Label("hosts.addHost", systemImage: "plus.circle.fill")
                        .font(.body.weight(.semibold))
                }
            } header: {
                Text("hosts.step1.header")
            } footer: {
                if !model.entries.isEmpty {
                    Text("hosts.step1.footer")
                }
            }

            Section {
                connectionCard
            } header: {
                Text("hosts.step2.header")
            } footer: {
                Text("hosts.connection.detail")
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
                    Button("hosts.profiles.manage") { activeSheet = .profiles }
                    Button("hosts.importExport") { activeSheet = .importExport }
                    Button("hosts.queryLog") { activeSheet = .queryLog }
                    Button("hosts.settings") { activeSheet = .settings }
                    Button("hosts.help") { activeSheet = .help }
                } label: {
                    Text("hosts.advanced")
                }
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

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("hosts.empty.title")
                .font(.headline)
            Text("hosts.empty.body")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.isConnected ? Color.green : Color.secondary)
                    .frame(width: 10, height: 10)
                Text(LocalizedStringKey(model.statusKey))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(model.isConnected ? .green : .primary)
                Spacer()
                Text("hosts.step2.enabledCount \(model.enabledEntriesCount)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            if model.enabledEntriesCount == 0 && !model.isConnected {
                Label("hosts.empty.warning", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }

            Button {
                Task { await model.toggleConnection() }
            } label: {
                Text(model.isConnected ? "hosts.disconnect" : "hosts.connect")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isConnected ? .red : .accentColor)
            .disabled(model.connectionState.isBusy)
            .accessibilityHint(Text("hosts.connect.hint"))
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
    @Binding var isEnabled: Bool
    let onOpen: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button(action: onOpen) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.hostname)
                            .font(.body.monospaced())
                        Text(verbatim: "→ \(addressText)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                        if !entry.note.isEmpty {
                            Text(entry.note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .opacity(entry.enabled ? 1 : 0.55)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("hosts.entry.row.hint"))

            Toggle(isOn: $isEnabled) {
                Text(entry.hostname)
            }
            .labelsHidden()
        }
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
