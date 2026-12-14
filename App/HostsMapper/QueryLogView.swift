import SwiftUI
import TestKitShared

/// The last 200 DNS queries, newest first, refreshed by the extension's Darwin
/// notification (and on appear / pull to refresh).
struct QueryLogView: View {
    @EnvironmentObject private var model: HostsMapperViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var isConfirmingClear = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            List {
                if model.queryLog.isEmpty {
                    Text("log.empty")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                } else {
                    ForEach(model.queryLog) { entry in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(entry.domain)
                                        .font(.callout.monospaced())
                                        .lineLimit(1)
                                    Text(entry.type)
                                        .font(.caption2.monospaced())
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                }
                                HStack(spacing: 8) {
                                    Text(Self.timeFormatter.string(from: entry.time))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    OutcomeBadge(outcome: entry.outcome)
                                    if let detail = entry.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("log.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) {
                        isConfirmingClear = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel(Text("log.clear"))
                }
            }
            .refreshable {
                model.refreshQueryLog()
            }
            .onAppear {
                model.refreshQueryLog()
            }
            .confirmationDialog("log.clear.confirm", isPresented: $isConfirmingClear, titleVisibility: .visible) {
                Button("log.clear", role: .destructive) {
                    Task { await model.clearLogs() }
                }
                Button("common.cancel", role: .cancel) {}
            }
        }
    }
}

private struct OutcomeBadge: View {
    let outcome: QueryLogOutcome

    var body: some View {
        Text(LocalizedStringKey(key))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private var key: String {
        switch outcome {
        case .mapped: return "log.outcome.mapped"
        case .forwarded: return "log.outcome.forwarded"
        case .dropped: return "log.outcome.dropped"
        case .failed: return "log.outcome.failed"
        }
    }

    private var color: Color {
        switch outcome {
        case .mapped: return .green
        case .forwarded: return .blue
        case .dropped: return .orange
        case .failed: return .red
        }
    }
}

#Preview {
    QueryLogView()
        .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
}
