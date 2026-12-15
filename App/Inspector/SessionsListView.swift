import SwiftUI
import TestKitShared

/// The captured sessions list. Filters run as SQL, rows load lazily (100 at a
/// time) and refresh on the extension's Darwin notification.
struct SessionsListView: View {
    @ObservedObject var store: SessionsStore
    @State private var query = SessionQuery()
    @State private var isConfirmingClear = false
    @State private var pendingExport: ExportAction?
    @State private var exported: ExportedFiles?
    @State private var exportTask: Task<Void, Never>?
    @State private var exportError: String?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        List {
            if store.sessions.isEmpty {
                if store.isLoading {
                    ProgressView()
                } else {
                    Text("sessions.empty")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(store.sessions) { session in
                    NavigationLink {
                        SessionDetailView(session: session)
                    } label: {
                        SessionRow(session: session, timeFormatter: Self.timeFormatter)
                    }
                    .task {
                        await store.loadMoreIfNeeded(current: session, filters: query)
                    }
                }

                if store.hasMore {
                    HStack {
                        Spacer()
                        ProgressView()
                        Text("sessions.loadMore")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("sessions.title")
        .searchable(text: $query.text, prompt: Text("sessions.search"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                filterMenu
            }
            ToolbarItem(placement: .secondaryAction) {
                Button {
                    pendingExport = .har
                } label: {
                    Label("sessions.exportHARAll", systemImage: "square.and.arrow.up")
                }
                .disabled(store.sessions.isEmpty || exportTask != nil)
            }
        }
        .overlay {
            if exportTask != nil {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("sessions.exporting")
                        .font(.callout)
                    Button("common.cancel", role: .cancel) {
                        exportTask?.cancel()
                    }
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sensitiveExportPrompt($pendingExport) { _, includeSensitive in
            exportAll(includeSensitive: includeSensitive)
        }
        .exportShareSheet($exported)
        .alert(
            "export.error.title",
            isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )
        ) {
            Button("common.ok", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
        .refreshable {
            await store.reload(filters: query)
        }
        .task {
            await store.reload(filters: query)
        }
        .onChange(of: query) { _ in
            Task { await store.reload(filters: query) }
        }
    }

    /// Exports every session matching the current filters (not only the
    /// loaded page). Sessions are paged from disk and streamed into the file.
    private func exportAll(includeSensitive: Bool) {
        let filters = query
        exportTask = Task {
            let work = Task.detached(priority: .userInitiated) {
                try SessionExporter().exportHAR(filters: filters, includeSensitive: includeSensitive)
            }
            do {
                let files = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                exported = files
            } catch is CancellationError {
                // The user cancelled; the exporter already removed its files.
            } catch {
                exportError = error.localizedDescription
            }
            exportTask = nil
        }
    }

    private var filterMenu: some View {
        Menu {
            Section("sessions.filter.status") {
                statusOption("sessions.filter.all", .none)
                statusOption("sessions.filter.success", .success)
                statusOption("sessions.filter.redirect", .redirect)
                statusOption("sessions.filter.clientError", .clientError)
                statusOption("sessions.filter.serverError", .serverError)
            }
            Section("sessions.filter.method") {
                methodOption("sessions.filter.all", "")
                ForEach(["GET", "POST", "PUT", "PATCH", "DELETE"], id: \.self) { method in
                    methodOption(verbatim: method, method)
                }
            }
            Toggle(isOn: $query.hasRewriteOnly) {
                Text("sessions.filter.rewritten")
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
        }
        .accessibilityLabel(Text("sessions.filter"))
    }

    private func statusOption(_ key: LocalizedStringKey, _ value: SessionQuery.StatusClass) -> some View {
        Button {
            query.statusClass = value
        } label: {
            if query.statusClass == value {
                Label(key, systemImage: "checkmark")
            } else {
                Text(key)
            }
        }
    }

    private func methodOption(_ key: LocalizedStringKey, _ value: String) -> some View {
        Button {
            query.method = value
        } label: {
            if query.method == value {
                Label(key, systemImage: "checkmark")
            } else {
                Text(key)
            }
        }
    }

    private func methodOption(verbatim value: String, _ method: String) -> some View {
        Button {
            query.method = value
        } label: {
            if query.method == value {
                Label(value, systemImage: "checkmark")
            } else {
                Text(value)
            }
        }
    }
}

private struct SessionRow: View {
    let session: CapturedSession
    let timeFormatter: DateFormatter

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(session.method)
                    .font(.caption.weight(.bold).monospaced())
                    .foregroundStyle(methodColor)
                Text(session.host + Masking.maskQuery(in: session.path))
                    .font(.callout.monospaced())
                    .lineLimit(1)
                Spacer()
                if session.status > 0 {
                    Text("\(session.status)")
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(statusColor)
                }
            }
            HStack(spacing: 8) {
                Text(timeFormatter.string(from: session.startedAt))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                StateBadge(state: session.state)
                Text(String(format: String(localized: "sessions.duration"), session.durationMs))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(byteCount(session.responseBytes))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if session.hasRewrite {
                    Image(systemName: "wand.and.stars")
                        .font(.caption2)
                        .foregroundStyle(.purple)
                }
                Spacer()
            }
        }
        .padding(.vertical, 2)
    }

    private var methodColor: Color {
        switch session.method {
        case "GET": return .blue
        case "POST": return .green
        case "PUT", "PATCH": return .orange
        case "DELETE": return .red
        default: return .secondary
        }
    }

    private var statusColor: Color {
        switch session.status {
        case 200..<300: return .green
        case 300..<400: return .blue
        case 400..<500: return .orange
        case 500..<600: return .red
        default: return .secondary
        }
    }

    private func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
}

private struct StateBadge: View {
    let state: SessionState

    var body: some View {
        Text(LocalizedStringKey(key))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var key: String {
        switch state {
        case .decrypted: return "sessions.state.decrypted"
        case .bypassed: return "sessions.state.bypassed"
        case .tunnel: return "sessions.state.tunnel"
        case .failed: return "sessions.state.failed"
        }
    }

    private var color: Color {
        switch state {
        case .decrypted: return .green
        case .bypassed: return .orange
        case .tunnel: return .blue
        case .failed: return .red
        }
    }
}
