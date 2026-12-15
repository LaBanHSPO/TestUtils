import SwiftUI
import TestKitShared

/// Edit and resend a captured request, then show what came back.
struct RepeatRequestView: View {
    @StateObject private var model: RepeatRequestViewModel
    @State private var showSensitive = false
    @Environment(\.dismiss) private var dismiss

    init(model: @autoclosure @escaping () -> RepeatRequestViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        Form {
            Section("repeat.section.request") {
                TextField("repeat.method", text: $model.method)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                TextField("repeat.url", text: $model.url, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.callout.monospaced())
            }

            Section {
                ForEach($model.headers) { $header in
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("repeat.header.name", text: $header.name)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced().weight(.semibold))
                        TextField("repeat.header.value", text: $header.value, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout.monospaced())
                    }
                }
                .onDelete { model.removeHeaders(at: $0) }
                Button {
                    model.addHeader()
                } label: {
                    Label("repeat.header.add", systemImage: "plus")
                }
            } header: {
                Text("repeat.section.headers")
            }

            Section("repeat.section.body") {
                bodyEditor
            }

            if let error = model.errorMessage {
                Section {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            }

            if let response = model.response {
                responseSections(response)
            }
        }
        .navigationTitle("repeat.title")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("common.done") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                if model.isSending {
                    ProgressView()
                } else {
                    Button("repeat.send") {
                        Task { await model.send() }
                    }
                    .disabled(!model.canSend)
                }
            }
        }
        .task {
            await model.loadBody()
        }
    }

    @ViewBuilder
    private var bodyEditor: some View {
        switch model.bodyState {
        case .none, .text:
            TextField("repeat.body.placeholder", text: $model.bodyText, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.caption.monospaced())
                .lineLimit(4...16)
        case .loading:
            ProgressView()
        case .binary(let data):
            Label(
                String(format: String(localized: "repeat.body.binary"), BodyContent.byteCount(data.count)),
                systemImage: "doc.zipper"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        case .truncated:
            Label("repeat.body.truncated", systemImage: "scissors")
                .font(.callout)
                .foregroundStyle(.orange)
        case .missing:
            Label("repeat.body.missing", systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private func responseSections(_ response: RepeatResponse) -> some View {
        Section("repeat.section.response") {
            LabeledContent("session.detail.status") {
                Text("\(response.status)").font(.callout.monospaced())
            }
            LabeledContent("session.detail.duration") {
                Text("\(response.durationMs) ms")
            }
            Toggle("session.sensitive.show", isOn: $showSensitive)
        }
        Section("session.detail.responseHeaders") {
            ForEach(Array(response.headers.enumerated()), id: \.offset) { _, header in
                VStack(alignment: .leading, spacing: 2) {
                    Text(header.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(showSensitive ? header.value : Masking.maskedHeader(header).value)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
        Section("session.detail.responseBody") {
            if response.truncated {
                Label("repeat.response.truncated", systemImage: "scissors")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            ScrollView(.horizontal) {
                Text(responseText(response))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 420)
        }
    }

    private func responseText(_ response: RepeatResponse) -> String {
        guard !response.body.isEmpty else { return String(localized: "session.detail.noBody") }
        if let json = BodyContent.prettyJSON(response.body) {
            guard !showSensitive, let masked = Masking.maskJSON(response.body) else { return json }
            return BodyContent.prettyJSON(masked) ?? json
        }
        return BodyContent.text(response.body) ?? BodyContent.hexDump(response.body)
    }
}
