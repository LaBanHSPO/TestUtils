import SwiftUI

/// In-app help: every known limitation of module 1 plus the FORMERR choice for
/// multiple questions, in plain words. Also mirrored in README.md.
struct HelpView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("help.intro")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    section(titleKey: "help.section.howTo", bodyKeys: [
                        "help.howTo.step1",
                        "help.howTo.step2",
                        "help.howTo.step3",
                        "help.howTo.step4"
                    ])

                    section(titleKey: "help.section.limitations", bodyKeys: [
                        "help.limit.vpnConflict",
                        "help.limit.dnsCache",
                        "help.limit.notCovered",
                        "help.limit.simulator"
                    ])

                    section(titleKey: "help.section.multiquestion", bodyKeys: [
                        "help.multiquestion.body"
                    ])

                    section(titleKey: "help.section.inspector", bodyKeys: [
                        "help.inspector.setup",
                        "help.inspector.limits",
                        "help.inspector.pinning",
                        "help.inspector.masking",
                        "help.inspector.ruleOrder",
                        "help.inspector.mapRemote",
                        "help.inspector.websocket",
                        "help.inspector.breakpoints"
                    ])

                    section(titleKey: "help.section.privacy", bodyKeys: [
                        "help.privacy.body"
                    ])
                }
                .padding()
            }
            .navigationTitle("help.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.done") { dismiss() }
                }
            }
        }
    }

    private func section(titleKey: LocalizedStringKey, bodyKeys: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(titleKey)
                .font(.headline)
            ForEach(bodyKeys, id: \.self) { key in
                Text(LocalizedStringKey(key))
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#Preview {
    HelpView()
}
