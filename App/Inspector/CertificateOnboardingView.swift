import SwiftUI
import TestKitShared

/// Root CA onboarding: create/export the certificate, install it through
/// Safari or the Files app, then trust it in Certificate Trust Settings.
struct CertificateOnboardingView: View {
    @AppStorage("certificate.trusted") private var trusted = false

    @State private var authority: CertificateAuthority?
    @State private var certificateURL: URL?
    @State private var loadError: String?
    @State private var isChecking = false
    @State private var server: LocalCertificateServer?
    @State private var serverMessage: String?
    @State private var isLoading = true

    private let appGroup: AppGroupStore

    init(appGroup: AppGroupStore = AppGroupStore()) {
        self.appGroup = appGroup
    }

    var body: some View {
        List {
            if isLoading {
                HStack {
                    ProgressView()
                    Text("certificate.loading")
                        .foregroundStyle(.secondary)
                }
            } else if let loadError {
                Section {
                    Text(loadError)
                        .foregroundStyle(.red)
                        .font(.callout)
                }
            } else if authority != nil {
                statusSection
                exportSection
                stepsSection
                trustSection
            }

            Section {
                Text("certificate.privacy")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("certificate.title")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onDisappear { stopServer() }
    }

    // MARK: - Sections

    private var statusSection: some View {
        Section("certificate.status.header") {
            HStack {
                Image(systemName: trusted ? "checkmark.seal.fill" : "seal")
                    .foregroundStyle(trusted ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(trusted ? "certificate.status.trusted" : "certificate.status.untrusted")
                        .font(.body.weight(.medium))
                    if let authority {
                        Text(authority.rootCertificateCommonName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var exportSection: some View {
        Section {
            if let certificateURL {
                ShareLink(item: certificateURL) {
                    Label("certificate.export.share", systemImage: "square.and.arrow.up")
                }
            }

            if let server, server.isRunning {
                VStack(alignment: .leading, spacing: 6) {
                    Label("certificate.export.safari.running", systemImage: "safari")
                    Text(server.urlString)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                    Text("certificate.export.safari.hint")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("certificate.export.safari.stop", role: .destructive) {
                        stopServer()
                    }
                }
            } else {
                Button {
                    startServer()
                } label: {
                    Label("certificate.export.safari", systemImage: "safari")
                }
            }

            if let serverMessage {
                Text(serverMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("certificate.export.header")
        } footer: {
            Text("certificate.export.footer")
        }
    }

    private var stepsSection: some View {
        Section("certificate.steps.header") {
            numberedStep(1, "certificate.steps.install")
            numberedStep(2, "certificate.steps.profile")
            numberedStep(3, "certificate.steps.trust")
            numberedStep(4, "certificate.steps.verify")
        }
    }

    private var trustSection: some View {
        Section {
            Button {
                checkTrust()
            } label: {
                HStack {
                    Label("certificate.check", systemImage: "checkmark.shield")
                    if isChecking {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(isChecking)
        } footer: {
            Text("certificate.check.footer")
        }
    }

    private func numberedStep(_ number: Int, _ key: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .frame(width: 22, height: 22)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            Text(key)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Actions

    private func load() async {
        let store = appGroup
        let result = await Task.detached(priority: .userInitiated) { () -> Result<CertificateAuthority, Error> in
            do {
                let authority = try CertificateAuthority.loadOrCreate(
                    store: KeychainCAPrivateKeyStore(),
                    appGroup: store
                )
                return .success(authority)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let authority):
            self.authority = authority
            let url = appGroup.url(for: TestKitConstants.FileName.rootCertificate)
            self.certificateURL = FileManager.default.fileExists(atPath: url.path) ? url : nil
        case .failure(let error):
            self.loadError = error.localizedDescription
        }
        isLoading = false
    }

    private func startServer() {
        guard let certificateURL, let data = try? Data(contentsOf: certificateURL) else { return }
        let server = LocalCertificateServer(certificate: data)
        server.onServed = {
            serverMessage = String(localized: "certificate.export.safari.served")
            self.server = nil
        }
        do {
            try server.start()
            self.server = server
            serverMessage = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func stopServer() {
        server?.stop()
        server = nil
    }

    private func checkTrust() {
        guard let authority else { return }
        isChecking = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                CertificateTrustChecker.isRootTrusted(authority: authority)
            }.value
            trusted = result
            isChecking = false
        }
    }
}

#Preview {
    NavigationStack {
        CertificateOnboardingView()
    }
}
