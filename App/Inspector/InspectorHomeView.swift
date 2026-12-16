import SwiftUI
import TestKitShared

/// Inspector home: inspect domains, bypass list, capture controls, and a link to
/// the sessions list. The authorized-use warning is shown once.
struct InspectorHomeView: View {
    @EnvironmentObject private var model: InspectorViewModel
    @EnvironmentObject private var hosts: HostsMapperViewModel
    @AppStorage("inspector.authorizedWarningSeen") private var warningSeen = false
    @State private var newInspectDomain = ""
    @State private var newBypassDomain = ""
    @State private var showWarning = false
    @State private var isConfirmingClear = false
    @State private var isConfirmingWipe = false
    @State private var sessionStore = SessionsStore()

    var body: some View {
        List {
            if !hosts.isConnected {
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

            if !model.autoBypassEntries.isEmpty {
                Section {
                    ForEach(model.autoBypassEntries, id: \.host) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.host).font(.body.monospaced())
                                Text(entry.date, format: .dateTime.day().month().hour().minute())
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                Task { await model.removeAutoBypass(host: entry.host) }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(Text("inspector.autoBypass.remove"))
                        }
                    }
                } header: {
                    Text("inspector.autoBypass.header")
                } footer: {
                    Text("inspector.autoBypass.footer")
                }
            }

            Section {
                NavigationLink {
                    CertificateOnboardingView()
                } label: {
                    HStack {
                        Label("certificate.title", systemImage: "checkmark.seal")
                        Spacer()
                        Text(model.hasRootCA ? "certificate.status.installed" : "certificate.status.missing")
                            .font(.caption)
                            .foregroundStyle(model.hasRootCA ? Color.green : Color.orange)
                    }
                }
            } header: {
                Text("inspector.certificate.header")
            } footer: {
                Text("inspector.certificate.footer")
            }

            Section {
                NavigationLink {
                    RuleSetsView(tunnel: TunnelManager())
                } label: {
                    Label("rules.title", systemImage: "slider.horizontal.3")
                }
            } header: {
                Text("rules.section.header")
            } footer: {
                Text("rules.section.footer")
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

                Button(role: .destructive) {
                    isConfirmingWipe = true
                } label: {
                    Label("inspector.wipe", systemImage: "trash.slash")
                }
            } header: {
                Text("inspector.capture.header")
            }

            Section {
                Picker("inspector.settings.bodyLimit", selection: Binding(
                    get: { model.settings.bodyCaptureLimit },
                    set: { value in Task { await model.setBodyCaptureLimit(value) } }
                )) {
                    ForEach(options(InspectorViewModel.bodyCaptureLimitOptions, current: model.settings.bodyCaptureLimit), id: \.self) { bytes in
                        Text(BodyContent.byteCount(bytes)).tag(bytes)
                    }
                }
                Picker("inspector.settings.cacheMax", selection: Binding(
                    get: { model.settings.cacheMaxBytes },
                    set: { value in Task { await model.setCacheMaxBytes(value) } }
                )) {
                    ForEach(options(InspectorViewModel.cacheMaxOptions, current: model.settings.cacheMaxBytes), id: \.self) { bytes in
                        Text(BodyContent.byteCount(bytes)).tag(bytes)
                    }
                }
                Picker("inspector.settings.retention", selection: Binding(
                    get: { model.settings.retentionDays },
                    set: { value in Task { await model.setRetentionDays(value) } }
                )) {
                    ForEach(options(InspectorViewModel.retentionDayOptions, current: model.settings.retentionDays), id: \.self) { days in
                        Text(days == 1
                             ? String(localized: "inspector.settings.retention.one")
                             : String(format: String(localized: "inspector.settings.retention.many"), days))
                            .tag(days)
                    }
                }
                LabeledContent("inspector.settings.cacheUsage") {
                    Text(BodyContent.byteCount(model.cacheUsageBytes))
                }
            } header: {
                Text("inspector.settings.header")
            } footer: {
                Text("inspector.settings.footer")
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
                Task {
                    await model.clearSessions()
                    await model.refreshCacheUsage()
                }
            }
            Button("common.cancel", role: .cancel) {}
        }
        .confirmationDialog("inspector.wipe.confirm", isPresented: $isConfirmingWipe, titleVisibility: .visible) {
            Button("inspector.wipe", role: .destructive) {
                Task { await model.wipeAll() }
            }
            Button("common.cancel", role: .cancel) {}
        }
        .onAppear {
            if !warningSeen {
                showWarning = true
            }
            model.refreshSessionCount()
            model.refreshRootCA()
            model.refreshAutoBypass()
        }
        .task {
            await model.refreshCacheUsage()
        }
    }

    /// The offered choices, plus the saved value when it is not one of them, so
    /// a hand-edited setting is shown as-is instead of silently replaced.
    private func options(_ values: [Int], current: Int) -> [Int] {
        values.contains(current) ? values : (values + [current]).sorted()
    }
}

#Preview {
    NavigationStack {
        InspectorHomeView()
    }
    .environmentObject(InspectorViewModel(tunnel: TunnelManager()))
}
