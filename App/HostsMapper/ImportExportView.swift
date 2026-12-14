import SwiftUI
import TestKitShared
import UniformTypeIdentifiers

/// Hosts-file import (paste or file) with a skipped-line report, and export
/// through the share sheet (plain text and a `.txt` file).
struct ImportExportView: View {
    @EnvironmentObject private var model: HostsMapperViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var parseResult: HostsParseResult?
    @State private var mergeResult: ImportMergeResult?
    @State private var errorMessage: String?
    @State private var isFileImporterPresented = false
    @State private var exportFileURL: URL?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 140)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("import.pickFile") { isFileImporterPresented = true }
                    Button("import.parse") { parse() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("import.header")
                } footer: {
                    Text("import.footer")
                }

                if let parseResult {
                    Section {
                        Text(String(format: String(localized: "import.parsedCount"), parseResult.entries.count))
                            .font(.callout)

                        if parseResult.skipped.isEmpty {
                            Text("import.noSkipped")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(String(format: String(localized: "import.skippedHeader"), parseResult.skipped.count))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            ForEach(Array(parseResult.skipped.enumerated()), id: \.offset) { _, line in
                                SkippedLineRow(line: line)
                            }
                        }

                        Button("import.confirm") {
                            Task { await merge(parseResult) }
                        }
                        .disabled(parseResult.entries.isEmpty)
                    } header: {
                        Text("import.result.header")
                    }
                }

                if let mergeResult {
                    Section {
                        Text(String(format: String(localized: "import.mergedCount"), mergeResult.added))
                        if !mergeResult.skippedDuplicates.isEmpty {
                            Text(String(
                                format: String(localized: "import.mergedDuplicates"),
                                mergeResult.skippedDuplicates.joined(separator: ", ")
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("import.mergeResult.header")
                    }
                }

                Section {
                    ShareLink(item: HostsFileCodec.export(model.entries)) {
                        Label("export.shareText", systemImage: "square.and.arrow.up")
                    }
                    if let exportFileURL {
                        ShareLink(item: exportFileURL) {
                            Label("export.shareFile", systemImage: "doc")
                        }
                    }
                } header: {
                    Text("export.header")
                } footer: {
                    Text("export.footer")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.callout)
                    }
                }
            }
            .navigationTitle("importexport.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.done") { dismiss() }
                }
            }
            .onAppear(perform: prepareExportFile)
            .fileImporter(
                isPresented: $isFileImporterPresented,
                allowedContentTypes: [.plainText, .text],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        text = try String(contentsOf: url, encoding: .utf8)
                        parse()
                    } catch {
                        errorMessage = String(localized: "import.readFailed")
                    }
                case .failure:
                    errorMessage = String(localized: "import.readFailed")
                }
            }
        }
    }

    private func parse() {
        parseResult = HostsFileCodec.parse(text)
        mergeResult = nil
        errorMessage = nil
    }

    private func merge(_ result: HostsParseResult) async {
        do {
            mergeResult = try await model.mergeImportedEntries(result.entries)
            errorMessage = nil
            prepareExportFile()
        } catch {
            errorMessage = ValidationMessage.text(for: error)
        }
    }

    private func prepareExportFile() {
        let directory = FileManager.default.temporaryDirectory
        let url = directory.appendingPathComponent("testkit-hosts.txt")
        do {
            try HostsFileCodec.export(model.entries).write(to: url, atomically: true, encoding: .utf8)
            exportFileURL = url
        } catch {
            exportFileURL = nil
        }
    }
}

private struct SkippedLineRow: View {
    let line: SkippedHostsLine

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: String(localized: "import.skippedLine"), line.lineNumber))
                .font(.caption.weight(.semibold))
            Text(reasonText)
                .font(.caption)
            Text(line.text)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var reasonText: String {
        let format = String(localized: String.LocalizationValue(line.reason.localizationKey))
        guard let first = line.reason.arguments.first else { return format }
        return String(format: format, first)
    }
}

#Preview {
    ImportExportView()
        .environmentObject(HostsMapperViewModel(store: AppGroupHostsStore(), tunnel: TunnelManager()))
}
