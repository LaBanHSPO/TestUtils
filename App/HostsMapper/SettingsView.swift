import SwiftUI
import TestKitShared

/// Upstream DNS (validated: no loopback, no 198.18.0.0/15, not empty) and log
/// maintenance.
struct SettingsView: View {
    @EnvironmentObject private var model: HostsMapperViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var upstreamText = ""
    @State private var errorMessage: String?
    @State private var savedMessage: String?
    @State private var isConfirmingClear = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("settings.upstream", text: $upstreamText)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("common.save") {
                        Task { await save() }
                    }
                } header: {
                    Text("settings.upstream.header")
                } footer: {
                    Text("settings.upstream.footer")
                }

                Section {
                    Button("settings.clearLogs", role: .destructive) {
                        isConfirmingClear = true
                    }
                } footer: {
                    Text("settings.clearLogs.footer")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }

                if let savedMessage {
                    Section {
                        Text(savedMessage)
                            .foregroundStyle(.green)
                            .font(.callout)
                    }
                }
            }
            .navigationTitle("settings.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.done") { dismiss() }
                }
            }
            .onAppear {
                upstreamText = model.upstreamDNS
            }
            .confirmationDialog("settings.clearLogs.confirm", isPresented: $isConfirmingClear, titleVisibility: .visible) {
                Button("settings.clearLogs", role: .destructive) {
                    Task { await model.clearLogs() }
                }
                Button("common.cancel", role: .cancel) {}
            }
        }
    }

    private func save() async {
        errorMessage = nil
        savedMessage = nil
        do {
            try await model.updateUpstreamDNS(upstreamText)
            upstreamText = model.upstreamDNS
            savedMessage = String(localized: "settings.saved")
        } catch {
            errorMessage = ValidationMessage.text(for: error)
        }
    }
}

#Preview {
    SettingsView()
        .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
}
