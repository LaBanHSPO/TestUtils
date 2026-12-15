import Foundation

/// Which side of an exchange a captured body belongs to.
public enum BodyKind: String, Codable, CaseIterable, Sendable {
    case request
    case response

    /// Suffix used in the body file name: `<sessionId>-req.bin`.
    public var fileSuffix: String {
        switch self {
        case .request: return "req"
        case .response: return "resp"
        }
    }
}

/// The on-disk body store in the App Group (`Library/Caches/bodies`).
///
/// The extension is the only writer; bodies are streamed there during capture.
/// The app reads them lazily for the detail screen. Files are named
/// `<sessionId>-req.bin` / `<sessionId>-resp.bin`.
public final class BodyStore {
    public let directory: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// `AppGroup/Library/Caches/bodies`.
    public convenience init(appGroup: AppGroupStore = AppGroupStore()) {
        self.init(directory: appGroup.directory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent(TestKitConstants.FileName.bodiesDirectory, isDirectory: true))
    }

    public func url(sessionId: String, kind: BodyKind) -> URL {
        directory.appendingPathComponent("\(sessionId)-\(kind.fileSuffix).bin", isDirectory: false)
    }

    public func exists(sessionId: String, kind: BodyKind) -> Bool {
        fileManager.fileExists(atPath: url(sessionId: sessionId, kind: kind).path)
    }

    /// Reads a captured body. `limit` bounds how much is loaded for display.
    public func read(sessionId: String, kind: BodyKind, limit: Int = 4 * 1_024 * 1_024) -> Data? {
        let url = url(sessionId: sessionId, kind: kind)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: limit)
    }

    public func fileSize(sessionId: String, kind: BodyKind) -> Int? {
        let path = url(sessionId: sessionId, kind: kind).path
        guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { return nil }
        return (attributes[.size] as? NSNumber)?.intValue
    }

    public func delete(sessionId: String) {
        for kind in BodyKind.allCases {
            try? fileManager.removeItem(at: url(sessionId: sessionId, kind: kind))
        }
    }

    public func deleteAll() {
        try? fileManager.removeItem(at: directory)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Total size of every body file, used by the cache janitor.
    public func totalBytes() -> Int {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return contents.reduce(0) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + size
        }
    }

    /// Deletes body files whose session ids are not in `keep`.
    public func deleteBodies(notIn keep: Set<String>) {
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in contents {
            let name = url.lastPathComponent
            guard let dash = name.range(of: "-req.bin") ?? name.range(of: "-resp.bin") else {
                // Not one of ours, leave it alone.
                continue
            }
            let sessionId = String(name[..<dash.lowerBound])
            if !keep.contains(sessionId) {
                try? fileManager.removeItem(at: url)
            }
        }
    }
}
