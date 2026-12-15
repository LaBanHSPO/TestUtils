import SwiftUI
import TestKitShared

/// List of rule sets and their ordered rules. Rules are edited with
/// `RuleEditorView`; saving writes JSON and asks the extension to reload.
struct RuleSetsView: View {
    @EnvironmentObject private var model: InspectorViewModel
    @StateObject private var store: RulesStore
    @State private var editingSetIndex: Int?
    @State private var editingRuleIndex: Int?
    @State private var draftRule = Rule(name: "")
    @State private var isEditingRule = false

    init(tunnel: TunnelControlling) {
        _store = StateObject(wrappedValue: RulesStore(tunnel: tunnel))
    }

    var body: some View {
        List {
            Section("rules.sets.header") {
                ForEach(store.document.sets.indices, id: \.self) { index in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.document.sets[index].name)
                            Text("\(store.document.sets[index].rules.count) " + String(localized: "rules.rules.count"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if store.document.sets[index].id == store.document.activeSet?.id {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else {
                            Button("rules.set.activate") {
                                Task { await store.makeActive(setID: store.document.sets[index].id) }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Task { await store.deleteSet(at: index) }
                        } label: {
                            Label("common.delete", systemImage: "trash")
                        }
                    }
                }
                Button {
                    Task { await store.addSet() }
                } label: {
                    Label("rules.set.add", systemImage: "plus")
                }
            }

            if let index = store.document.sets.indices.first(where: { store.document.sets[$0].id == store.document.activeSet?.id }) {
                Section("rules.rules.header") {
                    if store.document.sets[index].rules.isEmpty {
                        Text("rules.empty")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.document.sets[index].rules.indices, id: \.self) { ruleIndex in
                        Button {
                            draftRule = store.document.sets[index].rules[ruleIndex]
                            editingSetIndex = index
                            editingRuleIndex = ruleIndex
                            isEditingRule = true
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(store.document.sets[index].rules[ruleIndex].name)
                                    Text(summary(store.document.sets[index].rules[ruleIndex]))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) {
                                store.document.sets[index].rules.remove(at: ruleIndex)
                                Task { await store.save() }
                            } label: {
                                Label("common.delete", systemImage: "trash")
                            }
                        }
                    }
                    Button {
                        draftRule = Rule(name: String(localized: "rule.defaultName"))
                        editingSetIndex = index
                        editingRuleIndex = nil
                        isEditingRule = true
                    } label: {
                        Label("rule.add", systemImage: "plus")
                    }
                }
            }
        }
        .navigationTitle("rules.title")
        .sheet(isPresented: $isEditingRule) {
            NavigationStack {
                RuleEditorView(rule: $draftRule) {
                    save(draft: draftRule)
                }
            }
        }
    }

    private func save(draft: Rule) {
        guard let setIndex = editingSetIndex,
              store.document.sets.indices.contains(setIndex)
        else { return }
        if let ruleIndex = editingRuleIndex,
           store.document.sets[setIndex].rules.indices.contains(ruleIndex) {
            store.document.sets[setIndex].rules[ruleIndex] = draft
        } else {
            store.document.sets[setIndex].rules.append(draft)
        }
        Task { await store.save() }
    }

    private func summary(_ rule: Rule) -> String {
        var parts: [String] = []
        if let host = rule.match.host, !host.isEmpty { parts.append(host) }
        if let path = rule.match.path, !path.value.isEmpty { parts.append(path.value) }
        if let method = rule.match.method, !method.isEmpty { parts.append(method) }
        return parts.isEmpty ? String(localized: "rules.match.any") : parts.joined(separator: " · ")
    }
}
