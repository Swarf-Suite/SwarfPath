import CryptoKit
import Foundation

/// Where a project's model came from: the STL file it was imported from, and what that file held at the time. The app
/// watches the file and offers to update the model when its content changes (FreeCAD re-exporting to the same path).
/// It never affects geometry, so it stays out of every cache key. The source file is only ever read.
public struct ModelSource: Codable, Sendable, Equatable {
    /// Absolute path of the STL when it was imported.
    public var path: String
    /// A regular (non-security-scoped) bookmark, to find the file again after it is moved or renamed.
    public var bookmark: Data?
    /// Size and modification date when the model was read. A cheap first test: the file is hashed only when these change.
    public var stamp: FileStamp
    /// SHA-256 (hex) of the bytes the project's model was made from.
    public var sha256: String
    /// A newer version of the file the user chose not to load ("Keep Current Model"), so it isn't offered again.
    public var dismissedSHA256: String?

    public init(path: String, bookmark: Data? = nil, stamp: FileStamp, sha256: String, dismissedSHA256: String? = nil) {
        self.path = path; self.bookmark = bookmark; self.stamp = stamp; self.sha256 = sha256
        self.dismissedSHA256 = dismissedSHA256
    }

    /// The source for `data`, just read from `url`.
    public init(url: URL, data: Data, stamp: FileStamp?) {
        self.init(path: Self.canonicalPath(url.path), bookmark: try? url.bookmarkData(), stamp: stamp ?? FileStamp(size: Int64(data.count), modified: .distantPast),
                  sha256: Self.hash(data))
    }

    public var url: URL { URL(fileURLWithPath: path) }
    public var fileName: String { url.lastPathComponent }

    public static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The path with `.`/`..` and symlinks resolved (so /tmp and /private/tmp match), for comparing two references to one
    /// file.
    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Whether `url` names this source file: the same canonical path, or the same file on disk (catches case differences
    /// on a case-insensitive volume).
    public func matches(_ url: URL) -> Bool {
        let p = Self.canonicalPath(url.path)
        if p == path { return true }
        if p.lowercased() != path.lowercased() { return false }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard let a = try? url.resourceValues(forKeys: key).fileResourceIdentifier,
              let b = try? self.url.resourceValues(forKeys: key).fileResourceIdentifier else { return false }
        return a.isEqual(b)
    }

    /// What to do about a version of the file whose content hashes to `hash`.
    public enum Decision: Equatable, Sendable {
        /// The project already has this content.
        case unchanged
        /// The user already chose to keep the current model over this version.
        case dismissed
        /// New content: offer it.
        case offer
    }

    /// `explicit` is the user asking (opening the STL again, or "Reload Model from Source"): a dismissed version is
    /// offered again then.
    public func decision(forHash hash: String, explicit: Bool = false) -> Decision {
        if hash == sha256 { return .unchanged }
        if hash == dismissedSHA256 && !explicit { return .dismissed }
        return .offer
    }

    /// After loading a new version from the file.
    public func updated(sha256 hash: String, stamp: FileStamp) -> ModelSource {
        var s = self
        s.sha256 = hash; s.stamp = stamp; s.dismissedSHA256 = nil
        return s
    }
}

/// Size and modification date of a file: what changes when it is rewritten.
public struct FileStamp: Codable, Sendable, Equatable {
    public var size: Int64
    public var modified: Date

    public init(size: Int64, modified: Date) { self.size = size; self.modified = modified }

    /// The file's stamp, or nil when there is no regular file there.
    public static func of(_ url: URL) -> FileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              (a[.type] as? FileAttributeType) == .typeRegular,
              let size = (a[.size] as? NSNumber)?.int64Value,
              let date = a[.modificationDate] as? Date else { return nil }
        return FileStamp(size: size, modified: date)
    }
}

extension STL {
    /// Whether `data` looks like a whole STL rather than one still being written: a binary file exactly as long as its
    /// triangle count says, or ASCII that ends with `endsolid`.
    public static func looksComplete(_ data: Data) -> Bool {
        if data.count >= 84 {
            let count = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self) }
            if count > 0, 84 + Int(count) * 50 == data.count { return true }
        }
        let tail = data.suffix(1024)
        guard let s = String(data: tail, encoding: .ascii) ?? String(data: tail, encoding: .isoLatin1) else { return false }
        return s.lowercased().contains("endsolid")
    }
}

/// Waits for a file to stop changing: the same stamp on two checks in a row. Exporters write in pieces, and a prompt or
/// an import must never see half a file.
public struct StabilityTracker: Sendable {
    private var last: FileStamp?
    public init() {}

    /// Feed the latest stamp (nil = no file). True when it matches the one before, so the file has settled.
    public mutating func observe(_ stamp: FileStamp?) -> Bool {
        defer { last = stamp }
        guard let stamp else { return false }
        return stamp == last
    }

    public mutating func reset() { last = nil }
}
