import Foundation
import XCTest
@testable import EsojiCore

/// Small made-up libraries, built in a temp dir: these always run. Expected values for the text helpers were
/// printed by the Python (difflib, engine.stem/tokens/normalize, numpy's float16).
final class SyntheticTests: XCTestCase {

    // MARK: schema and store

    func testBundledSchemaIsTheRepoSchema() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../schema/index.sql").standardized
        XCTAssertEqual(try IndexStore.schema, try String(contentsOf: repo, encoding: .utf8),
                       "Core/Sources/EsojiCore/Resources/index.sql differs from schema/index.sql: copy it over")
    }

    func testNewIndexHasEveryColumnAndReopens() throws {
        let url = tempDir().appendingPathComponent("index.sqlite")
        let store = try IndexStore(path: url)
        let cols = Set(store.db.columns("assets")), plans = Set(store.db.columns("plans"))
        for (t, c, _) in IndexStore.addedColumns { XCTAssertTrue((t == "assets" ? cols : plans).contains(c), c) }
        XCTAssertNoThrow(try IndexStore(path: url))
        XCTAssertNoThrow(try IndexStore(path: url, readOnly: true))
    }

    func testOldIndexGainsTheAddedColumns() throws {
        let url = tempDir().appendingPathComponent("old.sqlite")
        let db = try SQLite(path: url.path)
        try db.exec("CREATE TABLE assets (uuid TEXT PRIMARY KEY, created REAL, kind INTEGER, is_screenshot INTEGER DEFAULT 0, favorite INTEGER DEFAULT 0, width INTEGER, height INTEGER, duration REAL, lat REAL, lon REAL, burst TEXT, moment INTEGER, aesthetic REAL, scores TEXT, labels TEXT, places TEXT, people TEXT, taste REAL, taste_pct REAL, updated REAL)")
        try db.run("INSERT INTO assets(uuid, created, kind) VALUES ('a', 1, 0)")
        let store = try IndexStore(path: url)
        XCTAssertTrue(store.db.columns("assets").contains("utility"))
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM assets"), 1)
    }

    // MARK: vectors

    func testFloat16MatchesNumpy() {
        let d = Vectors.float16Data([1 / 3, 0.1, 65504, -2, 1.0009765625 + 0.00048828125])
        let bits = d.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        XCTAssertEqual(bits, [13653, 11878, 31743, 49152, 15362])       // np.float16(x).view(np.uint16)
        XCTAssertEqual(Vectors.floats(float16: Vectors.float16Data([0.5, -0.25])), [0.5, -0.25])
    }

    func testVectorsRoundTripThroughTheIndex() throws {
        let store = try IndexStore(path: tempDir().appendingPathComponent("v.sqlite"))
        let a = unit([0: 1]), b = unit([1: 1, 2: 0.2])
        try store.writeEmbeddings([("a", a), ("b", b)], model: "test")
        let v = try store.loadVectors()
        XCTAssertEqual(v.ids, ["a", "b"])
        XCTAssertEqual(v.dot(a)[0], 1, accuracy: 1e-3)
        XCTAssertEqual(v.topK(b, k: 1).map(\.index), [1])
        XCTAssertEqual(try store.loadVectors(["b"]).ids, ["b"])
    }

    // MARK: text

    func testWordsMatchThePython() {
        XCTAssertEqual(["Dogs", "boxes", "berries", "glass", "dog's", "buses", "ties", "is", "'quoted'"].map(Words.stem),
                       ["dog", "box", "berry", "glass", "dog", "bus", "tie", "is", "quoted"])
        XCTAssertEqual(Words.tokens("Café's best-of 2024 dogs_x a Ünïcode"), ["café", "best", "of", "2024", "dogs_x", "ünïcode"])
        XCTAssertEqual(Words.contentWords("Show me photos of the dogs in the snow"), ["dog", "snow"])
        XCTAssertEqual(Words.ftsAny(["Dog park", "dog", "a"]), "\"dog\"* OR \"park\"*")
        XCTAssertEqual(Words.ftsPhrase("San Francisco"), "\"san francisco\"")
    }

    func testDifflibMatchesThePython() {
        XCTAssertEqual(Difflib.closeMatches("appel", ["ape", "apple", "peach", "puppy"]), ["apple", "ape"])
        XCTAssertEqual(Difflib.closeMatches("yosemity national park", ["yosemite national park", "yosemite valley", "mariposa"], n: 2, cutoff: 0.8),
                       ["yosemite national park"])
        XCTAssertEqual(Difflib.closeMatches("abcd", ["abdc", "bacd", "dcba", "abcd"], n: 3, cutoff: 0.5), ["abcd", "bacd", "abdc"])
    }

    func testWholeWords() {
        let w = WholeWord("San Francisco")
        XCTAssertTrue(w.matches(Py.scalars("south san francisco|california")))
        XCTAssertFalse(w.matches(Py.scalars("santa cruz")))
        XCTAssertFalse(w.matches(Py.scalars("san franciscobay")))
    }

    func testNormalizeMatchesThePython() throws {
        let raw = try JSONDecoder().decode([String: JSONValue].self, from: Data("""
            {"text": ["a red", "barn", null, 0], "avoid": ["fences"], "avoids": "null", "quality": "TRUE", "people": "null",
             "kind": "None", "queries": ["A Red, barn", "farm", "farm", "x", "y", "z", "w"], "favorite": "yes", "labels": ["Dog", "", null, " Cat "]}
            """.utf8))
        let p = Plan.normalize(raw)
        XCTAssertEqual(p.text, "a red, barn")
        XCTAssertEqual(p.avoids, ["fences"]); XCTAssertEqual(p.avoid, "fences")
        XCTAssertTrue(p.quality); XCTAssertFalse(p.favorite)
        XCTAssertEqual(p.people, []); XCTAssertNil(p.kind)
        XCTAssertEqual(p.labels, ["Dog", "Cat"])
        XCTAssertEqual(p.queries, ["farm", "x", "y", "z"])
        XCTAssertEqual(Plan.normalize(p.json), p)          // normalizing again changes nothing (rank() does it again)
    }

    func testDates() {
        XCTAssertNil(Dates.engineTimestamp("2024"))
        XCTAssertNil(Dates.engineTimestamp("2024-02-30"))
        let day = Dates.engineTimestamp("2024-05-01")!
        XCTAssertEqual(Dates.engineTimestamp("2024-05-01", end: true)! - day, 86399)
        XCTAssertEqual(Dates.engineTimestamp("20240501"), day)
        XCTAssertEqual(Dates.engineTimestamp("2024-05-01T13:00"), day)       // only the date counts
        XCTAssertEqual(Dates.searchTimestamp("2024-05-01T13:00")! - day, 13 * 3600)
        XCTAssertEqual(Dates.searchTimestamp("2024-05-01T00:00:00Z"), 1714521600)
    }

    func testStats() {
        XCTAssertEqual(Stats.z([1, .nan, 3]), Stats.z([1, 2, 3]))       // missing: the median of the rest
        XCTAssertTrue(Stats.zf([1, .nan, 3])[1].isNaN)
        XCTAssertEqual(Stats.zSets([5]), [0])
        XCTAssertEqual(Stats.percentile([3, .nan, 1, 2]).map { $0.isNaN ? -1 : $0 }, [1, -1, 0, 0.5])
        XCTAssertEqual(Quality.weights(hearts: 0), Quality.Weights(beauty: 0.5, keeper: 0, quality: 0.5))
        XCTAssertEqual(Quality.weights(hearts: 200), Quality.Weights(beauty: 0.325, keeper: 0.35, quality: 0.325))
        XCTAssertEqual(Quality.strength(hearts: 2, pairs: 1), 0.05)
    }

    // MARK: a tiny library

    // axes: dog, sunset, car, document
    func testSearchRanksFiltersAndAvoids() throws {
        let (store, v) = try tinyLibrary()
        let lib = try SearchLibrary(store: store)
        var plan = Plan(); plan.text = "dog"
        var r = try lib.rank(plan, vectors: v)
        XCTAssertEqual(Set(r.ids.prefix(4)), ["dog0", "dog0copy", "dog1", "dogcar"])
        plan.avoids = ["car"]
        r = try lib.rank(plan, vectors: v)
        XCTAssertGreaterThan(r.ids.firstIndex(of: "dogcar")!, r.ids.firstIndex(of: "dog1")!)
        plan = Plan(); plan.people = ["ana"]
        r = try lib.rank(plan, vectors: v)
        XCTAssertEqual(r.ids, ["dog1", "dog0"])             // a pure filter: newest first
        plan = Plan(); plan.places = ["Big Sur"]; plan.text = "sunset"
        XCTAssertEqual(try lib.rank(plan, vectors: v).ids, ["sun0"])
        plan.places = ["Bigsur"]                             // the closest known place
        XCTAssertEqual(try lib.rank(plan, vectors: v).ids, ["sun0"])
        plan = Plan(); plan.text = "invoice"
        r = try lib.rank(plan, vectors: v)
        XCTAssertEqual(r.ids.firstIndex(of: "shot0"), r.strong - 1)   // a screenshot with every word joins the strong ones, last
        plan = Plan(); plan.kind = "screenshot"; plan.text = "invoice"
        XCTAssertEqual(try lib.rank(plan, vectors: v).ids, ["shot0"])
    }

    func testRankWithAnEmbedder() async throws {
        let (store, v) = try tinyLibrary()
        let lib = try SearchLibrary(store: store)
        var plan = Plan(); plan.text = "sunset"; plan.avoids = ["car"]
        let viaEmbedder = try await lib.rank(plan, embedder: StaticEmbedder(v.byText))
        XCTAssertEqual(viaEmbedder.ids, try lib.rank(plan, vectors: v).ids)
        plan.text = "an unknown text"
        do { _ = try await lib.rank(plan, embedder: StaticEmbedder(v.byText)); XCTFail("should throw") } catch {}
    }

    func testChatSearchNear() throws {
        let (store, v) = try tinyLibrary()
        var q = Search.Query()
        q.near = (36.27, -121.8, 10)
        XCTAssertEqual(try Search.search(store, q, vectors: v).uuids, ["sun0"])
        q.text = "dog"; q.near = nil; q.sort = .relevance
        XCTAssertEqual(Set(try Search.search(store, q, vectors: v).uuids.prefix(2)), ["dog0", "dog0copy"])
    }

    func testSetsFindMoreOfEachKindAndNeverTheSetItself() throws {
        let (store, _) = try tinyLibrary()
        let lib = try SearchLibrary(store: store)
        let r = Sets.moreLike(lib, positives: ["dog0", "sun1"])
        XCTAssertFalse(r.uuids.contains("dog0") || r.uuids.contains("sun1"))
        XCTAssertEqual(Set(r.uuids.prefix(2)), ["dog1", "sun0"])
        XCTAssertFalse(r.uuids.contains("dog0copy"))         // 0.95 alike: the same shot
        let id = try Sets.create(store, name: "  Summit   dogs ", positives: ["dog0", "dog0"], negatives: ["car0"])
        XCTAssertEqual(try Sets.members(store, id).positive, ["dog0"])
        XCTAssertEqual(try Sets.list(store).first?.name, "Summit dogs")
        try Sets.teach(store, id, uuids: ["car0"], signal: 1)
        XCTAssertEqual(try Sets.members(store, id).positive, ["dog0", "car0"])
        try Sets.delete(store, id)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM feedback"), 0)
    }

    func testKeeperLearnsWhatStandsOutInItsMoment() throws {
        // moment 1: the heart is sharper (axis 5) than its neighbours; the subject (axis 0) is shared
        let mat = Vectors(ids: ["h", "n1", "n2", "x"], rows: [unit([0: 1, 5: 0.5]), unit([0: 1]), unit([0: 1]), unit([1: 1, 5: 0.5])])
        let d = Taste.keeperDirection(mat, hearts: [true, false, false, false], moments: [1, 1, 1, 2])!
        let k = mat.dot(d)
        XCTAssertGreaterThan(k[3], k[1])                     // a sharp photo of something else still scores
        XCTAssertNil(Taste.keeperDirection(mat, hearts: [false, false, false, false], moments: [1, 1, 1, 2]))
    }

    func testTasteRankAndDuplicates() throws {
        let (store, v) = try tinyLibrary()
        let s = try Taste.rank(store, vectors: v)
        XCTAssertNil(s.keeper)                                 // two hearts: too few to learn a keeper
        XCTAssertTrue(s.suggest[s.ids.firstIndex(of: "doc0")!].isNaN)   // utility: never suggested
        try Taste.write(s, to: store)
        XCTAssertNotNil(store.meta("suggest_weights"))
        let groups = try Taste.duplicateGroups(store)
        XCTAssertEqual(groups["dog0"], groups["dog0copy"])
        XCTAssertNotEqual(groups["dog0"], groups["dog1"])
        try Taste.writeDuplicateGroups(groups, to: store)
        let found = try Dupes.find(store)
        XCTAssertEqual(found.groups.map(\.uuids), [["dog0", "dog0copy"]])
        XCTAssertEqual(found.groups.first?.keep, "dog0")       // the hearted one
        // both() is find() for the two kinds in one pass (the phone's Duplicates and Similar Shots)
        let both = try Dupes.both(store)
        XCTAssertEqual(both.duplicates, found.groups)
        XCTAssertEqual(both.similar, try Dupes.find(store, kind: "similar").groups)
        XCTAssertEqual(found.duplicateExtras, both.duplicates.reduce(0) { $0 + $1.extras })
        try Dupes.dismiss(store, ["dog0", "dog0copy"])
        XCTAssertEqual(try Dupes.find(store).groups.count, 0)
        XCTAssertEqual(try Dupes.both(store).duplicates.count, 0)
    }

    func testSuggestNeverOffersARejectedPhoto() throws {
        let (store, v) = try tinyLibrary()
        let now = Date().timeIntervalSince1970
        let before = try Suggest.suggest(store, lens: "everything", keepFraction: 1, now: now, vectors: v).uuids
        XCTAssertFalse(before.contains("dog1"))                // hearted
        XCTAssertFalse(before.contains("doc0"))                // utility
        let victim = before[0]
        try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, 'lens:nature', -1, 0)", victim)
        XCTAssertFalse(try Suggest.suggest(store, lens: "everything", keepFraction: 1, now: now, vectors: v).uuids.contains(victim))
    }

    func testSuggestSkipsANearIdenticalShotOfAHeartInItsMoment() throws {
        let (store, v) = try tinyLibrary()
        let now = Date().timeIntervalSince1970
        let extra: [(String, [Int: Float], Int)] = [("cat0", [7: 1], 1), ("dog0far", [0: 1], 9), ("dog1b", [8: 1], 2)]
        for (u, _, m) in extra {
            try store.db.run("INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, moment, vision_aesthetic) VALUES (?, ?, 0, 0, 0, ?, 0.5)", u, now - 10, m)
        }
        try store.writeEmbeddings(extra.map { ($0.0, unit($0.1)) }, model: "test")
        try store.db.exec("UPDATE assets SET dup_group = 50 WHERE uuid IN ('dog1', 'dog1b')")
        func picked() throws -> [String] { try Suggest.suggest(store, lens: "everything", keepFraction: 1, now: now, vectors: v).uuids }

        let got = try picked()                               // dog0 (moment 1) and dog1 (moment 2) are hearted
        XCTAssertFalse(got.contains("dog0copy"))             // as alike as a Similar Shot to the heart in its moment
        XCTAssertFalse(got.contains("dog1b"))                // in the heart's near-duplicate group
        XCTAssertTrue(got.contains("cat0"))                  // a different-looking photo of that moment
        XCTAssertTrue(got.contains("dog0far"))               // alike, but another moment
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM feedback"), 0)   // a filter, not a rejection
        try store.db.exec("UPDATE assets SET favorite = 0")
        XCTAssertTrue(try picked().contains("dog0copy"))     // back once the heart is off
        XCTAssertTrue(try picked().contains("dog1b"))
    }

    func testRejectIsRememberedAndUndone() throws {
        let (store, v) = try tinyLibrary()
        let now = Date().timeIntervalSince1970
        let victim = try Suggest.suggest(store, lens: "everything", keepFraction: 1, now: now, vectors: v).uuids[0]
        try Feedback.reject(store, [victim], context: "lens:people")
        XCTAssertEqual(try store.negatives(["lens:people"]), [victim])
        XCTAssertFalse(try Suggest.suggest(store, lens: "everything", keepFraction: 1, now: now, vectors: v).uuids.contains(victim))
        try Feedback.undoReject(store, [victim], context: "lens:people")
        XCTAssertTrue(try Suggest.suggest(store, lens: "everything", keepFraction: 1, now: now, vectors: v).uuids.contains(victim))
    }

    func testPetsLensWithoutLabelsRanksByItsWords() throws {
        let (store, v0) = try tinyLibrary()
        try store.db.exec("UPDATE assets SET labels = NULL")
        XCTAssertFalse(Suggest.hasLabels(store))
        var texts = v0.byText
        for t in Suggest.lenses["pets"]!.like + Suggest.lenses["pets"]!.avoid { texts[t] = texts[t] ?? unit([0: 1]) }
        texts["a photo with no animals in it"] = unit([2: 1])
        let v = TextVectors(texts)
        let now = Date().timeIntervalSince1970
        XCTAssertTrue(try Suggest.suggest(store, lens: "pets", keepFraction: 1, now: now, vectors: v).uuids.isEmpty)   // the label filter
        let got = try Suggest.suggest(store, lens: "pets", keepFraction: 1, useLabels: false, now: now, vectors: v).uuids
        XCTAssertFalse(got.isEmpty)
    }

    func testThisOrThatPairsWithinADuplicateGroup() throws {
        let (store, _) = try tinyLibrary()
        try store.db.exec("UPDATE assets SET dup_group = rowid")
        try store.db.exec("UPDATE assets SET dup_group = 100 WHERE uuid IN ('sun0', 'sun1', 'car0')")
        try store.db.exec("UPDATE assets SET suggest = 0.5 WHERE uuid = 'sun0'; UPDATE assets SET suggest = 0.1 WHERE uuid = 'sun1'; UPDATE assets SET suggest = 0.45 WHERE uuid = 'car0'")
        let (c, done) = try ThisOrThat.candidates(store)
        XCTAssertEqual(done, 0)
        // sorted by score: sun1 (0.1), car0 (0.45), sun0 (0.5); consecutive pairs, closest gap first
        XCTAssertEqual(c.map { [$0.a, $0.b] }, [["car0", "sun0"], ["sun1", "car0"]])
        XCTAssertEqual(c[0].gap, 0.05, accuracy: 1e-12)
        var rng = SystemRandomNumberGenerator()
        let p = try XCTUnwrap(try ThisOrThat.next(store, using: &rng))
        XCTAssertEqual(p.remaining, 2)
        XCTAssertEqual(try ThisOrThat.record(store, winner: "sun0", loser: "car0"), 1)
        // a photo in any pick is never shown again
        let after = try ThisOrThat.candidates(store)
        XCTAssertTrue(after.candidates.isEmpty)
        XCTAssertEqual(after.done, 1)
        XCTAssertNil(try ThisOrThat.next(store, using: &rng))
        XCTAssertEqual(try store.pairs().map { [$0.winner, $0.loser] }, [["sun0", "car0"]])
    }

    // MARK: whole names (engine.named)

    func testNamedMatchesWholeNamesOnly() {
        XCTAssertTrue(Engine.named("Dan", "Dan Example|Sky Example"))
        XCTAssertTrue(Engine.named("dan example", "Dan Example"))
        XCTAssertTrue(Engine.named("Jordan", "Jordan"))
        XCTAssertTrue(Engine.named(" Ana ", "Ben|Ana-Lee"))
        XCTAssertFalse(Engine.named("Dan", "Jordan Example"))
        XCTAssertFalse(Engine.named("Ann", "Joanna|Hannah Example"))
        XCTAssertFalse(Engine.named("Dan", "") || Engine.named("", "Dan") || Engine.named("Dan", nil) || Engine.named("  ", "Dan"))
    }

    func testPeopleFiltersMatchWholeNames() throws {
        let (store, v) = try tinyLibrary()
        // "Ana" sits inside "Anabel" and "Rosana", never as a whole word
        try store.db.exec("UPDATE assets SET people = 'Anabel' WHERE uuid = 'dogcar'; UPDATE assets SET people = 'Ben|Rosana' WHERE uuid = 'car0'")
        let lib = try SearchLibrary(store: store)
        var plan = Plan(); plan.people = ["ana"]
        XCTAssertEqual(try lib.rank(plan, vectors: v).ids, ["dog1", "dog0"])
        plan = Plan(); plan.text = "dog"; plan.notPeople = ["Ana"]
        let notAna = try lib.rank(plan, vectors: v).ids
        XCTAssertTrue(notAna.contains("dogcar") && notAna.contains("car0"))
        XCTAssertFalse(notAna.contains("dog0") || notAna.contains("dog1"))
        plan.notPeople = ["Ben"]
        XCTAssertFalse(try lib.rank(plan, vectors: v).ids.contains { $0 == "dog1" || $0 == "car0" })
        var q = Search.Query()
        q.person = "Ana"
        XCTAssertEqual(Set(try Search.search(store, q, vectors: v).uuids), ["dog0", "dog1"])
        q.person = "Rosa"
        XCTAssertTrue(try Search.search(store, q, vectors: v).uuids.isEmpty)
    }

    // MARK: duplicates (dupes.find): saved copies only

    /// Unit vectors in a plane at these angles (radians) from the first axis: cos(a - b) is their similarity.
    private func dupeStore(_ items: [(uuid: String, angle: Double, created: Double, kind: Int, burst: String?, group: Int)]) throws -> IndexStore {
        let store = try IndexStore(path: tempDir().appendingPathComponent("dupes.sqlite"))
        try store.db.transaction {
            for it in items {
                try store.db.run("""
                    INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, width, height, burst, moment, dup_group)
                    VALUES (?, ?, ?, 0, 0, 4032, 3024, ?, 1, ?)
                    """, it.uuid, it.created, it.kind, it.burst.map { SQLValue.text($0) } ?? .null, it.group)
            }
        }
        try store.writeEmbeddings(items.map { it in
            var v = [Float](repeating: 0, count: Vectors.defaultDim)
            v[0] = Float(cos(it.angle)); v[1] = Float(sin(it.angle))
            return (it.uuid, v)
        }, model: "test")
        return store
    }

    private func dupeGroups(_ store: IndexStore, _ kind: String) throws -> [[String]] {
        try Dupes.find(store, kind: kind).groups.map { $0.uuids.sorted() }
    }

    func testBurstFramesAndQuickShotsAreSimilarNotDuplicates() throws {
        let tap = acos(0.993)
        let store = try dupeStore([
            ("burst1", 0, 100.0, 0, "B", 1), ("burst2", 0, 100.1, 0, "B", 1),        // one burst: identical, still two pictures
            ("tap1", 1, 200.0, 0, nil, 2), ("tap2", 1 + tap, 201.0, 0, nil, 2),       // a second apart, 0.993 alike
        ])
        XCTAssertEqual(try dupeGroups(store, "duplicates"), [])
        XCTAssertEqual(try dupeGroups(store, "similar"), [["tap1", "tap2"], ["burst1", "burst2"]])
    }

    func testAPhotoAndAVideoAreNeverDuplicates() throws {
        let store = try dupeStore([("photo", 0, 100, 0, nil, 1), ("video", 0, 101, 1, nil, 1)])
        XCTAssertEqual(try dupeGroups(store, "duplicates"), [])
        XCTAssertEqual(try dupeGroups(store, "similar"), [])            // a group of mixed kinds is not offered either
    }

    func testBurstFramesAreNotJoinedThroughACopyOfBoth() throws {
        let store = try dupeStore([("burst1", 0, 100.0, 0, "B", 1), ("burst2", 0, 100.1, 0, "B", 1), ("saved", 0, 100.2, 0, nil, 1)])
        XCTAssertEqual(try dupeGroups(store, "duplicates"), [["burst1", "saved"]])
        XCTAssertEqual(try dupeGroups(store, "similar"), [["burst1", "burst2", "saved"]])
    }

    func testEveryPhotoInADuplicateGroupIsACopyOfEveryOther() throws {
        let t = acos(0.9995)                    // a-b and b-c 0.9995 alike, a-c 0.998: not copies
        let store = try dupeStore([("a", 0, 100, 0, nil, 1), ("b", t, 101, 0, nil, 1), ("c", 2 * t, 102, 0, nil, 1)])
        XCTAssertEqual(try dupeGroups(store, "duplicates"), [["a", "b"]])
        XCTAssertEqual(try dupeGroups(store, "similar"), [["a", "b", "c"]])
    }

    func testASavedCopyIsADuplicate() throws {
        let store = try dupeStore([("original", 0, 100, 0, nil, 1), ("copy", 0, 100, 0, nil, 1)])
        try store.db.exec("UPDATE assets SET width = 2016, height = 1512 WHERE uuid = 'copy'")
        let found = try Dupes.find(store)
        XCTAssertEqual(found.groups.map { $0.uuids.sorted() }, [["copy", "original"]])
        XCTAssertEqual(found.groups.first?.keep, "original")              // the larger file
    }

    // MARK: videos only

    func testRankWithOnlyVideosStillGroupsCopies() throws {
        let store = try dupeStore([("v1", 0, 100, 1, nil, 0), ("v2", 0, 101, 1, nil, 0), ("v3", 1.5, 5000, 1, nil, 0)])
        try store.db.exec("UPDATE assets SET dup_group = NULL")
        let s = try Taste.rankAndWrite(store, vectors: TextVectors([:]))
        XCTAssertTrue(s.ids.isEmpty)
        XCTAssertNil(store.meta("suggest_weights"))                     // no scores written
        XCTAssertEqual(try dupeGroups(store, "duplicates"), [["v1", "v2"]])
    }

    // MARK: This or That answers and keeper examples

    func testThisOrThatSkipsTurnedDownApprovedAndUngroupedPhotos() throws {
        let (store, _) = try tinyLibrary()
        try store.db.exec("UPDATE assets SET suggest = 0.01 * rowid, dup_group = NULL")     // no group: never paired
        try store.db.exec("UPDATE assets SET dup_group = 100 WHERE uuid IN ('sun0', 'sun1', 'car0')")
        try store.db.exec("UPDATE assets SET dup_group = 200 WHERE uuid IN ('dog0copy', 'dogcar')")
        func pairs() throws -> [Set<String>] { try ThisOrThat.candidates(store).candidates.map { [$0.a, $0.b] } }
        XCTAssertEqual(Set(try pairs()), [["sun0", "sun1"], ["sun1", "car0"], ["dog0copy", "dogcar"]])
        try Feedback.reject(store, ["sun1"], context: "lens:nature")      // Not This One under a lens: still compared
        XCTAssertEqual(try pairs().count, 3)
        try Feedback.reject(store, ["sun1"], context: "hearts")           // Neither is good
        XCTAssertEqual(Set(try pairs()), [["sun0", "car0"], ["dog0copy", "dogcar"]])
        try Feedback.undoReject(store, ["sun1"], context: "hearts")       // the latest signal wins
        XCTAssertEqual(try pairs().count, 3)
        XCTAssertFalse(try ThisOrThat.approve(store, ["dogcar", "dogcar"]))
        XCTAssertFalse(try ThisOrThat.approve(store, ["dogcar"]))
        XCTAssertTrue(try ThisOrThat.approve(store, ["dog0copy", "dogcar"]))   // Both are good
        XCTAssertEqual(Set(try pairs()), [["sun0", "sun1"], ["sun1", "car0"]])
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM pairs"), 0)                 // no winner
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM assets WHERE favorite = 1"), 2)   // and no new favorite
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM feedback WHERE context = 'this-or-that' AND signal = 1"), 2)
    }

    func testApprovedPairsTeachTheKeeper() throws {
        let (store, v) = try tinyLibrary()
        XCTAssertNil(try Taste.rank(store, vectors: v).keeper)                       // two hearts: too few
        XCTAssertEqual(try Quality.keeperExamples(store), ["dog0", "dog1"])
        try ThisOrThat.approve(store, ["sun0", "sun1"])
        try ThisOrThat.approve(store, ["car0", "dogcar"])
        try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES ('shot0', 'this-or-that', 1, 0)")   // a screenshot: never an example
        XCTAssertEqual(try Quality.keeperExamples(store), ["dog0", "dog1", "sun0", "sun1", "car0", "dogcar"])
        XCTAssertEqual(Quality.libraryStrength(store), 0.06, accuracy: 1e-12)
        let s = try Taste.rank(store, vectors: v)
        XCTAssertNotNil(s.keeper)
        XCTAssertEqual(s.hearts, 2)                                                   // favorites, as worker.rank reports
        XCTAssertEqual(s.weights.keeper, 0.021, accuracy: 1e-12)
    }

    // MARK: helpers

    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-core-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    /// A unit vector with these weights on these axes, and a little of every other (so no two are orthogonal).
    private func unit(_ w: [Int: Float]) -> [Float] {
        var v = [Float](repeating: 0.01, count: Vectors.defaultDim)
        for (k, x) in w { v[k] = x }
        return Vectors.normalized(v)
    }

    private func tinyLibrary() throws -> (IndexStore, TextVectors) {
        let store = try IndexStore(path: tempDir().appendingPathComponent("index.sqlite"))
        let now = Date().timeIntervalSince1970
        // uuid, vector, created offset, favorite, moment, people, places, labels, screenshot, utility, lat, lon
        let items: [(String, [Int: Float], Double, Int, Int, String, String, String, Int, Int, Double?, Double?)] = [
            ("dog0", [0: 1], -1000, 1, 1, "Ana", "", "Dog Outdoor", 0, 0, nil, nil),
            ("dog0copy", [0: 1, 1: 0.01], -999, 0, 1, "", "", "Dog", 0, 0, nil, nil),
            ("dog1", [0: 1, 5: 0.4], -500, 1, 2, "Ana|Ben", "", "Dog", 0, 0, nil, nil),
            ("dogcar", [0: 1, 2: 0.9], -400, 0, 3, "", "", "Dog Car", 0, 0, nil, nil),
            ("sun0", [1: 1, 6: 0.1], -300, 0, 4, "", "Big Sur|California", "Sunset", 0, 0, 36.27, -121.81),
            ("sun1", [1: 1, 6: 0.5], -200, 0, 5, "", "Monterey", "Sunset", 0, 0, 36.6, -121.9),
            ("car0", [2: 1], -100, 0, 6, "", "", "Car", 0, 0, nil, nil),
            ("doc0", [3: 1], -50, 0, 7, "", "", "Document", 0, 1, nil, nil),
        ]
        try store.db.transaction {
            for it in items {
                try store.db.run("""
                    INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, width, height, moment, people, places, labels, utility, vision_aesthetic, lat, lon)
                    VALUES (?, ?, 0, ?, ?, 100, 100, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, it.0, now + it.2, it.8, it.3, it.4, it.5, it.6, it.7, it.9, Double(it.0.count) / 10, it.10, it.11)
                try store.db.run("INSERT INTO assets_fts(uuid, labels, places, people) VALUES (?, ?, ?, ?)", it.0, it.7, it.6, it.5)
            }
            try store.db.run("INSERT INTO assets(uuid, created, kind, is_screenshot) VALUES ('shot0', ?, 0, 1)", now)
            try store.db.run("INSERT INTO ocr(uuid, text, created) VALUES ('shot0', 'Invoice 42 total', 0)")
        }
        try store.writeEmbeddings(items.map { ($0.0, unit($0.1)) }, model: "test")
        var texts: [String: [Float]] = ["dog": unit([0: 1]), "sunset": unit([1: 1]), "car": unit([2: 1]), "invoice": unit([3: 1, 4: 0.5])]
        for (i, t) in (Engine.generic + Taste.beautyPositive + Taste.beautyNegative).enumerated() { texts[t] = unit([10 + i: 1]) }
        return (store, TextVectors(texts))
    }
}
