import SwiftUI
import TestKitShared

/// Add / edit one host entry with inline validation. Validation reuses the
/// Shared normalizer and validators; nothing is reimplemented here.
struct EntryEditView: View {
    @EnvironmentObject private var model: HostsMapperViewModel
    @Environment(\.dismiss) private var dismiss

    private let original: HostEntry?

    @State private var hostname: String
    @State private var ipv4: String
    @State private var ipv6: String
    @State private var isEnabled: Bool
    @State private var note: String
    @State private var validationMessage: String?
    @State private var isSaving = false

    init(entry: HostEntry?) {
        original = entry
        _hostname = State(initialValue: entry?.hostname ?? "")
        _ipv4 = State(initialValue: entry?.ipv4OrNil ?? "")
        _ipv6 = State(initialValue: entry?.ipv6OrNil ?? "")
        _isEnabled = State(initialValue: entry?.enabled ?? true)
        _note = State(initialValue: entry?.note ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("hosts.entry.hostname", text: $hostname)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.next)
                    if let punycodeHint {
                        Text("hosts.entry.punycodeHint \(punycodeHint)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("hosts.entry.hostname.header")
                } footer: {
                    Text("hosts.entry.hostname.footer")
                }

                Section {
                    TextField("hosts.entry.ipv4", text: $ipv4)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("hosts.entry.ipv4.header")
                } footer: {
                    Text("hosts.entry.ipv4.footer")
                }

                Section {
                    Toggle("hosts.entry.enabled", isOn: $isEnabled)
                }

                Section {
                    TextField("hosts.entry.ipv6", text: $ipv6)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("hosts.entry.note", text: $note)
                } header: {
                    Text("hosts.entry.more.header")
                } footer: {
                    Text("hosts.entry.address.footer")
                }

                if let validationMessage {
                    Section {
                        Text(validationMessage)
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }

                if let original {
                    Section {
                        EntryTestButton(entry: original)
                    }
                }
            }
            .navigationTitle(original == nil ? "hosts.entry.new" : "hosts.entry.edit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.save") {
                        Task { await save() }
                    }
                    .disabled(isSaving)
                }
            }
        }
    }

    private var punycodeHint: String? {
        guard let normalized = HostnameNormalizer.normalizeOrNil(hostname) else { return nil }
        guard normalized.contains("xn--") else { return nil }
        guard normalized != hostname else { return nil }
        return normalized
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        validationMessage = nil

        let entry = HostEntry(
            id: original?.id ?? UUID(),
            hostname: hostname,
            ipv4: ipv4,
            ipv6: ipv6.isEmpty ? nil : ipv6,
            enabled: isEnabled,
            note: note
        )
        do {
            try await model.saveEntry(entry, replacingID: original?.id)
            dismiss()
        } catch {
            validationMessage = ValidationMessage.text(for: error)
        }
    }
}

#Preview {
    EntryEditView(entry: nil)
        .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
}
