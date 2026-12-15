import SwiftUI

/// Persistent strip shown on every screen while the tunnel is decrypting: the
/// tunnel runs, the inspect list is non-empty, and the root CA exists.
struct MITMActiveBanner: View {
    @EnvironmentObject private var inspector: InspectorViewModel

    var body: some View {
        Group {
            if inspector.isMITMActive {
                HStack(spacing: 8) {
                    Image(systemName: "lock.open.display")
                        .font(.caption)
                    Text("mitm.banner.active")
                        .font(.caption.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.orange.opacity(0.14))
                .overlay(alignment: .bottom) {
                    Divider()
                }
            }
        }
        .onAppear { inspector.refreshRootCA() }
    }
}
