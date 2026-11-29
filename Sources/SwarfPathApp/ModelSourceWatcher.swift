import AppKit
import CAMCore
import Foundation

/// A newer version of the model's source STL, read and parsed, waiting for the user to choose.
struct SourceChange: Identifiable {
    let id = UUID()
    var url: URL
    var data: Data
    var mesh: Mesh
    var hash: String
    var stamp: FileStamp
}

/// Watches one project's source STL (`Job.modelSource`) and reports a new version once it has finished being written.
///
/// Exporters often write a temporary file and rename it over the old one, so the parent folder is watched as well as the
/// file itself, and the app re-checks whenever it becomes active. Each check is cheap: a `stat`, compared with the last
/// version seen. Only when that differs does the watcher wait for the file to stop changing (the same size and date on
/// two checks half a second apart), then read it, hash it and parse it, off the main thread. A file that doesn't parse,
/// or doesn't look complete, is tried again shortly; it never produces a prompt. The file is only ever read.
@MainActor
final class ModelSourceWatcher {
    /// A new version to offer. `explicit` is true when the user asked (opened the STL again or chose Reload).
    var onChange: ((SourceChange, _ explicit: Bool) -> Void)?
    /// The file has gone (true) or come back (false).
    var onMissing: ((Bool) -> Void)?
    /// An explicit check found nothing new.
    var onUpToDate: (() -> Void)?

    private(set) var source: ModelSource?
    /// The file's stamp at the last version evaluated, so unchanged files cost one `stat`.
    private var lastStamp: FileStamp?
    /// Versions already offered this session (including ones kept, then undone), so none is offered twice.
    private var offered: Set<String> = []
    private var missing = false
    private var dirSource: DispatchSourceFileSystemObject?
    private var fileSource: DispatchSourceFileSystemObject?
    private var debounce: DispatchWorkItem?
    private var checking = false
    private var pendingExplicit: Bool?
    private var retries = 0
    private var activeObserver: NSObjectProtocol?

    init() {
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule(delay: 0.1) }
        }
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        dirSource?.cancel()
        fileSource?.cancel()
    }

    /// The project's recorded source changed (import, update, undo, or a project opened).
    func setSource(_ s: ModelSource?) {
        guard s != source else { return }
        let pathChanged = s?.path != source?.path
        source = s
        if var s {
            // A path that's gone may have been moved or renamed: follow the bookmark.
            if !FileManager.default.fileExists(atPath: s.path), let b = s.bookmark {
                var stale = false
                if let u = try? URL(resolvingBookmarkData: b, options: [.withoutUI], bookmarkDataIsStale: &stale),
                   FileManager.default.fileExists(atPath: u.path) {
                    s.path = ModelSource.canonicalPath(u.path)
                    source = s
                }
            }
            lastStamp = s.stamp
        } else {
            lastStamp = nil
        }
        if pathChanged {
            missing = false
            retries = 0
            startWatching()
        }
        schedule(delay: 0.3)
    }

    /// Check now, ignoring the date shortcut and earlier choices (the user opened the STL again, or chose Reload).
    func checkNow() {
        debounce?.cancel()
        run(explicit: true)
    }

    // MARK: Watching

    private func startWatching() {
        dirSource?.cancel(); dirSource = nil
        fileSource?.cancel(); fileSource = nil
        guard let source else { return }
        let dir = source.url.deletingLastPathComponent().path
        dirSource = makeSource(path: dir, mask: [.write, .rename, .delete, .link])
        watchFile()
    }

    /// The file's own node: catches writes in place, which don't touch the folder. Reopened when the file is replaced.
    private func watchFile() {
        fileSource?.cancel(); fileSource = nil
        guard let source, FileManager.default.fileExists(atPath: source.path) else { return }
        fileSource = makeSource(path: source.path, mask: [.write, .extend, .attrib, .delete, .rename, .revoke])
    }

    private func makeSource(path: String, mask: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: .main)
        s.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.schedule(delay: 0.7) }
        }
        s.setCancelHandler { close(fd) }
        s.resume()
        return s
    }

    private func schedule(delay: Double) {
        guard source != nil else { return }
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.run(explicit: false) } }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    // MARK: Checking

    private func run(explicit: Bool) {
        guard let source else { return }
        if checking {
            // One check at a time; remember the strongest request for when this one ends.
            pendingExplicit = (pendingExplicit ?? false) || explicit
            return
        }
        let stamp = FileStamp.of(source.url)
        guard let stamp else {
            if !missing { missing = true; onMissing?(true) }
            watchFile()
            return
        }
        if missing { missing = false; onMissing?(false) }
        // The file may have been replaced by a rename: watch the new node.
        watchFile()
        if !explicit, stamp == lastStamp { return }
        checking = true
        let url = source.url
        Task { [weak self] in
            let result = await Self.readSettled(url: url, first: stamp)
            self?.finish(result, source: source, explicit: explicit)
        }
    }

    private enum ReadResult {
        case ok(Data, Mesh, String, FileStamp)
        /// Still changing, incomplete or not an STL yet: try again later.
        case unsettled
        case gone
    }

    /// Waits until two stats half a second apart agree, then reads, hashes and parses the file.
    nonisolated private static func readSettled(url: URL, first: FileStamp) async -> ReadResult {
        var tracker = StabilityTracker()
        _ = tracker.observe(first)
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(500))
            let s = FileStamp.of(url)
            if s == nil { return .gone }
            if tracker.observe(s) {
                guard let data = try? Data(contentsOf: url), Int64(data.count) == s!.size else { return .unsettled }
                guard STL.looksComplete(data), let mesh = try? STL.parse(data) else { return .unsettled }
                return .ok(data, mesh, ModelSource.hash(data), s!)
            }
        }
        return .unsettled
    }

    private func finish(_ result: ReadResult, source old: ModelSource, explicit: Bool) {
        checking = false
        defer {
            if let e = pendingExplicit {
                pendingExplicit = nil
                if e { run(explicit: true) } else { schedule(delay: 0.1) }
            }
        }
        // The project's source changed while reading (an import or undo): its own check follows.
        guard let source, source.path == old.path else { return }
        switch result {
        case .gone:
            schedule(delay: 0.7)
        case .unsettled:
            // A half-written or broken file: look again a little later, a few times, then wait for the next change.
            retries += 1
            if retries <= 10 { schedule(delay: 2) }
        case .ok(let data, let mesh, let hash, let stamp):
            retries = 0
            lastStamp = stamp
            switch source.decision(forHash: hash, explicit: explicit) {
            case .unchanged, .dismissed:
                if explicit { onUpToDate?() }
            case .offer:
                if !explicit && offered.contains(hash) { return }
                offered.insert(hash)
                onChange?(SourceChange(url: source.url, data: data, mesh: mesh, hash: hash, stamp: stamp), explicit)
            }
        }
    }
}
