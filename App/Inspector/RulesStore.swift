import Foundation
import TestKitShared

/// App-side access to `rule-sets.json`. Saves first, then asks the extension to
/// reload so the running proxy picks up the new rules.
@MainActor
final class RulesStore: ObservableObject {
    @Published var document: RulesDocument
    private let store: AppGroupStore
    private let tunnel: TunnelControlling

    init(store: AppGroupStore = AppGroupStore(), tunnel: TunnelControlling) {
        self.store = store
        self.tunnel = tunnel
        self.document = store.loadRulesDocument()
        if document.sets.isEmpty {
            document = RulesDocument.defaultDocument()
        }
    }

    var activeSetIndex: Int {
        if let id = document.activeSetID,
           let index = document.sets.firstIndex(where: { $0.id == id }) {
            return index
        }
        return 0
    }

    func addSet() async {
        let set = RuleSet(name: String(localized: "rules.set.defaultName"))
        document.sets.append(set)
        await save()
    }

    func deleteSet(at index: Int) async {
        guard document.sets.indices.contains(index), document.sets.count > 1 else { return }
        document.sets.remove(at: index)
        if document.activeSetID == nil || !document.sets.contains(where: { $0.id == document.activeSetID }) {
            document.activeSetID = document.sets.first?.id
        }
        await save()
    }

    func makeActive(setID: UUID) async {
        document.activeSetID = setID
        await save()
    }

    func addRule(_ rule: Rule) async {
        guard !document.sets.isEmpty else { return }
        let index = activeSetIndex
        document.sets[index].rules.append(rule)
        await save()
    }

    func save() async {
        do {
            try store.saveRulesDocument(document)
        } catch {
            return
        }
        await tunnel.sendCommand(TestKitConstants.Command.reload)
    }
}
