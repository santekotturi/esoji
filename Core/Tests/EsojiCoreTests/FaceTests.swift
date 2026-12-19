import Foundation
import XCTest
@testable import EsojiCore

/// Remove a Person on the phone: grouping faces into people (synthetic faces, always run), the hidden-batch record,
/// and the face ranking against the Python's people.face_matches on the Mac's index (fixtures; skipped without them).
final class FaceTests: XCTestCase {

    override func tearDown() { Fixtures.removeScratch() }

    // MARK: Made-up faces

    /// Deterministic pseudo-random numbers (an LCG), so the test data is the same on every run.
    struct Rand {
        var s: UInt64
        mutating func next() -> Float {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Double(s >> 11) / Double(1 << 53)) * 2 - 1
        }
        mutating func vec(_ d: Int) -> [Float] { (0..<d).map { _ in next() } }
    }

    static let dim = 64

    /// Faces like Vision's feature prints of face crops: everyone shares a common part (every face looks like a face,
    /// so two strangers are still ~0.5 alike), each person their own direction, each shot its own noise (two shots of
    /// one person ~0.85 alike).
    static func faces(people: Int, shots: Int, seed: UInt64 = 7) -> (vectors: [[Float]], who: [Int]) {
        var r = Rand(s: seed)
        let common = Vectors.normalized(r.vec(dim))
        var out: [[Float]] = [], who: [Int] = []
        for p in 0..<people {
            let own = Vectors.normalized(r.vec(dim))
            let centre = Vectors.normalized(zip(common, own).map { 0.72 * $0 + 0.69 * $1 })
            for _ in 0..<shots {
                let noise = Vectors.normalized(r.vec(dim))
                out.append(Vectors.normalized(zip(centre, noise).map { 0.93 * $0 + 0.37 * $1 }))
                who.append(p)
            }
        }
        return (out, who)
    }

    static func cos(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

    func testSyntheticFacesLookLikeVisions() {
        let (v, who) = Self.faces(people: 6, shots: 10)
        var same: [Float] = [], diff: [Float] = []
        for i in v.indices { for j in v.indices where j > i { (who[i] == who[j] ? { same.append(Self.cos(v[i], v[j])) } : { diff.append(Self.cos(v[i], v[j])) })() } }
        let ms = same.reduce(0, +) / Float(same.count), md = diff.reduce(0, +) / Float(diff.count)
        // The Mac's index: same person median 0.66 (only labelled pairs, across years), other people 0.50.
        XCTAssertGreaterThan(ms, 0.8); XCTAssertLessThan(md, 0.6); XCTAssertGreaterThan(md, 0.35)
    }

    func testClustersNeverMixTwoPeople() {
        let (v, who) = Self.faces(people: 8, shots: 12)
        let groups = Faces.cluster(Vectors(ids: v.indices.map(String.init), rows: v))
        for g in groups { XCTAssertEqual(Set(g.map { who[$0] }).count, 1, "a group holds two people") }
        // ...and with these clean shots, each person is one group.
        XCTAssertEqual(groups.count, 8)
        XCTAssertEqual(groups.map(\.count).sorted(), Array(repeating: 12, count: 8))
    }

    /// Two people whose faces are 0.4 alike, and one blurry face in between, 0.84 like each: single linkage (connected
    /// components) at 0.8 chains them into one; average linkage keeps them apart.
    func testABridgeFaceDoesNotChainTwoPeople() {
        var r = Rand(s: 3)
        let e1 = Vectors.normalized(r.vec(Self.dim))
        let raw = r.vec(Self.dim)
        let d = Self.cos(raw, e1)
        let e2 = Vectors.normalized(zip(raw, e1).map { $0 - d * $1 })       // orthogonal to e1
        let a = e1, b = Vectors.normalized(zip(e1, e2).map { 0.4 * $0 + (1 - 0.16).squareRoot() * $1 })
        let mid = Vectors.normalized(zip(a, b).map { $0 + $1 })
        func shot(_ c: [Float]) -> [Float] { Vectors.normalized(zip(c, r.vec(Self.dim)).map { $0 + 0.02 * $1 }) }
        let rows = (0..<5).map { _ in shot(a) } + (0..<5).map { _ in shot(b) } + [mid]
        XCTAssertGreaterThan(Self.cos(mid, a), 0.8); XCTAssertGreaterThan(Self.cos(mid, b), 0.8)
        let groups = Faces.cluster(Vectors(ids: rows.indices.map(String.init), rows: rows))
        let ofA = groups.first { $0.contains(0) }!, ofB = groups.first { $0.contains(5) }!
        XCTAssertNotEqual(ofA, ofB, "the bridge face merged two people")
        XCTAssertEqual(Set(ofA).intersection(5..<10).count, 0)
    }

    /// The nearest-neighbour chain against the textbook O(n³) average linkage, on random data and every threshold.
    func testClusterIsAverageLinkage() {
        for seed in UInt64(1)...6 {
            let (v, _) = Self.faces(people: 4, shots: 6, seed: seed)
            for t: Float in [0.6, 0.7, 0.8, 0.9] {
                let fast = Faces.cluster(Vectors(ids: v.indices.map(String.init), rows: v), threshold: t)
                XCTAssertEqual(Set(fast.map(Set.init)), Set(Self.naiveAverage(v, t).map(Set.init)), "seed \(seed) t \(t)")
                // faces of one photo apart (every 5th face shares a photo with the next): still average linkage
                let apart = v.indices.map { $0 % 5 == 0 ? $0 + 1 : $0 }
                let kept = Faces.cluster(Vectors(ids: v.indices.map(String.init), rows: v), threshold: t, apart: apart)
                XCTAssertEqual(Set(kept.map(Set.init)), Set(Self.naiveAverage(v, t, apart: apart).map(Set.init)), "apart, seed \(seed) t \(t)")
                for g in kept { XCTAssertEqual(Set(g.map { apart[$0] }).count, g.count, "two faces of one photo in one group") }
            }
        }
    }

    static func naiveAverage(_ v: [[Float]], _ t: Float, apart: [Int]? = nil) -> [[Int]] {
        var groups = v.indices.map { [$0] }
        while groups.count > 1 {
            var best = -Float.infinity, pair = (0, 0)
            for i in groups.indices { for j in groups.indices where j > i {
                var s: Float = 0
                for a in groups[i] { for b in groups[j] { s += apart.map { $0[a] == $0[b] } == true ? Faces.apartPenalty : cos(v[a], v[b]) } }
                s /= Float(groups[i].count * groups[j].count)
                if s > best { best = s; pair = (i, j) }
            } }
            guard best >= t else { break }
            groups[pair.0] += groups[pair.1]
            groups.remove(at: pair.1)
        }
        return groups
    }

    func testClusteringIsDeterministic() {
        let (v, _) = Self.faces(people: 5, shots: 8)
        let ids = v.indices.map(String.init)
        let one = Faces.cluster(Vectors(ids: ids, rows: v)), two = Faces.cluster(Vectors(ids: ids, rows: v))
        XCTAssertEqual(one, two)
        // The same faces in another order make the same people.
        let order = Array(v.indices.reversed())
        let shuffled = Faces.cluster(Vectors(ids: order.map(String.init), rows: order.map { v[$0] }))
        XCTAssertEqual(Set(one.map { Set($0) }), Set(shuffled.map { Set($0.map { order[$0] }) }))
    }

    /// An index of made-up photos: person p's shot k is photo "p<p>-<k>", one face each, over `moments` moments; plus
    /// group photos with two people and a stranger seen in one burst.
    func store() throws -> (IndexStore, who: [String: Int]) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-faces-\(UUID().uuidString)/index.sqlite")
        Fixtures.scratch.append(url.deletingLastPathComponent())
        let store = try IndexStore(path: url)
        // 12 shots each: the first 10 alone, the last 2 in the group photos
        let (v, who) = Self.faces(people: 4, shots: 12)
        var rows: [(String, [Faces.Found])] = [], owner: [String: Int] = [:]
        var t = 1_000_000.0
        for (i, vec) in v.enumerated() where i % 12 < 10 {
            let p = who[i], k = i % 12
            // person 3 is a stranger: every shot within ten minutes (one moment); the others over two days
            t += p == 3 ? 60 : 4 * 3600
            let u = "p\(p)-\(k)"
            try store.db.run("INSERT INTO assets(uuid, created, kind, moment) VALUES (?, ?, 0, ?)", u, t, p == 3 ? 99 : p * 10 + k / 5)
            rows.append((u, [Faces.Found(idx: 0, x: 0.3, y: 0.2, w: 0.2 + Double(k) / 100, h: 0.2, vec: vec)]))
            owner[u] = p
        }
        // two group photos: person 0 with person 1 (person 0's face larger)
        for k in 0..<2 {
            let u = "group-\(k)"
            try store.db.run("INSERT INTO assets(uuid, created, kind, moment) VALUES (?, ?, 0, ?)", u, 2_000_000.0 + Double(k), 50)
            rows.append((u, [Faces.Found(idx: 0, x: 0.1, y: 0.1, w: 0.3, h: 0.3, vec: v[10 + k]),
                             Faces.Found(idx: 1, x: 0.6, y: 0.1, w: 0.2, h: 0.2, vec: v[12 + 10 + k])]))
        }
        try Faces.write(store, rows.map { ($0.0, $0.1) })
        return (store, owner)
    }

    func info(_ store: IndexStore) throws -> [String: Faces.PhotoInfo] {
        var out: [String: Faces.PhotoInfo] = [:]
        try store.db.each("SELECT uuid, created, moment FROM assets") { c in out[c.string(0)!] = .init(created: c.double(1) ?? 0, moment: c.int(2)) }
        return out
    }

    func testPeopleMostPhotographedFirstWithoutStrangers() throws {
        let (store, who) = try store()
        let F = try Faces.load(store)
        XCTAssertEqual(F.count, 44)
        let people = Faces.people(F, info: try info(store))
        // the stranger (one moment) is left out; persons 0 and 1 are both in the two group photos
        XCTAssertEqual(people.count, 3)
        XCTAssertEqual(people.map(\.photos.count), [12, 12, 10])
        XCTAssertEqual(Set(people.map { who[$0.photos.first { !$0.hasPrefix("group") }!]! }), [0, 1, 2])
        for p in people { XCTAssertFalse(p.cover.hasPrefix("group"), "the avatar should be a photo of just them") }
        XCTAssertEqual(people, Faces.people(F, info: try info(store)))
        // The review: just them, with others (the group photos), and the photos esoji isn't sure of.
        let zero = people.first { who[$0.photos.first { !$0.hasPrefix("group") }!] == 0 }!
        let r = Faces.review(F, zero)
        XCTAssertEqual(r.alone.count, 10)
        XCTAssertEqual(Set(r.withOthers), ["group-0", "group-1"])
        XCTAssertTrue(Set(r.maybe).isDisjoint(with: zero.photos))
        XCTAssertEqual(r.alone, r.alone.sorted { $0 > $1 }, "newest first")      // p0-9 … p0-0 were taken in order
    }

    func testMatchesRankTheSamePersonFirst() throws {
        let (store, _) = try store()
        let F = try Faces.load(store)
        let m = Faces.matches(F, examples: ["p1-0", "p1-1", "p1-2"])
        XCTAssertEqual(Array(m.uuids.prefix(3)), ["p1-0", "p1-1", "p1-2"])
        // the other seven shots of person 1 and the group photos they're in come before anyone else
        let next = Set(m.uuids.dropFirst(3).prefix(9))
        XCTAssertEqual(next, Set((3..<10).map { "p1-\($0)" } + ["group-0", "group-1"]))
        XCTAssertEqual(Faces.matches(F, examples: ["nobody"]).uuids, [])
    }

    func testFacesOfPhotosThatLeaveAreDropped() throws {
        let (store, _) = try store()
        let records = try store.db.query("SELECT uuid, created FROM assets WHERE uuid != 'p0-0'").map {
            AssetRecord(uuid: $0.string("uuid")!, created: $0.double("created")!, kind: 0, isScreenshot: false, favorite: false,
                        width: 1, height: 1, duration: 0)
        }
        try store.reconcileAssets(records, missing: .remove(maxEmbeddings: 100))
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM faces WHERE uuid = 'p0-0'"), 0)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM faces_scanned WHERE uuid = 'p0-0'"), 0)
        XCTAssertEqual(try Faces.load(store).count, 43)
        XCTAssertEqual(Faces.progress(store).checked, 41)
    }

    func testAnotherFingerprintClearsTheFaces() throws {
        let (store, _) = try store()
        try Faces.useModel(store, "vision-featureprint-r2/\(Self.dim)")     // untagged faces of another length: cleared
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM faces"), 0)
        let (again, _) = try self.store()
        try Faces.useModel(again, "vision-featureprint-r2/768")            // the Mac's length: an untagged index is kept
        XCTAssertEqual(again.db.scalarInt("SELECT COUNT(*) FROM faces"), 44)
        try Faces.useModel(again, "vision-featureprint-r3/768")            // a tag changed: cleared
        XCTAssertEqual(again.db.scalarInt("SELECT COUNT(*) FROM faces"), 0)
    }

    func testHiddenBatchesRecordAndUnhide() throws {
        let (store, _) = try store()
        let a = try HiddenBatches.record(store, ids: ["x/L0/001", "y/L0/001"], photos: 2, videos: 0, at: 1)
        _ = try HiddenBatches.record(store, ids: ["z/L0/001"], photos: 0, videos: 1, at: 2)
        XCTAssertEqual(try HiddenBatches.all(store).map(\.id).first, a + 1)
        try HiddenBatches.shown(store, ["x/L0/001"], at: 3)
        XCTAssertEqual(try HiddenBatches.all(store).first { $0.id == a }?.ids, ["y/L0/001"])
        try HiddenBatches.shown(store, ["y/L0/001"], at: 4)
        let b = try HiddenBatches.all(store).first { $0.id == a }!
        XCTAssertEqual(b.ids, []); XCTAssertEqual(b.unhidden, 4); XCTAssertEqual(b.photos, 2)
        // the table is the phone's own: an index from the schema alone doesn't have it, and it never holds images
        XCTAssertFalse(try IndexStore.schema.contains("hidden_batches"))
    }

    // MARK: Smarter grouping (identity-model scale)

    /// The mechanism's own numbers (not the shipped ones, which the benchmark picks): stage 1 at 0.75, stage 2 joins
    /// groups of 3+ whose averages and half their cross pairs are 0.5 alike.
    static let twoStage = Faces.Grouping(same: 0.75, join: 0.5, share: 0.5, joinMin: 3)

    static func index(_ rows: [[Float]], photos: [String], quality: [Double]? = nil) -> Faces.Index {
        var F = Faces.Index(dim: rows[0].count)
        var seen: [String: Int] = [:]
        for (i, v) in rows.enumerated() {
            F.mat.append(id: photos[i], v)
            F.uuids.append(photos[i])
            F.idx.append(seen[photos[i], default: 0]); seen[photos[i], default: 0] += 1
            F.boxes.append((0.3, 0.2, 0.2, 0.2)); F.area.append(0.04)
            F.quality.append(quality?[i] ?? -1)
        }
        return F
    }

    static func everyPhotoItsOwnMoment(_ F: Faces.Index) -> [String: Faces.PhotoInfo] {
        Dictionary(F.uuids.enumerated().map { ($1, Faces.PhotoInfo(created: Double($0), moment: $0)) }, uniquingKeysWith: { a, _ in a })
    }

    /// One person in two looks (glasses on and off: each look tight, the two 0.6 alike) and a stranger: stage 1
    /// keeps the looks apart, stage 2 joins them, and the stranger stays out.
    func testStageTwoJoinsTwoLooksOfOnePerson() {
        var r = Rand(s: 11)
        let c = Vectors.normalized(r.vec(Self.dim)), look = [Vectors.normalized(r.vec(Self.dim)), Vectors.normalized(r.vec(Self.dim))]
        let other = Vectors.normalized(r.vec(Self.dim))
        var rows: [[Float]] = [], who: [Int] = []
        for k in 0..<2 { for _ in 0..<8 {
            // within a look ~0.9 alike, across the two ~0.6 (the noise is ~0.32 long)
            rows.append(Vectors.normalized((0..<Self.dim).map { 0.81 * c[$0] + 0.58 * look[k][$0] + 0.068 * r.next() })); who.append(0)
        } }
        for _ in 0..<8 { rows.append(Vectors.normalized((0..<Self.dim).map { other[$0] + 0.068 * r.next() })); who.append(1) }
        let F = Self.index(rows, photos: rows.indices.map { "p\($0)" })
        let info = Self.everyPhotoItsOwnMoment(F)
        var one = Self.twoStage; one.join = nil
        let split = Faces.people(F, info: info, grouping: one)
        XCTAssertEqual(split.count, 3, "stage 1 alone: two looks and the stranger")
        let joined = Faces.people(F, info: info, grouping: Self.twoStage)
        XCTAssertEqual(joined.count, 2)
        for p in joined { XCTAssertEqual(Set(p.faces.map { who[$0] }).count, 1, "a group holds two people") }
        XCTAssertEqual(joined.map(\.faces.count).sorted(), [8, 16])
        XCTAssertEqual(joined, Faces.people(F, info: info, grouping: Self.twoStage), "deterministic")
    }

    /// Two look-alikes (siblings: 0.85 alike) are one group by the numbers; three photos of them together keep them
    /// apart, in stage 1 and in stage 2, and the photos themselves split one face each way.
    func testFacesOfOnePhotoAreTwoPeople() {
        var r = Rand(s: 5)
        let a = Vectors.normalized(r.vec(Self.dim))
        let raw = r.vec(Self.dim), d = Self.cos(raw, a)
        let e = Vectors.normalized(zip(raw, a).map { $0 - d * $1 })
        let b = Vectors.normalized(zip(a, e).map { 0.85 * $0 + (1 - 0.85 * 0.85).squareRoot() * $1 })
        func shot(_ c: [Float]) -> [Float] { Vectors.normalized(c.map { $0 + 0.12 * r.next() }) }
        var rows: [[Float]] = [], photos: [String] = [], who: [Int] = []
        for k in 0..<6 { rows.append(shot(a)); photos.append("a\(k)"); who.append(0) }
        for k in 0..<6 { rows.append(shot(b)); photos.append("b\(k)"); who.append(1) }
        for k in 0..<3 {
            rows.append(shot(a)); photos.append("both\(k)"); who.append(0)
            rows.append(shot(b)); photos.append("both\(k)"); who.append(1)
        }
        let F = Self.index(rows, photos: photos)
        let info = Self.everyPhotoItsOwnMoment(F)
        var together = Self.twoStage; together.apart = false
        XCTAssertEqual(Faces.people(F, info: info, grouping: together).count, 1, "without the rule the two are one")
        let people = Faces.people(F, info: info, grouping: Self.twoStage)
        for p in people {
            XCTAssertEqual(Set(p.faces.map { F.uuids[$0] }).count, p.faces.count, "two faces of one photo in one group")
        }
        XCTAssertEqual(people.count, 2)
        // a group may be mostly one of them and pick up a few of the other's single photos, never both of a photo
        XCTAssertEqual(Set(people.map { p in Set(p.faces.map { who[$0] }).count == 1 ? 1 : 0 }), [1])
    }

    // MARK: What the person teaches (PeopleLabels)

    func testSamePersonThisIsMeAndHideAreStoredAndApplied() throws {
        let (store, who) = try store()
        var F = try Faces.load(store)
        let info = try info(store)
        let people = Faces.people(F, info: info)
        func of(_ p: Int) -> Faces.Person { people.first { who[$0.photos.first { !$0.hasPrefix("group") }!] == p }! }
        let keys = { (p: Faces.Person) in p.faces.map { Faces.key(F, $0) } }
        // Same Person: circles 1 and 2 become one, whatever the numbers say
        let l = try PeopleLabels.merge(store, [keys(of(1)), keys(of(2))])
        var labels = try PeopleLabels.faces(store)
        var now = Faces.people(F, info: info, labels: labels)
        XCTAssertEqual(now.count, 2)
        let both = now.first { $0.labels == [l] }!
        XCTAssertEqual(both.id, "person-\(l)")
        XCTAssertEqual(Set(both.photos.compactMap { who[$0] }), [1, 2])
        // This Is Me on circle 0, then Hide from This List on the merged one; one owner only
        let me = try PeopleLabels.setMe(store, keys(of(0)), true)
        try PeopleLabels.setHidden(store, keys(both), true)
        var all = try PeopleLabels.all(store)
        XCTAssertEqual(all[me]?.me, true); XCTAssertEqual(all[l]?.hidden, true); XCTAssertEqual(all[l]?.me, false)
        try PeopleLabels.setMe(store, keys(both), true)
        all = try PeopleLabels.all(store)
        XCTAssertEqual(all.values.filter(\.me).map(\.id), [l])
        // Undo puts every label back as it was
        let saved = try PeopleLabels.save(store)
        try PeopleLabels.merge(store, [keys(of(0)), keys(of(1))])
        try PeopleLabels.restore(store, saved)
        XCTAssertEqual(try PeopleLabels.save(store), saved)
        // Forget: the circle's faces lose their labels; a label left with no faces goes
        let before = try PeopleLabels.save(store)
        let lone = try PeopleLabels.setHidden(store, keys(of(3 - 3)), true)
        try PeopleLabels.forget(store, keys(of(0)))
        XCTAssertNil(try PeopleLabels.all(store)[lone])
        XCTAssertTrue(Set(try PeopleLabels.faces(store).keys).isDisjoint(with: keys(of(0))))
        try PeopleLabels.restore(store, before)
        // merging a hidden circle with one that isn't: shown; with the owner's: the owner
        let merged = try PeopleLabels.merge(store, [keys(both), keys(of(0))])
        all = try PeopleLabels.all(store)
        XCTAssertEqual(merged, min(l, me)); XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[merged]?.me, true); XCTAssertEqual(all[merged]?.hidden, false)
        // another model: the faces are cleared and found again; the labels name them by photo and face number
        labels = try PeopleLabels.faces(store)
        try Faces.useModel(store, "facenet-160/512")
        XCTAssertEqual(try Faces.load(store).count, 0)
        XCTAssertEqual(try PeopleLabels.faces(store), labels)
        let (again, _) = try self.store()
        try store.db.exec("DELETE FROM assets")
        try again.db.each("SELECT uuid, created, kind, moment FROM assets") { c in
            _ = try store.db.run("INSERT INTO assets(uuid, created, kind, moment) VALUES (?, ?, ?, ?)", c.string(0)!, c.double(1)!, c.int(2)!, c.int(3)!)
        }
        try store.db.exec("ATTACH DATABASE '\(again.path.path)' AS again")
        try store.db.exec("INSERT INTO faces SELECT * FROM again.faces")
        F = try Faces.load(store)
        now = Faces.people(F, info: info, labels: try PeopleLabels.faces(store))
        XCTAssertEqual(now.count, 1, "the person's merges survive a rescan")
        // the tables are the phone's own: an index from the schema alone doesn't have them
        XCTAssertFalse(try IndexStore.schema.contains("face_labels"))
    }

    /// Two labels on one person's faces (the person kept two circles apart): never one group again.
    func testDifferentLabelsStayApart() throws {
        let (store, who) = try store()
        let F = try Faces.load(store)
        let info = try info(store)
        let rows = F.uuids.indices.filter { who[F.uuids[$0]] == 2 }
        try PeopleLabels.setHidden(store, rows.prefix(5).map { Faces.key(F, $0) }, false)
        try PeopleLabels.setHidden(store, rows.dropFirst(5).map { Faces.key(F, $0) }, false)
        let people = Faces.people(F, info: info, labels: try PeopleLabels.faces(store))
        XCTAssertEqual(people.filter { !$0.labels.isEmpty }.count, 2)
        for p in people { XCTAssertLessThanOrEqual(p.labels.count, 1) }
    }

    // MARK: Alignment, the avatar, the list

    func testSimilarityRecoversAKnownTransform() {
        let pts: [[Double]] = [[38.3, 51.7], [73.5, 51.5], [56.0, 71.7], [41.5, 92.4], [70.7, 92.2]]
        let c: Double = 1.7 * Foundation.cos(0.3), sn: Double = 1.7 * Foundation.sin(0.3)
        let moved: [[Double]] = pts.map { p -> [Double] in
            let x: Double = c * p[0] - sn * p[1] + 12
            let y: Double = sn * p[0] + c * p[1] - 7
            return [x, y]
        }
        let m = Faces.similarity(from: pts, to: moved)!
        for (p, q) in zip(pts, moved) {
            let x: Double = m[0] * p[0] + m[2] * p[1] + m[4]
            let y: Double = m[1] * p[0] + m[3] * p[1] + m[5]
            XCTAssertEqual(x, q[0], accuracy: 1e-9)
            XCTAssertEqual(y, q[1], accuracy: 1e-9)
        }
        XCTAssertNil(Faces.similarity(from: [[1, 1], [1, 1]], to: [[0, 0], [1, 1]]))
    }

    func testCoverIsTheSharpestLargeFace() {
        var F = Self.index([[1, 0], [1, 0], [1, 0]], photos: ["a", "b", "c"], quality: [0.2, 0.9, 0.95])
        F.area = [0.16, 0.09, 0.001]
        XCTAssertEqual(Faces.cover(F, [0, 1, 2]), 1, "sharp and large enough beats large and blurry, and tiny")
        F.quality = [-1, -1, -1]
        XCTAssertEqual(Faces.cover(F, [0, 1, 2]), 0, "without qualities: the largest")
    }

    func testTheListShowsLargeGroupsFirstUnlessTheLibraryIsSmall() {
        XCTAssertEqual(Faces.listedMinimum([500, 80, 40, 12, 9, 3]), 10)
        XCTAssertEqual(Faces.listedMinimum([12, 9, 3, 3]), 0)
    }

    // MARK: Parity with people.face_matches (the Mac's index)

    /// The Mac's own index (Vision's prints; fixtures, skipped without): the first grouping against today's Vision
    /// grouping, with People names as truth on single-face photos. Counts only: no name or id is printed.
    func testVisionGroupingOnTheMacIndex() throws {
        let (store, _, _) = try Fixtures.shared()
        let F = try Faces.load(store)
        var info: [String: Faces.PhotoInfo] = [:], named: [String: String] = [:]
        try store.db.each("SELECT uuid, created, moment, people FROM assets WHERE kind = 0") { c in
            guard let u = c.string(0) else { return }
            info[u] = Faces.PhotoInfo(created: c.double(1) ?? 0, moment: c.int(2))
            if let p = c.string(3), !p.isEmpty, !p.contains("|") { named[u] = p }
        }
        let single = Dictionary(grouping: F.uuids, by: { $0 }).filter { $0.value.count == 1 }
        for (name, g) in [("first", Faces.visionFirst), ("now", Faces.visionGrouping)] {
            let people = Faces.people(F, info: info, grouping: g)
            var mixed = 0, groupsOf: [String: Int] = [:]
            for p in people {
                let names = p.photos.compactMap { single[$0] != nil ? named[$0] : nil }
                let c = Dictionary(grouping: names, by: { $0 }).mapValues(\.count).sorted { $0.value > $1.value }
                if c.count > 1, c[1].value >= 2 { mixed += 1 }
                if let top = c.first { groupsOf[top.key, default: 0] += 1 }
            }
            Fixtures.report("faces grouping \(name): \(people.count) groups of \(F.count) faces; named people's groups each \(groupsOf.values.sorted(by: >)); groups holding two named people \(mixed)")
        }
    }

    func testFaceMatchesParity() throws {
        let (store, _, _) = try Fixtures.shared()
        let cases = (try Fixtures.json("faces.json") as! [String: Any])["cases"] as! [[String: Any]]
        let F = try Faces.load(store)
        var compared = 0, mismatched = 0, maxDiff = 0.0
        for c in cases {
            let got = Faces.matches(F, examples: c["examples"] as! [String], limit: c["limit"] as! Int, exclude: c["exclude"] as! [String])
            let want = c["uuids"] as! [String], scores = (c["scores"] as! [NSNumber]).map(\.doubleValue)
            XCTAssertEqual(got.uuids.count, want.count)
            // the Python rounds scores to 3 places: near-ties within that may swap
            let a = Agreement(expected: want, expectedScores: scores, got: got.uuids, gotScores: got.scores, top: want.count, tolerance: 1.1e-3)
            XCTAssertEqual(a.unexplained, 0, "order differs beyond rounding")
            XCTAssertLessThanOrEqual(a.maxScoreDiff, 5.1e-4)
            compared += want.count; mismatched += a.orderMismatches; maxDiff = max(maxDiff, a.maxScoreDiff)
        }
        Fixtures.report("face matches: \(cases.count) cases, \(compared) ranked photos, \(mismatched) near-tie swaps, max score diff \(String(format: "%.1e", maxDiff)) (Python rounds to 1e-3); \(F.count) faces")
    }
}
