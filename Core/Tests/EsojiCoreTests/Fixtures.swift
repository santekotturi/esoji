import Foundation
import XCTest
@testable import EsojiCore

/// The fixtures scripts/core-fixtures.py writes from a real index (photo ids: kept outside the repo, never committed).
/// Missing fixtures skip the parity tests, so a clean checkout passes.
enum Fixtures {
    static var dir: URL {
        if let d = ProcessInfo.processInfo.environment["ESOJI_CORE_FIXTURES"] { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/esoji-core-fixtures")
    }

    static func require(_ name: String) throws -> URL {
        let u = dir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: u.path), FileManager.default.fileExists(atPath: dir.appendingPathComponent("index.sqlite").path) else {
            throw XCTSkip("no fixtures (run: cd taste && uv run python ../scripts/core-fixtures.py)")
        }
        return u
    }

    static func json(_ name: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(contentsOf: require(name)))
    }

    static func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: require(name)))
    }

    // Loaded once for every parity test: the snapshot (read-only), its library, and the recorded query vectors.
    nonisolated(unsafe) private static var cached: (IndexStore, SearchLibrary, TextVectors)?

    static func shared() throws -> (store: IndexStore, lib: SearchLibrary, vectors: TextVectors) {
        if let c = cached { return c }
        let store = try IndexStore(path: try require("index.sqlite"), readOnly: true)
        let lib = try SearchLibrary(store: store)
        let v = TextVectors(try decode([String: [Float]].self, "texts.json"))
        cached = (store, lib, v)
        return (store, lib, v)
    }

    /// A writable copy of the snapshot (an APFS clone) in a temp folder, for the fixtures recorded after answers or
    /// edits; removed when the test ends.
    static func scratchCopy() throws -> IndexStore {
        let src = try require("index.sqlite")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        scratch.append(tmp)
        let copy = tmp.appendingPathComponent("index.sqlite")
        try FileManager.default.copyItem(at: src, to: copy)
        return try IndexStore(path: copy)
    }

    nonisolated(unsafe) static var scratch: [URL] = []

    static func removeScratch() {
        for u in scratch { try? FileManager.default.removeItem(at: u) }
        scratch = []
    }

    /// Prints a measured number; the report quotes these lines (`swift test 2>&1 | grep PARITY`).
    static func report(_ s: String) { print("PARITY \(s)") }
}

/// How two rankings of the same items compare.
struct Agreement {
    var top: Int
    var orderMismatches = 0          // positions in the top where the ids differ
    var unexplained = 0              // ...and the scores there differ by more than the tolerance (not a near-tie)
    var maxScoreDiff = 0.0           // over items both ranked, |swift - python|
    var sameSet = true               // the top-N as a set

    /// expected/got: ids best first, with their scores (scores may be shorter than ids).
    init(expected: [String], expectedScores: [Double], got: [String], gotScores: [Double], top: Int, tolerance: Double = 1e-4) {
        self.top = top
        var py: [String: Double] = [:]
        for (u, s) in zip(expected, expectedScores) { py[u] = s }
        for (u, s) in zip(got, gotScores) { if let p = py[u] { maxScoreDiff = max(maxScoreDiff, abs(p - s)) } }
        let n = min(top, max(expected.count, got.count))
        for i in 0..<n {
            let e = i < expected.count ? expected[i] : nil, g = i < got.count ? got[i] : nil
            if e != g {
                orderMismatches += 1
                let es = i < expectedScores.count ? expectedScores[i] : .nan, gs = i < gotScores.count ? gotScores[i] : .nan
                if !(abs(es - gs) <= tolerance) { unexplained += 1 }
            }
        }
        sameSet = Set(expected.prefix(top)) == Set(got.prefix(top))
    }
}
