// Mission log files and their retention (spec.md section 7, `L-RETENTION`), pinned by
// tests/fixtures/mission_core/log_vectors.json `retention`.

import Foundation

/// One log file as retention sees it: its name and the `t` of its first line.
public struct MissionLogFileInfo: Equatable, Sendable {
    public let name: String
    public let firstT: Int64

    public init(name: String, firstT: Int64) {
        self.name = name
        self.firstT = firstT
    }
}

public enum MissionLogError: Error, Equatable {
    case notAUuid(String)
}

public enum MissionLogRetention {
    /// The names of the files to delete when a new mission's file is created (the new one included in `files`): all
    /// files beyond the newest `keep`, ordered by the `t` of their first line and then by name. Sorted by name.
    public static func filesToDelete(_ files: [MissionLogFileInfo], keep: Int = MissionLogKinds.keepFiles) -> [String] {
        let oldestFirst = files.sorted { a, b in
            a.firstT != b.firstT ? a.firstT < b.firstT : MissionLogText.codePointLess(a.name, b.name)
        }
        let excess = max(0, oldestFirst.count - max(0, keep))
        return oldestFirst.prefix(excess).map(\.name).sorted(by: MissionLogText.codePointLess)
    }
}

/// The mission log files in app-private storage: `<root>/missions/<uuid>.jsonl`.
public final class MissionLogStore {
    public static let fileExtension = "jsonl"

    /// The `missions` directory.
    public let directory: URL
    private let keep: Int
    let fileManager: FileManager

    /// - Parameters:
    ///   - root: an app-private directory, such as Application Support; the store uses its `missions` subdirectory.
    ///   - keep: how many mission files retention keeps.
    public init(root: URL, keep: Int = MissionLogKinds.keepFiles, fileManager: FileManager = .default) {
        directory = root.appendingPathComponent("missions", isDirectory: true)
        self.keep = keep
        self.fileManager = fileManager
    }

    /// The log of one mission. Its file is created by the first appended line; reopening an existing mission
    /// continues its `seq`.
    public func log(mission: String) throws -> MissionLogFile {
        guard Self.isMissionId(mission) else { throw MissionLogError.notAUuid(mission) }
        let url = fileURL(mission: mission)
        var lines = 0
        if let data = try? Data(contentsOf: url) { lines = data.filter { $0 == 0x0A }.count }
        return MissionLogFile(store: self, url: url, writer: MissionLogWriter(mission: mission, nextSeq: lines))
    }

    /// A mission id is a UUID, so it cannot name a path outside the `missions` directory.
    static func isMissionId(_ text: String) -> Bool {
        text.range(of: "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$",
                   options: .regularExpression) != nil
    }

    public func fileURL(mission: String) -> URL {
        directory.appendingPathComponent("\(mission).\(Self.fileExtension)", isDirectory: false)
    }

    /// Every mission file with the `t` of its first line, newest first. A file whose first line has no readable `t`
    /// counts as the oldest.
    public func files() -> [(url: URL, info: MissionLogFileInfo)] {
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return [] }
        let found = names.filter { $0.hasSuffix("." + Self.fileExtension) }.map { name -> (URL, MissionLogFileInfo) in
            let url = directory.appendingPathComponent(name, isDirectory: false)
            return (url, MissionLogFileInfo(name: name, firstT: Self.firstT(of: url) ?? Int64.min))
        }
        return found.sorted { a, b in
            a.1.firstT != b.1.firstT ? a.1.firstT > b.1.firstT : MissionLogText.codePointLess(b.1.name, a.1.name)
        }.map { (url: $0.0, info: $0.1) }
    }

    /// Deletes every mission file (the "delete local data" paths).
    public func eraseAll() throws {
        if fileManager.fileExists(atPath: directory.path) {
            try fileManager.removeItem(at: directory)
        }
    }

    /// Applies `L-RETENTION` after a new mission's file was created.
    func applyRetention() throws {
        let doomed = MissionLogRetention.filesToDelete(files().map(\.info), keep: keep)
        for name in doomed {
            try fileManager.removeItem(at: directory.appendingPathComponent(name, isDirectory: false))
        }
    }

    func createDirectory() throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// The `t` of a file's first line.
    static func firstT(of url: URL) -> Int64? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 256), !head.isEmpty else { return nil }
        let text = String(decoding: head.prefix { $0 != 0x0A }, as: UTF8.self)
        guard let range = text.range(of: "\"t\":") else { return nil }
        let digits = text[range.upperBound...].prefix { $0 == "-" || $0.isNumber }
        return Int64(digits)
    }
}

/// An open mission log: appends one line per entry.
public final class MissionLogFile {
    public let url: URL
    private let store: MissionLogStore
    private var writer: MissionLogWriter

    init(store: MissionLogStore, url: URL, writer: MissionLogWriter) {
        self.store = store
        self.url = url
        self.writer = writer
    }

    /// The `seq` of the next written line.
    public var nextSeq: Int { writer.nextSeq }

    /// Appends `entry` stamped with wall-clock time `t` (milliseconds since the epoch). Returns the line written, or
    /// nil for an unknown kind. The line that creates the file triggers retention.
    @discardableResult
    public func append(_ entry: MissionLogEntry, t: Int64) throws -> String? {
        guard let line = writer.line(t: t, entry: entry) else { return nil }
        let bytes = Data(line.utf8)
        if store.fileManager.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
        } else {
            try store.createDirectory()
            try bytes.write(to: url, options: [.atomic])
            try store.applyRetention()
        }
        return line
    }

    /// Appends `entry` stamped with the current wall-clock time.
    @discardableResult
    public func append(_ entry: MissionLogEntry) throws -> String? {
        try append(entry, t: Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)))
    }
}
