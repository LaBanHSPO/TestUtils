import SwiftUI
import TestKitShared

/// Profile management: add, rename, duplicate, delete. The active profile
/// cannot be deleted; switching profiles saves and reloads the extension.
struct ProfilesView: View {
    @EnvironmentObject private var model: HostsMapperViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var isAdding = false
    @State private var newName = ""
    @State private var renameTarget: Profile?
    @State private var renameText = ""
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(model.profiles) { profile in
                    Button {
                        Task { await model.selectProfile(id: profile.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.name)
                                Text(profile.entries.count == 1
                                     ? String(localized: "profile.entryCount.one")
                                     : String(format: String(localized: "profile.entryCount.other"), profile.entries.count))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if profile.id == model.activeProfileID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .tint(.primary)
                    .contextMenu {
                        Button("profile.rename") {
                            renameTarget = profile
                            renameText = profile.name
                        }
                        Button("profile.duplicate") {
                            Task { await model.duplicateProfile(id: profile.id) }
                        }
                        if profile.id != model.activeProfileID {
                            Button("common.delete", role: .destructive) {
                                Task {
                                    do {
                                        try await model.deleteProfile(id: profile.id)
                                    } catch {
                                        errorMessage = ValidationMessage.text(for: error)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("hosts.profiles.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        newName = ""
                        isAdding = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(Text("profile.add"))
                }
            }
            .alert("profile.add", isPresented: $isAdding) {
                TextField("profile.name", text: $newName)
                Button("common.cancel", role: .cancel) {}
                Button("common.save") {
                    Task {
                        do {
                            try await model.addProfile(named: newName)
                        } catch {
                            errorMessage = ValidationMessage.text(for: error)
                        }
                    }
                }
            }
            .alert("profile.rename", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("profile.name", text: $renameText)
                Button("common.cancel", role: .cancel) { renameTarget = nil }
                Button("common.save") {
                    if let target = renameTarget {
                        Task {
                            do {
                                try await model.renameProfile(id: target.id, to: renameText)
                            } catch {
                                errorMessage = ValidationMessage.text(for: error)
                            }
                        }
                    }
                    renameTarget = nil
                }
            }
            .alert("common.error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("common.ok", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }
}

#Preview {
    ProfilesView()
        .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
}
