import SwiftUI
import TestKitShared

/// Basic rule builder: match fields plus ordered request/response actions.
struct RuleEditorView: View {
    @Binding var rule: Rule
    var onSave: () -> Void

    @Environment(\.dismiss) private var dismiss

    /// Localization keys from `RuleValidator`; Save stays disabled while any
    /// remain. Values are never clamped or rewritten behind the user's back.
    private var validationErrors: [String] {
        RuleValidator.errors(for: rule)
    }

    private var canSave: Bool {
        !rule.name.trimmingCharacters(in: .whitespaces).isEmpty && validationErrors.isEmpty
    }

    var body: some View {
        Form {
            if !validationErrors.isEmpty {
                Section {
                    ForEach(validationErrors, id: \.self) { key in
                        Label {
                            Text(LocalizedStringKey(key))
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                        }
                        .font(.callout)
                        .foregroundStyle(.red)
                    }
                }
            }

            Section("rule.section.general") {
                TextField("rule.name", text: $rule.name)
                Toggle("rule.enabled", isOn: $rule.enabled)
            }

            Section("rule.section.match") {
                TextField("rule.match.host", text: binding(\.host))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                HStack {
                    Picker("rule.match.pathKind", selection: pathKindBinding) {
                        ForEach(PathMatch.Kind.allCases, id: \.self) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .pickerStyle(.menu)
                    TextField("rule.match.path", text: pathValueBinding)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                TextField("rule.match.method", text: binding(\.method))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                TextField("rule.match.queryName", text: binding(\.queryName))
                TextField("rule.match.queryValue", text: binding(\.queryValue))
                TextField("rule.match.headerName", text: binding(\.headerName))
                TextField("rule.match.headerValueContains", text: binding(\.headerValueContains))
                TextField("rule.match.bodyContains", text: binding(\.bodyContains))
            }

            actionsSection(
                title: "rule.section.requestActions",
                actions: $rule.requestActions,
                isRequest: true
            )
            actionsSection(
                title: "rule.section.responseActions",
                actions: $rule.responseActions,
                isRequest: false
            )
        }
        .navigationTitle("rule.title")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("common.save") {
                    onSave()
                    dismiss()
                }
                .disabled(!canSave)
            }
        }
    }

    private func actionsSection(
        title: LocalizedStringKey,
        actions: Binding<[RuleAction]>,
        isRequest: Bool
    ) -> some View {
        Section(title) {
            ForEach(actions.wrappedValue.indices, id: \.self) { index in
                RuleActionRow(action: actions[index], isRequest: isRequest)
            }
            .onDelete { offsets in
                actions.wrappedValue.remove(atOffsets: offsets)
            }

            Menu {
                ForEach(RuleAction.Kind.allCases, id: \.self) { kind in
                    if isRequest || ![.mapLocal, .mapRemote].contains(kind) {
                        Button(kind.displayName) {
                            actions.wrappedValue.append(defaultAction(kind, isRequest: isRequest))
                        }
                    }
                }
            } label: {
                Label("rule.action.add", systemImage: "plus")
            }
        }
    }

    private func defaultAction(_ kind: RuleAction.Kind, isRequest: Bool) -> RuleAction {
        switch kind {
        case .addHeader: return .addHeader("X-TestKit", "1")
        case .replaceHeader: return .replaceHeader("Content-Type", "application/json")
        case .removeHeader: return .removeHeader("X-Remove-Me")
        case .replaceBody: return .replaceBody("{}")
        case .setStatus: return .setStatus(200)
        case .mapLocal: return .mapLocal(file: "fixture.json")
        case .mapRemote: return .mapRemote()
        case .delay: return .delay(ms: 500)
        case .block: return .block(status: 403, dropConnection: false)
        }
    }

    private func binding(_ keyPath: WritableKeyPath<RuleMatch, String?>) -> Binding<String> {
        Binding(
            get: { rule.match[keyPath: keyPath] ?? "" },
            set: { rule.match[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }

    private var pathKindBinding: Binding<PathMatch.Kind> {
        Binding(
            get: { rule.match.path?.kind ?? .prefix },
            set: { kind in
                var path = rule.match.path ?? PathMatch()
                path.kind = kind
                rule.match.path = path
            }
        )
    }

    private var pathValueBinding: Binding<String> {
        Binding(
            get: { rule.match.path?.value ?? "" },
            set: { value in
                var path = rule.match.path ?? PathMatch()
                path.value = value
                rule.match.path = value.isEmpty ? nil : path
            }
        )
    }
}

private struct RuleActionRow: View {
    @Binding var action: RuleAction
    let isRequest: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(action.kind.displayName).font(.caption.weight(.semibold))
            switch action.kind {
            case .addHeader, .replaceHeader:
                TextField("rule.action.headerName", text: binding(\.headerName))
                TextField("rule.action.headerValue", text: binding(\.headerValue))
            case .removeHeader:
                TextField("rule.action.headerName", text: binding(\.headerName))
            case .replaceBody:
                Picker("rule.action.bodyKind", selection: bodyEditBinding) {
                    ForEach(RuleAction.BodyEdit.allCases, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }
                switch action.bodyEdit ?? .full {
                case .full:
                    TextField("rule.action.bodyValue", text: binding(\.bodyValue), axis: .vertical)
                case .regex:
                    TextField("rule.action.find", text: binding(\.find))
                    TextField("rule.action.replacement", text: binding(\.replacement))
                case .jsonSet:
                    TextField("rule.action.jsonPath", text: binding(\.jsonPath))
                    TextField("rule.action.jsonValue", text: binding(\.jsonValue))
                case .jsonDelete:
                    TextField("rule.action.jsonPath", text: binding(\.jsonPath))
                }
            case .setStatus:
                TextField("rule.action.status", value: statusBinding, format: .number)
                    .keyboardType(.numberPad)
            case .mapLocal:
                TextField("rule.action.file", text: binding(\.mapLocalFile))
                TextField("rule.action.status", value: mapLocalStatusBinding, format: .number)
                    .keyboardType(.numberPad)
            case .mapRemote:
                TextField("rule.action.scheme", text: binding(\.mapRemoteScheme))
                TextField("rule.action.host", text: binding(\.mapRemoteHost))
                TextField("rule.action.port", value: mapRemotePortBinding, format: .number)
                    .keyboardType(.numberPad)
                TextField("rule.action.path", text: binding(\.mapRemotePath))
            case .delay:
                TextField("rule.action.delayMs", value: delayBinding, format: .number)
                    .keyboardType(.numberPad)
            case .block:
                TextField("rule.action.status", value: blockStatusBinding, format: .number)
                    .keyboardType(.numberPad)
                Toggle("rule.action.dropConnection", isOn: dropBinding)
            }
        }
        .padding(.vertical, 2)
    }

    private func binding(_ keyPath: WritableKeyPath<RuleAction, String?>) -> Binding<String> {
        Binding(
            get: { action[keyPath: keyPath] ?? "" },
            set: { action[keyPath: keyPath] = $0.isEmpty ? nil : $0 }
        )
    }

    private var bodyEditBinding: Binding<RuleAction.BodyEdit> {
        Binding(
            get: { action.bodyEdit ?? .full },
            set: { action.bodyEdit = $0 }
        )
    }

    private var statusBinding: Binding<Int> {
        Binding(get: { action.status ?? 200 }, set: { action.status = $0 })
    }
    private var mapLocalStatusBinding: Binding<Int> {
        Binding(get: { action.mapLocalStatus ?? 200 }, set: { action.mapLocalStatus = $0 })
    }
    private var mapRemotePortBinding: Binding<Int> {
        Binding(get: { action.mapRemotePort ?? 443 }, set: { action.mapRemotePort = $0 })
    }
    private var delayBinding: Binding<Int> {
        Binding(get: { action.delayMs ?? 0 }, set: { action.delayMs = $0 })
    }
    private var blockStatusBinding: Binding<Int> {
        Binding(get: { action.status ?? 403 }, set: { action.status = $0 })
    }
    private var dropBinding: Binding<Bool> {
        Binding(get: { action.dropConnection ?? false }, set: { action.dropConnection = $0 })
    }
}

extension RuleAction.Kind {
    var displayName: LocalizedStringKey {
        switch self {
        case .addHeader: return "rule.kind.addHeader"
        case .replaceHeader: return "rule.kind.replaceHeader"
        case .removeHeader: return "rule.kind.removeHeader"
        case .replaceBody: return "rule.kind.replaceBody"
        case .setStatus: return "rule.kind.setStatus"
        case .mapLocal: return "rule.kind.mapLocal"
        case .mapRemote: return "rule.kind.mapRemote"
        case .delay: return "rule.kind.delay"
        case .block: return "rule.kind.block"
        }
    }
}
