import Foundation
import XCTest
@testable import EsojiCore

/// What the iPhone needs from EsojiCore: converting its first (flat) index, asset rows from PhotoKit, the quick
/// understanding step (against the Python's output, understand.json), `near`, and every path with the Mac-only
/// columns (labels, places, people, aesthetic, scores) left NULL, as they are on a phone.
final class PhoneTests: XCTestCase {

    // MARK: flat index conversion

    /// Writes a flat index the way the phone app did: vectors.f32 + ids.txt + meta.txt.
    private func writeFlat(_ dir: URL, rows: [(String, [Float])], signature: String = "sig/768", extraBytes: Int = 0) throws {
        var data = Data()
        for (_, v) in rows { v.withUnsafeBytes { data.append(contentsOf: $0) } }
        if extraBytes > 0 { data.append(Data(repeating: 7, count: extraBytes)) }   // a vector written, its id not
        try data.write(to: dir.appendingPathComponent(FlatIndex.vectorsFile))
        try (rows.map { $0.0 + "\n" }.joined()).write(to: dir.appendingPathComponent(FlatIndex.idsFile), atomically: true, encoding: .utf8)
        try signature.write(to: dir.appendingPathComponent(FlatIndex.metaFile), atomically: true, encoding: .utf8)
    }

    private func randomUnit(_ seed: inout UInt64) -> [Float] {
        var v = [Float](repeating: 0, count: Vectors.defaultDim)
        for i in v.indices {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            v[i] = Float(Int64(bitPattern: seed >> 11) % 2000) / 1000 - 1
        }
        return Vectors.normalized(v)
    }

    func testFlatIndexConvertsVerifiesAndLeavesTheOldFiles() throws {
        let dir = tempDir()
        var seed: UInt64 = 42
        var rows = (0..<500).map { i in ("UUID-\(i)/L0/001", randomUnit(&seed)) }
        rows.append(("UUID-7/L0/001", randomUnit(&seed)))                 // the same photo again: the later row wins
        var bad = randomUnit(&seed); bad[3] = .nan
        rows.append(("UUID-NAN/L0/001", bad))
        try writeFlat(dir, rows: rows, extraBytes: 100)
        let before = try [FlatIndex.vectorsFile, FlatIndex.idsFile, FlatIndex.metaFile].map { try Data(contentsOf: dir.appendingPathComponent($0)) }

        let dest = dir.appendingPathComponent("index.sqlite")
        var calls = 0
        let r = try FlatIndex.migrate(from: dir, to: dest, signature: "sig/768") { _, _ in calls += 1 }
        XCTAssertEqual(r.rows, 502)
        XCTAssertEqual(r.written, 500)
        XCTAssertEqual(r.duplicates, 1)
        XCTAssertEqual(r.skipped, 1)
        XCTAssertGreaterThan(r.checked, 400)
        XCTAssertLessThan(r.maxError, 0.001)
        XCTAssertGreaterThan(calls, 0)

        let store = try IndexStore(path: dest)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM embeddings"), 500)
        XCTAssertEqual(store.embeddingModels(), ["sig/768"])
        XCTAssertNotNil(store.meta(FlatIndex.migratedKey))
        let v = try store.loadVectors(["UUID-7", "UUID-123"])
        XCTAssertEqual(Set(v.ids), ["UUID-7", "UUID-123"])
        let row7 = v.row(v.ids.firstIndex(of: "UUID-7")!)
        XCTAssertEqual(zip(row7, rows[500].1).map { abs($0 - $1) }.max()!, 0, accuracy: 0.001)   // the later row
        // the search a phone ran on the flat file gives the same top results from the converted index
        let flat = Vectors(ids: rows.prefix(500).map { FlatIndex.uuid($0.0) }, rows: rows.prefix(500).map(\.1))
        let all = try store.loadVectors()
        for q in 0..<5 {
            let query = randomUnit(&seed)
            let a = flat.topK(query, k: 10).map { flat.ids[$0.index] }.filter { $0 != "UUID-7" }
            let b = all.topK(query, k: 10).map { all.ids[$0.index] }.filter { $0 != "UUID-7" }
            XCTAssertEqual(Array(a.prefix(5)), Array(b.prefix(5)), "query \(q)")
        }

        let after = try [FlatIndex.vectorsFile, FlatIndex.idsFile, FlatIndex.metaFile].map { try Data(contentsOf: dir.appendingPathComponent($0)) }
        XCTAssertEqual(before, after, "the old files are never changed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path + ".converting"))
        XCTAssertThrowsError(try FlatIndex.migrate(from: dir, to: dest, signature: "sig/768")) {
            XCTAssertEqual($0 as? FlatIndex.Failure, .destinationExists)
        }
    }

    func testFlatIndexRefusesAnotherEmbeddersFilesAndStartsOverAfterAnInterruption() throws {
        let dir = tempDir()
        var seed: UInt64 = 1
        try writeFlat(dir, rows: (0..<20).map { ("P\($0)/L0/001", randomUnit(&seed)) }, signature: "other/768")
        let dest = dir.appendingPathComponent("index.sqlite")
        XCTAssertThrowsError(try FlatIndex.migrate(from: dir, to: dest, signature: "sig/768")) {
            XCTAssertEqual($0 as? FlatIndex.Failure, .otherEmbedder("other/768"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertThrowsError(try FlatIndex.migrate(from: tempDir(), to: dest, signature: "sig/768")) {
            XCTAssertEqual($0 as? FlatIndex.Failure, .missing)
        }

        // a conversion killed half way left its temporary file behind: the next one starts over
        try "sig/768".write(to: dir.appendingPathComponent(FlatIndex.metaFile), atomically: true, encoding: .utf8)
        try Data(repeating: 1, count: 4096).write(to: URL(fileURLWithPath: dest.path + ".converting"))
        let r = try FlatIndex.migrate(from: dir, to: dest, signature: "sig/768")
        XCTAssertEqual(r.written, 20)
    }

    func testVerificationCatchesAChangedVector() throws {
        let dir = tempDir()
        var seed: UInt64 = 9
        let rows = (0..<30).map { ("Q\($0)/L0/001", randomUnit(&seed)) }
        try writeFlat(dir, rows: rows)
        let dest = dir.appendingPathComponent("index.sqlite")
        try FlatIndex.migrate(from: dir, to: dest, signature: "sig/768")
        let store = try IndexStore(path: dest)
        var v = rows[0].1; v[0] += 0.01
        try store.writeEmbeddings([("Q0", v)], model: "sig/768")
        let flat = try FlatIndex.Flat(dir, dim: 768)
        var expected: [String: Int] = [:]
        for (i, r) in rows.enumerated() { expected[FlatIndex.uuid(r.0)] = i }
        XCTAssertThrowsError(try FlatIndex.verify(store, flat: flat, expected: expected, signature: "sig/768", sample: 30))
        try store.db.run("DELETE FROM embeddings WHERE uuid = 'Q5'")
        XCTAssertThrowsError(try FlatIndex.verify(store, flat: flat, expected: expected, signature: "sig/768", sample: 1))
    }

    // MARK: asset rows

    private func record(_ u: String, _ t: Double, favorite: Bool = false, kind: Int = 0, shot: Bool = false) -> AssetRecord {
        AssetRecord(uuid: u, created: t, kind: kind, isScreenshot: shot, favorite: favorite, width: 4032, height: 3024,
                    duration: kind == 1 ? 12.5 : 0, lat: 37.7, lon: -122.4, burst: nil)
    }

    func testReconcileFillsRowsMomentsAndOnlyWritesChanges() throws {
        let store = try IndexStore(path: tempDir().appendingPathComponent("index.sqlite"))
        let base = 1_700_000_000.0
        var recs = [record("a", base), record("b", base + 600), record("c", base + 4000, kind: 1), record("d", base + 4100, shot: true)]
        var r = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 100), now: 5)
        XCTAssertEqual(r.inserted, 4)
        XCTAssertEqual(r.total, 4)
        let rows = try store.db.query("SELECT uuid, moment, kind, is_screenshot, duration, first_seen, updated FROM assets ORDER BY uuid")
        XCTAssertEqual(rows.map { $0.int("moment") }, [0, 0, 1, 1])
        XCTAssertEqual(rows.map { $0.int("kind") }, [0, 0, 1, 0])
        XCTAssertEqual(rows.map { $0.int("is_screenshot") }, [0, 0, 0, 1])
        XCTAssertTrue(rows.allSatisfy { $0.double("first_seen") == nil }, "the first read sets no first_seen")

        r = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 100), now: 6)
        XCTAssertEqual(r, IndexStore.Reconciled(total: 4))           // nothing changed, nothing written

        try store.db.run("UPDATE assets SET vision_aesthetic = 0.3, taste = 1.5, labels = 'kept' WHERE uuid = 'a'")
        recs[0].favorite = true
        recs.append(record("e", base + 100))
        r = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 100), now: 7)
        XCTAssertEqual(r.inserted, 1)
        XCTAssertEqual(r.updated, 1)
        let a = try store.db.query("SELECT favorite, vision_aesthetic, taste, labels, updated FROM assets WHERE uuid = 'a'")[0]
        XCTAssertEqual(a.int("favorite"), 1)
        XCTAssertEqual(a.double("vision_aesthetic"), 0.3, "esoji's own scores and Apple's extras are never touched")
        XCTAssertEqual(a.double("taste"), 1.5)
        XCTAssertEqual(a.string("labels"), "kept")
        XCTAssertEqual(a.double("updated"), 7)
        XCTAssertEqual(try store.db.query("SELECT first_seen FROM assets WHERE uuid = 'e'")[0].double("first_seen"), 7)

        try store.saveQuality([(uuid: "b", score: QualityScore(overall: -0.2, utility: true), fileType: "public.heic")])
        r = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 100), now: 8)
        XCTAssertEqual(r.updated, 0, "a file type found later doesn't count as a change")
        XCTAssertEqual(try store.db.query("SELECT file_type, utility FROM assets WHERE uuid = 'b'")[0].string("file_type"), "public.heic")
        try store.db.run("UPDATE assets SET vision_aesthetic = NULL WHERE uuid = 'a'")
        XCTAssertEqual(try store.qualityBackfill(), ["a", "e"], "favorites first; not videos, screenshots or scored photos")
    }

    func testReconcileRemovesMissingPhotosOnlyWhenAllowedAndNotTooMany() throws {
        let store = try IndexStore(path: tempDir().appendingPathComponent("index.sqlite"))
        let recs = (0..<10).map { record("p\($0)", Double($0) * 10) }
        try store.reconcileAssets(recs, missing: .keep)
        try store.writeEmbeddings(recs.map { ($0.uuid, unit(0)) }, model: "m")
        // limited Photos access: only two photos visible; nothing leaves the index
        var r = try store.reconcileAssets(Array(recs.prefix(2)), missing: .keep)
        XCTAssertEqual(r.keptEmbeddings, 8)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM embeddings"), 10)
        // eight gone at once is more than allowed: looks like a library still loading, so all stay
        r = try store.reconcileAssets(Array(recs.prefix(2)), missing: .remove(maxEmbeddings: 5))
        XCTAssertEqual(r.removed, 0)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM embeddings"), 10)
        // two deleted photos leave the index (rows and embeddings)
        r = try store.reconcileAssets(Array(recs.prefix(8)), missing: .remove(maxEmbeddings: 5))
        XCTAssertEqual(r.removed, 2)
        XCTAssertEqual(r.removedEmbeddings, 2)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM embeddings"), 8)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM assets"), 8)
        // an embedding without a row (converted from the old index, photo deleted since) goes too
        try store.writeEmbeddings([("orphan", unit(1))], model: "m")
        r = try store.reconcileAssets(Array(recs.prefix(8)), missing: .remove(maxEmbeddings: 5))
        XCTAssertEqual(r, IndexStore.Reconciled(total: 8, removedEmbeddings: 1))
    }

    // MARK: quick understanding (the Python's own answers)

    /// The made-up library of scripts/understand-cases.py: people, a pet, places.
    private func namesLibrary() throws -> SearchLibrary {
        let store = try IndexStore(path: tempDir().appendingPathComponent("index.sqlite"))
        var recs: [AssetRecord] = [], people: [String: String] = [:], places: [String: String] = [:], labels: [String: String] = [:]
        for i in 0..<82 {
            let u = "N\(i)"
            recs.append(record(u, Double(i) * 100))
            people[u] = i < 40 ? "Alex Morgan" : i < 70 ? "Biscuit" : "Sam Lee"
            if (40..<70).contains(i) { labels[u] = "Dog Grass" }
            let p: String? = i < 9 ? "Yosemite National Park" : i < 15 ? "Grand Canyon" : i < 22 ? "Paris" : i < 42 ? "Lake" : i < 44 ? "Venice" : nil
            if let p { places[u] = p }
        }
        try store.reconcileAssets(recs, missing: .keep)
        try store.db.transaction {
            for r in recs {
                try store.db.run("UPDATE assets SET people = ?, places = ?, labels = ? WHERE uuid = ?", people[r.uuid], places[r.uuid], labels[r.uuid], r.uuid)
            }
        }
        try store.writeEmbeddings(recs.map { ($0.uuid, unit(Int($0.uuid.dropFirst())!)) }, model: "m")
        return try SearchLibrary(store: store)
    }

    func testQuickPlanMatchesThePython() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("understand.json")
        let cases = try JSONDecoder().decode([[String: JSONValue]].self, from: Data(contentsOf: url))
        let lib = try namesLibrary()
        XCTAssertEqual(lib.owner, "Alex Morgan")
        XCTAssertEqual(lib.pet, "Biscuit")
        let today = Understand.Day(2026, 11, 17)
        var checked = 0
        for c in cases {
            if case .string(let q)? = c["q"], case .object(let plan)? = c["plan"], case .array(let d)? = c["dates"] {
                XCTAssertEqual(Understand.quickPlan(lib, q, today: today), plan, q)
                let got = Understand.parseDates(q, today: today)
                XCTAssertEqual([got.from.map(JSONValue.string) ?? .null, got.to.map(JSONValue.string) ?? .null, .string(got.rest)], d, q)
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 20)
        if case .object(let m)? = cases.first(where: { $0["merge"] != nil })?["merge"] {
            let q = "Sam at the beach last summer"
            let planned: [String: JSONValue] = ["text": .string("Sam at the beach"), "queries": .array([.string("a person on a sandy beach")]),
                                                "date_from": .string("2026-06-01"), "date_to": .string("2026-08-31")]
            XCTAssertEqual(Understand.merge(quick: Understand.quickPlan(lib, q, today: today), planned: planned, query: q).json, m)
        } else { XCTFail("no merge case") }
        if case .object(let m)? = cases.first(where: { $0["merge2"] != nil })?["merge2"] {
            let q = "screenshots of receipts"
            XCTAssertEqual(Understand.merge(quick: Understand.quickPlan(lib, q, today: today), planned: [:], query: q).json, m)
        } else { XCTFail("no merge2 case") }
        let known = Understand.knownPeople(lib, ["people": .array([.string("sam"), .string("Zed")]), "not_people": .string("x")])
        XCTAssertEqual(known["people"], .array([.string("sam")]))
    }

    // MARK: near

    func testNearFiltersByGPSAndNeverEmptiesTheResult() throws {
        let store = try IndexStore(path: tempDir().appendingPathComponent("index.sqlite"))
        var recs = (0..<6).map { record("g\($0)", Double($0)) }
        for i in 0..<3 { recs[i].lat = 48.8566; recs[i].lon = 2.3522 }          // Paris
        recs[5].lat = nil; recs[5].lon = nil
        try store.reconcileAssets(recs, missing: .keep)
        try store.writeEmbeddings(recs.enumerated().map { ($1.uuid, unit($0)) }, model: "m")
        let lib = try SearchLibrary(store: store)
        var plan = Plan.normalize(["near": .object(["lat": .double(48.86), "lon": .double(2.35), "km": .int(10)])])
        XCTAssertEqual(plan.near, Plan.Near(lat: 48.86, lon: 2.35, km: 10))
        XCTAssertEqual(Set(try lib.rank(plan, vectors: TextVectors()).ids), ["g0", "g1", "g2"])
        plan = Plan.normalize(["near": .array([.double(-33.9), .double(151.2)])])       // Sydney: nobody was there
        let r = try lib.rank(plan, vectors: TextVectors())
        XCTAssertEqual(r.ids.count, 6)
        XCTAssertTrue(r.unmatchedNear)
        XCTAssertNil(Plan.normalize(["near": .array([.double(200), .double(0)])]).near)
        XCTAssertNil(Plan.normalize([:]).json["near"], "a plan without near is the Python's")
    }

    // MARK: a phone's index: Apple's extras all NULL

    func testEveryPathWorksWithoutApplesExtras() async throws {
        let store = try IndexStore(path: tempDir().appendingPathComponent("index.sqlite"))
        let now = Date().timeIntervalSince1970
        var recs: [AssetRecord] = []
        for i in 0..<120 {
            recs.append(record("x\(i)", now - Double(i) * 1200, favorite: i % 7 == 0, kind: i % 25 == 24 ? 1 : 0, shot: i % 30 == 29))
        }
        try store.reconcileAssets(recs, missing: .keep)
        // pictures only for photos and screenshots, as the phone embeds them; near-copies in pairs
        let embedded = recs.filter { $0.kind == 0 }
        try store.writeEmbeddings(embedded.enumerated().map { i, r in (r.uuid, unit(i / 2 % 700)) }, model: "m")
        try store.saveQuality(embedded.prefix(60).enumerated().map { i, r in (r.uuid, QualityScore(overall: Double(i % 9) / 10 - 0.4, utility: i % 13 == 0), nil) })

        var texts: [String: [Float]] = [:]
        for (i, t) in (Taste.beautyPositive + Taste.beautyNegative + Engine.generic + ["a dog", "cars", "photo"]).enumerated() { texts[t] = unit(700 + i % 60) }
        let tv = TextVectors(texts)
        let scores = try Taste.rankAndWrite(store, vectors: tv)
        XCTAssertGreaterThan(scores.ids.count, 90)
        XCTAssertNotNil(scores.keeper, "17 hearts teach a keeper even without Apple's scores")
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM assets WHERE suggest IS NOT NULL"), scores.ids.count - scores.utility)
        XCTAssertGreaterThan(store.db.scalarInt("SELECT COUNT(DISTINCT dup_group) FROM assets"), 10)

        for shots in [false, true] {
            let lib = try SearchLibrary(store: store, screenshotPictures: shots)
            XCTAssertEqual(lib.ids.count, shots ? embedded.count : embedded.filter { !$0.isScreenshot }.count)
            XCTAssertNil(lib.owner)
            for q in ["a dog", "best photos from last year", "favorites", "no cars", "videos", "screenshots", "photo", "me"] {
                let plan = Plan.normalize(Understand.quickPlan(lib, q))
                var all = texts
                for t in lib.textsNeeded(plan) where all[t] == nil { all[t] = unit(5) }
                let v = TextVectors(all)
                XCTAssertNoThrow(try lib.rank(plan, vectors: v), q)
            }
            let fav = try lib.rank(Plan.normalize(["favorite": .bool(true)]), vectors: tv)
            XCTAssertEqual(fav.ids.count, embedded.filter { $0.favorite && (shots || !$0.isScreenshot) }.count)
        }
        let like = Sets.moreLike(try SearchLibrary(store: store), positives: ["x1", "x2", "x3"])
        XCTAssertFalse(like.uuids.isEmpty)
        let lensTexts = TextVectors(Dictionary(uniqueKeysWithValues: Words.unique(Suggest.textsNeeded(lens: "nature", prompt: nil)).map { ($0, unit(3)) }))
        XCTAssertNoThrow(try Suggest.suggest(store, lens: "nature", vectors: lensTexts))
        XCTAssertNoThrow(try Dupes.find(store))
        XCTAssertNoThrow(try Quality.bestFirst(store, recs.map(\.uuid)))
        var q = Search.Query(); q.text = "a dog"; q.near = (37.7, -122.4, 5)
        XCTAssertFalse(try Search.search(store, q, vectors: tv).uuids.isEmpty)
    }

    // MARK: helpers

    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-phone-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    private func unit(_ axis: Int) -> [Float] {
        var v = [Float](repeating: 0.01, count: Vectors.defaultDim)
        v[axis % Vectors.defaultDim] = 1
        return Vectors.normalized(v)
    }
}
