import Foundation
import TestKitShared

/// Files produced by one export. They live in their own temporary folder,
/// which is deleted as soon as the share sheet closes.
struct ExportedFiles: Identifiable, Equatable {
    let id = UUID()
    let directory: URL
    let files: [URL]
}

enum SessionExportError: LocalizedError, Equatable {
    case noSessions

    var errorDescription: String? {
        switch self {
        case .noSessions: return String(localized: "export.error.noSessions")
        }
    }
}

/// Builds HAR and cURL exports from the capture store. Work happens off the
/// main thread; sessions are paged from SQLite and HAR entries are streamed to
/// disk one at a time, so "export all" never loads the whole capture.
///
/// Exports are masked unless the user explicitly chose to include sensitive
/// values in the prompt shown before every export.
struct SessionExporter {
    /// Upper bound for one body read for export (covers the 10 MB capture limit).
    static let bodyReadLimit = 16 * 1_024 * 1_024
    static let pageSize = 100

    let databasePath: String
    let bodyStore: BodyStore
    let exportRoot: URL

    init(
        databasePath: String = AppGroupStore().url(for: TestKitConstants.FileName.captureDatabase).path,
        bodyStore: BodyStore = BodyStore(),
        exportRoot: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestKitExports", isDirectory: true)
    ) {
        self.databasePath = databasePath
        self.bodyStore = bodyStore
        self.exportRoot = exportRoot
    }

    // MARK: - HAR

    /// One session (the detail screen). Headers come from the database; bodies
    /// are read from their files.
    func exportHAR(sessionID: String, includeSensitive: Bool) throws -> ExportedFiles {
        guard let reader = SessionReader.openIfExists(path: databasePath),
              let session = try reader.fetchDetail(id: sessionID) else {
            throw SessionExportError.noSessions
        }
        let directory = try makeExportDirectory()
        do {
            let url = directory.appendingPathComponent("TestKit-\(Self.shortID(session.id)).har")
            let writer = try HARStreamWriter(url: url)
            try writer.append(entry(for: session, includeSensitive: includeSensitive))
            try writer.finish()
            return ExportedFiles(directory: directory, files: [url])
        } catch {
            Self.remove(directory)
            throw error
        }
    }

    /// Every session matching `filters`, newest first, paged from disk.
    func exportHAR(filters: SessionQuery, includeSensitive: Bool) throws -> ExportedFiles {
        guard let reader = SessionReader.openIfExists(path: databasePath) else {
            throw SessionExportError.noSessions
        }
        let directory = try makeExportDirectory()
        do {
            let url = directory.appendingPathComponent("TestKit-\(Self.timestamp()).har")
            let writer = try HARStreamWriter(url: url)
            var page = filters
            page.limit = Self.pageSize
            page.beforeStartedAt = nil
            page.beforeID = nil
            while true {
                try Task.checkCancellation()
                let rows = try reader.fetch(page)
                for row in rows {
                    try Task.checkCancellation()
                    let session = (try reader.fetchDetail(id: row.id)) ?? row
                    try writer.append(entry(for: session, includeSensitive: includeSensitive))
                }
                guard rows.count >= page.limit, let last = rows.last else { break }
                page.beforeStartedAt = last.startedAt
                page.beforeID = last.id
            }
            guard writer.entryCount > 0 else { throw SessionExportError.noSessions }
            try writer.finish()
            return ExportedFiles(directory: directory, files: [url])
        } catch {
            Self.remove(directory)
            throw error
        }
    }

    /// HAR `content.text` is the decoded body, so compressed captures are
    /// inflated first (and only then masked).
    func entry(for session: CapturedSession, includeSensitive: Bool) -> [String: Any] {
        HARBuilder.entry(
            session: session,
            requestBody: decodedBody(session, kind: .request),
            responseBody: decodedBody(session, kind: .response),
            includeSensitive: includeSensitive
        )
    }

    private func decodedBody(_ session: CapturedSession, kind: BodyKind) -> Data? {
        let exists = kind == .request ? session.hasRequestBody : session.hasResponseBody
        guard exists, let raw = bodyStore.read(sessionId: session.id, kind: kind, limit: Self.bodyReadLimit) else {
            return nil
        }
        let headers = kind == .request ? session.requestHeaders : session.responseHeaders
        let encoding = headers.first { $0.name.lowercased() == "content-encoding" }?.value
        return BodyContent.decoded(raw, contentEncoding: encoding).data
    }

    // MARK: - cURL

    enum CurlResult: Equatable {
        /// Text-only command, ready for the pasteboard.
        case command(String)
        /// Binary body: a script plus its sibling body file, shared together.
        case files(ExportedFiles)
    }

    /// The request is replayed byte-exact, so the body is not decoded. A body
    /// that cannot sit inside a shell word is written to a sibling file.
    func exportCurl(session: CapturedSession, includeSensitive: Bool) throws -> CurlResult {
        let body = session.hasRequestBody
            ? bodyStore.read(sessionId: session.id, kind: .request, limit: Self.bodyReadLimit)
            : nil
        let bodyFileName = "TestKit-\(Self.shortID(session.id))-body.bin"
        let export = CurlBuilder.makeExport(
            CurlRequest(method: session.method, url: session.urlString, headers: session.requestHeaders, body: body),
            includeSensitive: includeSensitive,
            bodyFileName: bodyFileName
        )
        var command = export.command
        if session.requestTruncated {
            command = "# " + String(localized: "export.curl.truncatedNote") + "\n" + command
        }
        guard let name = export.bodyFileName, let data = export.bodyFileData else {
            return .command(command)
        }
        let directory = try makeExportDirectory()
        do {
            let script = directory.appendingPathComponent("TestKit-\(Self.shortID(session.id)).sh")
            let bodyFile = directory.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + command + "\n").utf8).write(to: script, options: .atomic)
            try data.write(to: bodyFile, options: .atomic)
            return .files(ExportedFiles(directory: directory, files: [script, bodyFile]))
        } catch {
            Self.remove(directory)
            throw error
        }
    }

    // MARK: - Temporary files

    /// A fresh folder per export. Leftovers from an interrupted export (app
    /// killed while the share sheet was open) are removed first.
    func makeExportDirectory() throws -> URL {
        let fileManager = FileManager.default
        if let leftovers = try? fileManager.contentsOfDirectory(at: exportRoot, includingPropertiesForKeys: nil) {
            for url in leftovers { try? fileManager.removeItem(at: url) }
        }
        let directory = exportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func remove(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func shortID(_ id: String) -> String {
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return String(safe.prefix(8))
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
