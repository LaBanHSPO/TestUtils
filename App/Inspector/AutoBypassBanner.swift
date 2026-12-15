import SwiftUI

/// One-time notice that the extension stopped decrypting a host after repeated
/// TLS handshake failures (likely SSL pinning). Each host is announced once;
/// the full list lives in Traffic Inspector.
struct AutoBypassBanner: View {
    @EnvironmentObject private var inspector: InspectorViewModel

    var body: some View {
        if let host = inspector.autoBypassBannerHost {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.caption)
                Text(String(format: String(localized: "autoBypass.banner"), host))
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button {
                    inspector.autoBypassBannerHost = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("common.dismiss"))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.yellow.opacity(0.25))
            .overlay(alignment: .bottom) {
                Divider()
            }
            .accessibilityElement(children: .combine)
        }
    }
}
