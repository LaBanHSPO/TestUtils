import SwiftUI
import UIKit
import TestKitShared

/// One captured session: overview, headers, decoded bodies, timing. Bodies are
/// loaded lazily from their files; nothing is decoded until the section is
/// opened.
struct SessionDetailView: View {
    let session: CapturedSession

    private let databasePath: String
    private let bodyStore: BodyStore
    private let exporter: SessionExporter

    @State private var detail: CapturedSession?
    @State private var requestBody: Data?
    @State private var responseBody: Data?
    @State private var selectedTab: DetailTab = .overview
    @State private var showSensitive = false
    @State private var isLoading = true
    @State private var didLoadRequest = false
    @State private var didLoadResponse = false
    @State private var draftRule = Rule(name: "")
    @State private var isCreatingRule = false
    @State private var isTestingRules = false
    @State private var pendingExport: ExportAction?
    @State private var exported: ExportedFiles?
    @State private var exportError: String?
    @State private var isRepeating = false

    init(
        session: CapturedSession,
        databasePath: String = AppGroupStore().url(for: TestKitConstants.FileName.captureDatabase).path,
        bodyStore: BodyStore = BodyStore()
    ) {
        self.session = session
        self.databasePath = databasePath
        self.bodyStore = bodyStore
        self.exporter = SessionExporter(databasePath: databasePath, bodyStore: bodyStore)
    }

    private var current: CapturedSession { detail ?? session }

    var body: some View {
        List {
            if isLoading {
                ProgressView()
            }

            Section {
                Picker("session.detail.tab", selection: $selectedTab) {
                    ForEach(DetailTab.allCases) { tab in
                        Text(tab.titleKey).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
            }

            switch selectedTab {
            case .overview: overviewSection
            case .request: requestSection
            case .response: responseSection
            case .timing: timingSection
            }
        }
        .navigationTitle(current.method.isEmpty ? current.host : "\(current.method) \(current.host)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        showSensitive.toggle()
                    } label: {
                        Label(
                            showSensitive ? "session.sensitive.hide" : "session.sensitive.show",
                            systemImage: showSensitive ? "eye.slash" : "eye"
                        )
                    }
                    Button {
                        makeRuleFromRequest()
                    } label: {
                        Label("session.createRule", systemImage: "plus.square.on.square")
                    }
                    Button {
                        isTestingRules = true
                    } label: {
                        Label("session.testRules", systemImage: "checklist")
                    }
                    Button {
                        isRepeating = true
                    } label: {
                        Label("session.repeat", systemImage: "arrow.clockwise")
                    }
                    .disabled(!RepeatRequestViewModel.canRepeat(current))
                    Divider()
                    Button {
                        pendingExport = .curl
                    } label: {
                        Label("session.copyCurl", systemImage: "terminal")
                    }
                    Button {
                        UIPasteboard.general.string = displayedURL
                    } label: {
                        Label("session.copyURL", systemImage: "link")
                    }
                    Button {
                        if let body = responseBody ?? requestBody {
                            UIPasteboard.general.string = String(decoding: body, as: UTF8.self)
                        }
                    } label: {
                        Label("session.copyBody", systemImage: "doc.on.doc")
                    }
                    Button {
                        pendingExport = .har
                    } label: {
                        Label("session.exportHAR", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task {
            await load()
        }
        .sheet(isPresented: $isCreatingRule) {
            NavigationStack {
                RuleEditorView(rule: $draftRule) {
                    saveRule(draftRule)
                }
            }
        }
        .sheet(isPresented: $isTestingRules) {
            NavigationStack {
                RuleTestView(session: current, responseBody: responseBody ?? Data())
            }
        }
        .sheet(isPresented: $isRepeating) {
            NavigationStack {
                RepeatRequestView(model: RepeatRequestViewModel(session: current, bodyStore: bodyStore))
            }
        }
        .sensitiveExportPrompt($pendingExport) { action, includeSensitive in
            runExport(action, includeSensitive: includeSensitive)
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
        .task(id: selectedTab) {
            switch selectedTab {
            case .request:
                await loadBody(.request)
            case .response:
                await loadBody(.response)
            case .overview, .timing:
                break
            }
        }
    }

    // MARK: - Sections

    private var overviewSection: some View {
        Group {
            Section {
                LabeledContent("session.detail.url") {
                    Text(displayedURL)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                if current.status > 0 {
                    LabeledContent("session.detail.status") {
                        Text("\(current.status)")
                            .font(.callout.monospaced())
                    }
                }
                LabeledContent("session.detail.state") {
                    Text(LocalizedStringKey(stateKey))
                }
                LabeledContent("session.detail.duration") {
                    Text("\(current.durationMs) ms")
                }
                LabeledContent("session.detail.requestBytes") {
                    Text(BodyContent.byteCount(current.requestBytes))
                }
                LabeledContent("session.detail.responseBytes") {
                    Text(BodyContent.byteCount(current.responseBytes))
                }
            }

            if let error = current.error {
                Section("session.detail.error") {
                    Text(error)
                        .font(.callout.monospaced())
                        .foregroundStyle(.red)
                }
            }

            if let skipped = current.rewriteSkipped {
                Section("session.detail.rewriteSkipped") {
                    Text(skipped).font(.callout)
                }
            }
        }
    }

    private var requestSection: some View {
        Group {
            headersSection(titleKey: "session.detail.requestHeaders", headers: current.requestHeaders)
            bodySection(
                titleKey: "session.detail.requestBody",
                headers: current.requestHeaders,
                body: requestBody,
                exists: current.hasRequestBody,
                truncated: current.requestTruncated,
                capturedBytes: current.requestBodyCaptured
            )
        }
    }

    private var responseSection: some View {
        Group {
            headersSection(titleKey: "session.detail.responseHeaders", headers: current.responseHeaders)
            bodySection(
                titleKey: "session.detail.responseBody",
                headers: current.responseHeaders,
                body: responseBody,
                exists: current.hasResponseBody,
                truncated: current.responseTruncated,
                capturedBytes: current.responseBodyCaptured
            )
        }
    }

    private var timingSection: some View {
        Section("session.detail.timing") {
            LabeledContent("session.detail.timing.connect") {
                Text("\(current.timings.connectMs) ms")
            }
            LabeledContent("session.detail.timing.tls") {
                Text("\(current.timings.tlsMs) ms")
            }
            LabeledContent("session.detail.timing.ttfb") {
                Text("\(current.timings.ttfbMs) ms")
            }
            LabeledContent("session.detail.timing.total") {
                Text("\(current.timings.totalMs) ms")
            }
        }
    }

    private func headersSection(titleKey: String, headers: [CapturedHeader]) -> some View {
        Section(titleKey) {
            if headers.isEmpty {
                Text("session.detail.noHeaders")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                    HeaderRow(
                        header: header,
                        masked: !showSensitive && Masking.isSensitiveHeader(header.name)
                    )
                }
            }
        }
    }

    private func bodySection(
        titleKey: String,
        headers: [CapturedHeader],
        body: Data?,
        exists: Bool,
        truncated: Bool,
        capturedBytes: Int
    ) -> some View {
        Section(titleKey) {
            if !exists {
                Text("session.detail.noBody")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let body {
                BodyViewer(
                    data: body,
                    headers: headers,
                    truncated: truncated,
                    capturedBytes: capturedBytes,
                    showSensitive: showSensitive
                )
            } else {
                HStack {
                    ProgressView()
                    Text("session.detail.loadingBody")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var stateKey: String {
        switch current.state {
        case .decrypted: return "sessions.state.decrypted"
        case .bypassed: return "sessions.state.bypassed"
        case .tunnel: return "sessions.state.tunnel"
        case .failed: return "sessions.state.failed"
        }
    }

    // MARK: - Loading

    /// Loads the row plus headers. Bodies stay on disk until their tab opens.
    private func load() async {
        let id = session.id
        let path = databasePath
        let loaded = await Task.detached(priority: .userInitiated) { () -> CapturedSession? in
            let reader = SessionReader.openIfExists(path: path)
            return (try? reader?.fetchDetail(id: id)) ?? nil
        }.value
        detail = loaded
        isLoading = false
    }

    /// Token-like query parameters stay hidden until "Show sensitive".
    private var displayedURL: String {
        showSensitive ? current.urlString : Masking.maskQuery(in: current.urlString)
    }

    /// Runs off the main thread: bodies are read from disk for the export.
    private func runExport(_ action: ExportAction, includeSensitive: Bool) {
        let exporter = self.exporter
        let session = current
        Task {
            do {
                switch action {
                case .har:
                    exported = try await Task.detached(priority: .userInitiated) {
                        try exporter.exportHAR(sessionID: session.id, includeSensitive: includeSensitive)
                    }.value
                case .curl:
                    let result = try await Task.detached(priority: .userInitiated) {
                        try exporter.exportCurl(session: session, includeSensitive: includeSensitive)
                    }.value
                    switch result {
                    case .command(let command):
                        UIPasteboard.general.string = command
                    case .files(let files):
                        exported = files
                    }
                }
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func makeRuleFromRequest() {
        let path = current.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? current.path
        draftRule = Rule(
            name: "\(current.method) \(current.host)",
            match: RuleMatch(
                host: current.host,
                path: PathMatch(kind: .prefix, value: path.isEmpty ? "/" : path),
                method: current.method
            )
        )
        isCreatingRule = true
    }

    private func saveRule(_ rule: Rule) {
        let store = AppGroupStore()
        var document = store.loadRulesDocument()
        if document.sets.isEmpty {
            document = RulesDocument.defaultDocument()
        }
        let index = document.sets.firstIndex { $0.id == document.activeSetID } ?? 0
        document.sets[index].rules.append(rule)
        try? store.saveRulesDocument(document)
        Task {
            await TunnelManager().sendCommand(TestKitConstants.Command.reload)
        }
    }

    private func loadBody(_ kind: BodyKind) async {
        switch kind {
        case .request:
            guard !didLoadRequest else { return }
            didLoadRequest = true
            guard current.hasRequestBody else { return }
        case .response:
            guard !didLoadResponse else { return }
            didLoadResponse = true
            guard current.hasResponseBody else { return }
        }
        let id = session.id
        let store = bodyStore
        let data = await Task.detached(priority: .userInitiated) {
            store.read(sessionId: id, kind: kind)
        }.value
        switch kind {
        case .request: requestBody = data
        case .response: responseBody = data
        }
    }
}

enum ExportAction {
    case har, curl
}

enum DetailTab: String, CaseIterable, Identifiable {
    case overview, request, response, timing

    var id: String { rawValue }

    var titleKey: LocalizedStringKey {
        switch self {
        case .overview: return "session.detail.tab.overview"
        case .request: return "session.detail.tab.request"
        case .response: return "session.detail.tab.response"
        case .timing: return "session.detail.tab.timing"
        }
    }
}

private struct HeaderRow: View {
    let header: CapturedHeader
    let masked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(header.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(masked ? Masking.maskedValue(header.value) : header.value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
        .padding(.vertical, 1)
    }
}

private struct BodyViewer: View {
    let data: Data
    let headers: [CapturedHeader]
    let truncated: Bool
    let capturedBytes: Int
    let showSensitive: Bool

    @State private var mode: BodyMode = .pretty

    private var contentType: String? {
        headers.first { $0.name.lowercased() == "content-type" }?.value
    }

    private var contentEncoding: String? {
        headers.first { $0.name.lowercased() == "content-encoding" }?.value
    }

    private var presentation: BodyPresentation {
        BodyPresentation(data: data, contentType: contentType, contentEncoding: contentEncoding)
    }

    private var availableModes: [BodyMode] {
        var modes: [BodyMode] = []
        if presentation.jsonObject != nil { modes.append(.tree) }
        if presentation.jsonText != nil { modes.append(.pretty) }
        modes.append(.raw)
        modes.append(.hex)
        return modes
    }

    var body: some View {
        let presentation = self.presentation
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(BodyContent.byteCount(capturedBytes))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if presentation.wasDecoded {
                    Text("session.detail.decoded")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if availableModes.count > 1 {
                    Picker("session.detail.bodyMode", selection: $mode) {
                        ForEach(availableModes) { mode in
                            Text(mode.titleKey).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 220)
                }
            }

            if truncated {
                Label("session.detail.truncated", systemImage: "scissors")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if mode == .pretty, let image = presentation.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 240)
            }

            if let fields = presentation.formFields, !fields.isEmpty, mode != .hex {
                FormFieldsTable(fields: fields, showSensitive: showSensitive)
            }

            if mode == .tree, let object = presentation.jsonObject {
                JSONTreeView(value: object, showSensitive: showSensitive)
                    .frame(maxHeight: 420)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(displayText(presentation))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 420)
            }
        }
        .onAppear {
            mode = presentation.jsonObject == nil ? .raw : .tree
        }
    }

    private func displayText(_ presentation: BodyPresentation) -> String {
        switch mode {
        case .tree:
            return presentation.jsonText ?? presentation.text ?? presentation.hex
        case .pretty:
            if let json = presentation.jsonText {
                return showSensitive ? json : (presentation.maskedJSON ?? json)
            }
            return presentation.text ?? presentation.hex
        case .raw:
            return presentation.text ?? BodyContent.hexDump(data)
        case .hex:
            return presentation.hex
        }
    }
}

enum BodyMode: String, Identifiable {
    case tree, pretty, raw, hex
    var id: String { rawValue }
    var titleKey: LocalizedStringKey {
        switch self {
        case .tree: return "session.detail.bodyMode.tree"
        case .pretty: return "session.detail.bodyMode.pretty"
        case .raw: return "session.detail.bodyMode.raw"
        case .hex: return "session.detail.bodyMode.hex"
        }
    }
}

struct BodyPresentation {
    let decoded: Data
    let wasDecoded: Bool
    let text: String?
    let jsonText: String?
    let maskedJSON: String?
    let jsonObject: Any?
    let formFields: [(name: String, value: String)]?
    let image: UIImage?
    let hex: String

    init(data: Data, contentType: String?, contentEncoding: String?) {
        let result = BodyContent.decoded(data, contentEncoding: contentEncoding)
        self.decoded = result.data
        self.wasDecoded = result.decoded
        self.text = BodyContent.text(result.data)
        self.jsonText = BodyContent.prettyJSON(result.data)
        if let masked = Masking.maskJSON(result.data) {
            self.maskedJSON = BodyContent.prettyJSON(masked)
        } else {
            self.maskedJSON = nil
        }
        self.jsonObject = try? JSONSerialization.jsonObject(
            with: result.data,
            options: [.fragmentsAllowed]
        )
        self.formFields = BodyContent.formFields(result.data, contentType: contentType)
        if BodyContent.isImage(contentType) {
            self.image = UIImage(data: result.data)
        } else {
            self.image = nil
        }
        self.hex = BodyContent.hexDump(result.data)
    }
}


private struct FormFieldsTable: View {
    let fields: [(name: String, value: String)]
    let showSensitive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("session.detail.formFields")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)
            ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                HStack(alignment: .top, spacing: 8) {
                    Text(field.name)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(width: 110, alignment: .leading)
                    Text(value(field))
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
                Divider()
            }
        }
    }

    private func value(_ field: (name: String, value: String)) -> String {
        if !showSensitive && Masking.isSensitiveParameterName(field.name) {
            return Masking.maskedPlaceholder
        }
        return field.value
    }
}

private struct JSONTreeView: View {
    let value: Any
    let showSensitive: Bool
    private let depth: Int

    init(value: Any, showSensitive: Bool, depth: Int = 0) {
        self.value = value
        self.showSensitive = showSensitive
        self.depth = depth
    }

    var body: some View {
        ScrollView {
            node(value, key: nil)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func node(_ value: Any, key: String?) -> AnyView {
        if let dictionary = value as? [String: Any] {
            return AnyView(DisclosureGroup {
                ForEach(dictionary.keys.sorted(), id: \.self) { childKey in
                    if let child = dictionary[childKey] {
                        node(child, key: childKey)
                            .padding(.leading, 10)
                    }
                }
            } label: {
                label(key: key, summary: "{\(dictionary.count)}")
            })
        }
        if let array = value as? [Any] {
            return AnyView(DisclosureGroup {
                ForEach(Array(array.enumerated()), id: \.offset) { index, child in
                    node(child, key: "[\(index)]")
                        .padding(.leading, 10)
                }
            } label: {
                label(key: key, summary: "[\(array.count)]")
            })
        }
        return AnyView(
            HStack(alignment: .top, spacing: 6) {
                if let key {
                    Text(key + ":")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Text(scalar(value, key: key))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
        )
    }

    private func label(key: String?, summary: String) -> some View {
        HStack(spacing: 6) {
            if let key {
                Text(key + ":")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Text(summary)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.blue)
        }
    }

    private func scalar(_ value: Any, key: String?) -> String {
        if let key, !showSensitive, Masking.isSensitiveJSONKey(key) {
            return Masking.maskedPlaceholder
        }
        if let string = value as? String { return "\"\(string)\"" }
        if let number = value as? NSNumber { return number.stringValue }
        if value is NSNull { return "null" }
        return String(describing: value)
    }
}


private struct RuleTestView: View {
    let session: CapturedSession
    let responseBody: Data
    @Environment(\.dismiss) private var dismiss

    private var rules: [Rule] {
        AppGroupStore().loadRulesDocument().activeSet?.rules ?? []
    }

    private var context: RuleContext {
        let path = session.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? session.path
        return RuleContext(
            scheme: session.scheme,
            host: session.host,
            port: session.port,
            path: path,
            method: session.method,
            headers: session.requestHeaders
        )
    }

    private var result: ResponseRewriteResult {
        RuleEngine.applyResponse(
            rules: rules,
            context: context,
            status: session.status,
            headers: session.responseHeaders,
            body: responseBody,
            bodyLimit: TestKitConstants.bodyCaptureLimitBytes
        )
    }

    var body: some View {
        List {
            Section("session.testRules.result") {
                LabeledContent("session.detail.status") {
                    Text("\(session.status) → \(result.status)")
                }
                LabeledContent("session.detail.responseHeaders") {
                    Text("\(session.responseHeaders.count) → \(result.headers.count)")
                }
                LabeledContent("session.detail.responseBody") {
                    Text("\(responseBody.count) → \(result.body.count)")
                }
                if result.hasRewrite {
                    Label("session.testRules.changed", systemImage: "checkmark.circle")
                        .foregroundStyle(.green)
                } else {
                    Label("session.testRules.unchanged", systemImage: "minus.circle")
                        .foregroundStyle(.secondary)
                }
            }
            Section("session.testRules.before") {
                Text(String(decoding: responseBody, as: UTF8.self))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            Section("session.testRules.after") {
                Text(String(decoding: result.body, as: UTF8.self))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        .navigationTitle("session.testRules")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("common.done") { dismiss() }
            }
        }
    }
}
