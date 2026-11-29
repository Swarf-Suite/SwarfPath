import Foundation
import Testing
@testable import CAMCore

@Suite struct ModelSourceTests {
    func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ModelSourceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func offByDefaultAndOldProjectsStillOpen() throws {
        #expect(Job().modelSource == nil)
        // A job saved before model sources existed has no "modelSource" key.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Job())) as! [String: Any]
        json.removeValue(forKey: "modelSource")
        let old = try JSONDecoder().decode(Job.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.modelSource == nil)
        #expect(old == Job())
    }

    @Test func roundTripsThroughAProject() throws {
        let data = STL.binaryData(STL.box(V3(10, 20, 5)))
        var job = Job()
        job.modelSource = ModelSource(path: "/tmp/part.stl", stamp: FileStamp(size: Int64(data.count), modified: Date(timeIntervalSince1970: 1000)),
                                      sha256: ModelSource.hash(data), dismissedSHA256: "abc")
        let back = try JSONDecoder().decode(Job.self, from: JSONEncoder().encode(job))
        #expect(back == job)
        #expect(back.modelSource?.fileName == "part.stl")
    }

    @Test func hashIsSHA256() {
        #expect(ModelSource.hash(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ModelSource.hash(Data()).count == 64)
    }

    @Test func offersOnlyNewContentAndNeverADismissedVersion() {
        let s = ModelSource(path: "/a.stl", stamp: FileStamp(size: 1, modified: .distantPast), sha256: "v1")
        #expect(s.decision(forHash: "v1") == .unchanged)
        #expect(s.decision(forHash: "v2") == .offer)
        var kept = s
        kept.dismissedSHA256 = "v2"
        #expect(kept.decision(forHash: "v2") == .dismissed)
        // Asking explicitly offers it again; a later version is always offered.
        #expect(kept.decision(forHash: "v2", explicit: true) == .offer)
        #expect(kept.decision(forHash: "v3") == .offer)
        #expect(kept.decision(forHash: "v1", explicit: true) == .unchanged)
        // Updating records the new version and forgets the dismissal.
        let u = kept.updated(sha256: "v3", stamp: FileStamp(size: 2, modified: .now))
        #expect(u.sha256 == "v3" && u.dismissedSHA256 == nil && u.stamp.size == 2 && u.path == "/a.stl")
        #expect(u.decision(forHash: "v3") == .unchanged)
    }

    @Test func stabilityNeedsTwoMatchingChecks() {
        var t = StabilityTracker()
        let a = FileStamp(size: 100, modified: Date(timeIntervalSince1970: 1))
        let b = FileStamp(size: 200, modified: Date(timeIntervalSince1970: 2))
        // Still growing, then gone mid-rename, then settled.
        let seen = [a, a, b, nil, b, b].map { t.observe($0) }
        #expect(seen == [false, true, false, false, false, true])
        t.reset()
        let afterReset = t.observe(b)
        #expect(!afterReset)
    }

    @Test func halfWrittenFilesAreNotComplete() {
        let bin = STL.binaryData(STL.box(V3(10, 10, 10)))
        #expect(STL.looksComplete(bin))
        #expect(!STL.looksComplete(bin.prefix(bin.count - 20)))
        #expect(!STL.looksComplete(bin.prefix(84)))
        let ascii = Data("solid t\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid t\n".utf8)
        #expect(STL.looksComplete(ascii))
        #expect((try? STL.parse(ascii)) != nil)
        #expect(!STL.looksComplete(ascii.prefix(60)))
        #expect(!STL.looksComplete(Data()))
    }

    @Test func stampsAndPathsOfRealFiles() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Body.stl")
        #expect(FileStamp.of(url) == nil)
        #expect(FileStamp.of(dir) == nil)  // a folder isn't a model
        let data = STL.binaryData(STL.box(V3(10, 10, 10)))
        try data.write(to: url)
        let stamp = try #require(FileStamp.of(url))
        #expect(stamp.size == Int64(data.count))
        let src = ModelSource(url: url, data: data, stamp: stamp)
        #expect(src.sha256 == ModelSource.hash(data))
        #expect(src.bookmark != nil)
        // The same file through /private, a `..` or a different case still matches; another file doesn't.
        #expect(src.matches(url))
        #expect(src.matches(URL(fileURLWithPath: dir.path + "/sub/../Body.stl")))
        if url.path.hasPrefix("/var/") { #expect(src.matches(URL(fileURLWithPath: "/private" + url.path))) }
        let otherCase = dir.appendingPathComponent("body.STL")
        #expect(src.matches(otherCase) == FileManager.default.fileExists(atPath: otherCase.path))
        #expect(!src.matches(dir.appendingPathComponent("Other.stl")))
        // Rewritten via a temporary file and a rename, as exporters do: still the same path, new content.
        let tmp = dir.appendingPathComponent(".Body.stl.tmp")
        try STL.binaryData(STL.box(V3(20, 10, 10))).write(to: tmp)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        let now = try Data(contentsOf: url)
        #expect(src.matches(url))
        #expect(FileStamp.of(url) != stamp)
        #expect(src.decision(forHash: ModelSource.hash(now)) == .offer)
    }
}
