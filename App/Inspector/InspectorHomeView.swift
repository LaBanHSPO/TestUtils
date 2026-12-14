import SwiftUI
import TestKitShared

/// Inspector home: inspect domains, bypass list, capture controls, and a link to
/// the sessions list. The authorized-use warning is shown once.
struct InspectorHomeView: View {
    @EnvironmentObject private var model: InspectorViewModel
    @AppStorage("inspector.authorizedWarningSeen") private var warningSeen = false
    @State private var newInspectDomain = ""
    @State private var newBypassDomain = ""
    @State private var showWarning = false
    @State private var isConfirmingClear = false
    @State private var sessionStore = SessionsStore()

    var body: some View {
        List {
            if !model.isTunnelConnected {
                Section {
                    Label("inspector.tunnel.disconnected", systemImage: "wifi.slash")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }

            Section {
                if model.inspectDomains.isEmpty {
                    Text("inspector.domains.empty")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.inspectDomains, id: \.self) { domain in
                        HStack {
                            Text(domain).font(.body.monospaced())
                            Spacer()
                            Button(role: .destructive) {
                                Task { await model.removeInspectDomain(domain) }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("common.delete"))
                        }
                    }
                }

                HStack {
                    TextField("inspector.domains.placeholder", text: $newInspectDomain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("inspector.domains.add") {
                        let value = newInspectDomain
                        newInspectDomain = ""
                        Task { await model.addInspectDomain(value) }
                    }
                    .disabled(newInspectDomain.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("inspector.domains.header")
            } footer: {
                Text("inspector.domains.footer")
            }

            Section {
                ForEach(model.bypassDomains, id: \.self) { domain in
                    HStack {
                        Text(domain).font(.body.monospaced())
                        Spacer()
                        if InspectSettings.appleFloorDomains.contains(domain) {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Button(role: .destructive) {
                                Task { await model.removeBypassDomain(domain) }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("common.delete"))
                        }
                    }
                }

                HStack {
                    TextField("inspector.domains.placeholder", text: $newBypassDomain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("inspector.bypass.add") {
                        let value = newBypassDomain
                        newBypassDomain = ""
                        Task { await model.addBypassDomain(value) }
                    }
                    .disabled(newBypassDomain.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("inspector.bypass.header")
            } footer: {
                Text("inspector.bypass.footer")
            }

            Section {
                Button {
                    Task { await model.togglePause() }
                } label: {
                    Label(
                        model.isPaused ? "inspector.capture.resume" : "inspector.capture.pause",
                        systemImage: model.isPaused ? "play.circle" : "pause.circle"
                    )
                }

                NavigationLink {
                    SessionsListView(store: sessionStore)
                } label: {
                    HStack {
                        Label("inspector.sessions", systemImage: "list.bullet.rectangle")
                        Spacer()
                        Text(String(format: String(localized: "inspector.sessions.count"), model.sessionCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Button(role: .destructive) {
                    isConfirmingClear = true
                } label: {
                    Label("inspector.clear", systemImage: "trash")
                }
            } header: {
                Text("inspector.capture.header")
            }

            Section {
                Text("inspector.privacy.note")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("inspector.title")
        .alert("inspector.warning.title", isPresented: $showWarning) {
            Button("inspector.warning.ack") {
                warningSeen = true
            }
        } message: {
            Text("inspector.warning.body")
        }
        .alert(
            "common.error",
            isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { if !$0 { model.alertMessage = nil } }
            )
        ) {
            Button("common.ok", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .confirmationDialog("inspector.clear.confirm", isPresented: $isConfirmingClear, titleVisibility: .visible) {
            Button("inspector.clear", role: .destructive) {
                Task { await model.clearSessions() }
            }
            Button("common.cancel", role: .cancel) {}
        }
        .onAppear {
            if !warningSeen {
                showWarning = true
            }
            model.refreshSessionCount()
        }
    }
}

#Preview {
    NavigationStack {
        InspectorHomeView()
    }
    .environmentObject(InspectorViewModel(tunnel: TunnelManager()))
}
