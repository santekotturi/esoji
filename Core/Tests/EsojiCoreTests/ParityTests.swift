import Foundation
import XCTest
@testable import EsojiCore

/// EsojiCore against the Python on the same index (fixtures from scripts/core-fixtures.py). Targets: identical top-50
/// order for search and sets wherever scores differ by more than 1e-4, scores within 1e-4; suggestion and keeper
/// scores within 1e-3 over every photo, and the same top 300.
final class ParityTests: XCTestCase {

    override func tearDown() { Fixtures.removeScratch() }

    func testLibraryLoadsInTheSameOrder() throws {
        let (_, lib, _) = try Fixtures.shared()
        let j = try Fixtures.json("library.json") as! [String: Any]
        XCTAssertEqual(lib.ids, j["ids"] as! [String])
        XCTAssertEqual(lib.shots, j["shots"] as! [String])
        XCTAssertEqual(lib.keeperStrength, j["keeper_strength"] as! Double)
        let q = (j["quality"] as! [Any]).map { ($0 as? Double) ?? .nan }
        let d = zip(q, lib.quality).map { $0.isNaN && $1.isNaN ? 0 : abs($0 - $1) }.max() ?? 0
        Fixtures.report("library: \(lib.ids.count) items, \(lib.shots.count) screenshots, quality max diff \(d)")
        XCTAssertLessThan(d, 1e-9)
    }

    func testSearchPlans() throws {
        let (_, lib, vectors) = try Fixtures.shared()
        let rows = try Fixtures.json("search.json") as! [[String: Any]]
        XCTAssertGreaterThanOrEqual(rows.count, 10)
        var worstScore = 0.0
        for r in rows {
            let name = r["name"] as! String
            let raw = try JSONDecoder().decode([String: JSONValue].self, from: JSONSerialization.data(withJSONObject: r["plan"]!))
            let plan = Plan.normalize(raw)
            let expectedPlan = try JSONDecoder().decode([String: JSONValue].self, from: JSONSerialization.data(withJSONObject: r["normalized"]!))
            XCTAssertEqual(plan.json, expectedPlan, "\(name): normalize")
            let got = try lib.rank(plan, k: 600, captions: r["captions"] as! Bool, prefixLast: (r["prefix_last"] as? Bool) ?? false, vectors: vectors)
            let ids = r["ids"] as! [String], scores = r["scores"] as! [Double]
            // scores belong to the photos in order; screenshots that joined the strong matches have none
            let pyPhotos = ids.filter { lib.pos[$0] != nil }, swPhotos = got.ids.filter { lib.pos[$0] != nil }
            let a = Agreement(expected: pyPhotos, expectedScores: scores, got: swPhotos, gotScores: got.scores, top: 50)
            let full = ids == got.ids
            let all = Agreement(expected: pyPhotos, expectedScores: scores, got: swPhotos, gotScores: got.scores, top: 600)
            if !full { Fixtures.report("search \(name): all 600: \(all.orderMismatches) positions differ, \(all.unexplained) by more than 1e-4") }
            Fixtures.report(String(format: "search %-16@ total %5d/%5d strong %3d/%3d  top50 mismatches %d (unexplained %d)  max score diff %.2e  all 600 identical %@",
                                   name, got.total, r["total"] as! Int, got.strong, r["strong"] as! Int, a.orderMismatches, a.unexplained, a.maxScoreDiff, full ? "yes" : "no"))
            XCTAssertEqual(got.total, r["total"] as! Int, name)
            XCTAssertEqual(got.strong, r["strong"] as! Int, name)
            XCTAssertEqual(got.avoided, r["avoided"] as! Int, name)
            XCTAssertEqual(got.unmatchedPlaces, r["unmatched"] as! [String], name)
            XCTAssertEqual(Array(got.ids.prefix(50)).filter { lib.pos[$0] == nil }, Array(ids.prefix(50)).filter { lib.pos[$0] == nil }, "\(name): screenshots")
            XCTAssertEqual(a.unexplained, 0, "\(name): top-50 order")
            XCTAssertLessThan(a.maxScoreDiff, 1e-4, name)
            worstScore = max(worstScore, a.maxScoreDiff)
            let seek = r["seek"] as! [String: Double]
            let seekSame = seek.filter { got.seek[$0.key] == $0.value }.count
            if seek.count > 0 { Fixtures.report("search \(name): seek same for \(seekSame)/\(seek.count) videos") }
        }
        Fixtures.report(String(format: "search: %d plans, worst score diff %.2e", rows.count, worstScore))
    }

    func testChatSearch() throws {
        let (store, lib, vectors) = try Fixtures.shared()
        _ = lib
        let rows = try Fixtures.json("chat-search.json") as! [[String: Any]]
        for r in rows {
            let a = r["args"] as! [String: Any]
            var q = Search.Query()
            q.text = a["text"] as? String
            q.dateFrom = a["date_from"] as? String; q.dateTo = a["date_to"] as? String
            q.person = a["person"] as? String; q.label = a["label"] as? String; q.place = a["place"] as? String
            q.favorite = a["favorite"] as? Bool; q.kind = a["kind"] as? String
            q.minTastePct = a["min_taste_pct"] as? Double
            q.includeScreenshots = (a["include_screenshots"] as? Bool) ?? false
            q.sort = Search.Sort(rawValue: (a["sort"] as? String) ?? "auto")!
            q.limit = (a["limit"] as? Int) ?? 200
            if let n = a["near"] as? [String: Any] { q.near = (n["lat"] as! Double, n["lon"] as! Double, n["km"] as? Double) }
            let got = try Search.search(store, q, vectors: vectors)
            let want = r["uuids"] as! [String]
            let same = zip(got.uuids, want).filter { $0 == $1 }.count
            if same < want.count {
                // where the order differs, how far apart are the two photos' relevance (Swift's)?
                let gap = zip(got.uuids, want).filter { $0 != $1 }.map { abs((got.relevance[got.uuids.firstIndex(of: $0)!]) - (got.relevance[got.uuids.firstIndex(of: $1) ?? 0])) }.max() ?? 0
                Fixtures.report("chat-search \(r["name"]!): order differs where relevance differs by at most \(gap)")
            }
            Fixtures.report("chat-search \(r["name"]!): count \(got.count)/\(r["count"]!), \(same)/\(want.count) in the same place")
            XCTAssertEqual(got.count, r["count"] as! Int, r["name"] as! String)
            XCTAssertEqual(Array(got.uuids.prefix(50)), Array(want.prefix(50)), r["name"] as! String)
        }
    }

    func testSets() throws {
        let (store, lib, _) = try Fixtures.shared()
        let j = try Fixtures.json("sets.json") as! [String: Any]
        let now = j["now"] as! Double
        let rows = j["sets"] as! [[String: Any]]
        XCTAssertGreaterThanOrEqual(rows.count, 5)
        for r in rows {
            let name = r["name"] as! String
            let pos = r["positives"] as! [String], neg = r["negatives"] as! [String]
            let got = Sets.moreLike(lib, positives: pos, negatives: neg, limit: 300)
            let want = r["uuids"] as! [String]
            let a = Agreement(expected: want, expectedScores: r["scores"] as! [Double], got: got.uuids, gotScores: got.scores, top: 50)
            let all = Agreement(expected: want, expectedScores: r["scores"] as! [Double], got: got.uuids, gotScores: got.scores, top: 300)
            if got.uuids != want { Fixtures.report("set \(name): all 300: \(all.orderMismatches) positions differ, \(all.unexplained) by more than 1e-4") }
            let like = try Sets.suggestLike(store, lib, positives: pos, now: now)
            let wantLike = r["suggest_like"] as! [String]
            Fixtures.report(String(format: "set %-16@ %4d photos, %2d turned down: top50 mismatches %d (unexplained %d), max score diff %.2e, all %d identical %@, strong %d/%d; suggest-like %d/%d identical",
                                   name, pos.count, neg.count, a.orderMismatches, a.unexplained, a.maxScoreDiff, want.count, got.uuids == want ? "yes" : "no",
                                   got.strong, r["strong"] as! Int, zip(like, wantLike).filter { $0 == $1 }.count, wantLike.count))
            XCTAssertEqual(got.error != nil, r["error"] is String, name)
            XCTAssertEqual(a.unexplained, 0, name)
            XCTAssertLessThan(a.maxScoreDiff, 1e-4, name)
            XCTAssertEqual(got.strong, r["strong"] as! Int, name)
            XCTAssertEqual(Array(like.prefix(50)), Array(wantLike.prefix(50)), "\(name): suggest like")
        }
    }

    func testSuggestLenses() throws {
        let (store, _, vectors) = try Fixtures.shared()
        let j = try Fixtures.json("suggest.json") as! [String: Any]
        let now = j["now"] as! Double
        for r in j["runs"] as! [[String: Any]] {
            let a = r["args"] as! [String: Any]
            let got = try Suggest.suggest(store, lens: a["lens"] as! String, prompt: a["prompt"] as? String, now: now, vectors: vectors)
            let want = r["uuids"] as! [String]
            let same = zip(got.uuids, want).filter { $0 == $1 }.count
            Fixtures.report("suggest \(a["prompt"] != nil ? "prompt" : a["lens"] as! String): \(got.uuids.count)/\(want.count) photos, \(same) in the same place, top-300 same set \(Set(got.uuids.prefix(300)) == Set(want.prefix(300)))")
            XCTAssertEqual(got.uuids.count, want.count)
            XCTAssertEqual(Set(got.uuids.prefix(300)), Set(want.prefix(300)))
            XCTAssertEqual(Array(got.uuids.prefix(50)), Array(want.prefix(50)))
        }
    }

    /// living.next_pair: the candidates it draws from (the 40 closest), how many there are, and the picks so far.
    func testThisOrThatCandidates() throws {
        let (store, _, _) = try Fixtures.shared()
        let j = try Fixtures.json("pairs.json") as! [String: Any]
        let now = j["now"] as! Double
        for r in j["runs"] as! [[String: Any]] {
            let days = r["days"] as! Int
            let (cands, done) = try ThisOrThat.candidates(store, days: days, now: now)
            let want = (r["drawn"] as! [[Any]]).map { ThisOrThat.Candidate(gap: $0[0] as! Double, a: $0[1] as! String, b: $0[2] as! String) }
            let got = Array(cands.prefix(ThisOrThat.drawFrom))
            let same = zip(got, want).filter { $0 == $1 }.count
            let remaining = r["remaining"] as? Int ?? 0
            Fixtures.report("this-or-that \(days) days: \(cands.count)/\(remaining) candidates, \(same)/\(want.count) of the closest identical (ids and gap), \(done)/\(r["done"] as? Int ?? done) picks so far")
            XCTAssertEqual(got, want, "\(days) days")
            if let rem = r["remaining"] as? Int { XCTAssertEqual(cands.count, rem); XCTAssertEqual(done, r["done"] as! Int) }
            else { XCTAssertTrue(cands.isEmpty) }
            // Python's pick with random() = 0.9 keeps the sides; choice() was given the list and returned its first
            if let pair = r["pair"] as? [String], let first = cands.first { XCTAssertEqual(pair, [first.a, first.b]) }
        }
    }

    func testQualityBestFirst() throws {
        let (store, _, _) = try Fixtures.shared()
        let j = try Fixtures.json("quality.json") as! [String: Any]
        let got = try Quality.bestFirst(store, j["uuids"] as! [String])
        let want = j["best_first"] as! [[String: Any]]
        XCTAssertEqual(got.map(\.uuid), want.map { $0["uuid"] as! String })
        let d = zip(got, want).map { abs($0.score - ($1["score"] as! Double)) }.max() ?? 0
        Fixtures.report("quality best-first: \(got.count) photos, max score diff \(d)")
        XCTAssertLessThan(d, 1e-9)
        XCTAssertEqual(Quality.libraryStrength(store), j["strength"] as! Double)
    }

    func testTasteRank() throws {
        let (store, _, vectors) = try Fixtures.shared()
        let j = try Fixtures.json("taste.json") as! [String: Any]
        let s = try Taste.rank(store, vectors: vectors)
        compareTaste(s, j, label: "taste")

        let groups = try Taste.duplicateGroups(store)
        let py = Self.column(j, "dup_group")
        let same = groups.filter { py[$0.key] == Double($0.value) }.count
        Fixtures.report("taste dup_group: \(same)/\(py.count) the same")
        XCTAssertEqual(same, py.count)
    }

    /// The keeper with "Both are good" answers: the same answers on a copy of the index, then the rank op.
    func testTasteRankWithApprovedPairs() throws {
        let (_, _, vectors) = try Fixtures.shared()
        let j = try Fixtures.json("taste-approved.json") as! [String: Any]
        let store = try Fixtures.scratchCopy()
        try replayAnswers(store, try Fixtures.json("pairs-feedback.json") as! [String: Any])
        for p in j["approved"] as! [[String]] { try ThisOrThat.approve(store, p) }
        let s = try Taste.rank(store, vectors: vectors)
        compareTaste(s, j, label: "taste+approved")
        XCTAssertEqual(try Quality.keeperExamples(store).count, j["examples"] as! Int)
        XCTAssertEqual(Quality.libraryStrength(store), j["strength"] as! Double, accuracy: 1e-12)
        Fixtures.report("taste+approved: \(j["examples"]!) keeper examples, strength \(Quality.libraryStrength(store))/\(j["strength"]!)")
    }

    /// The rank op on an index with no embedded photos: no scores written, near-duplicate groups still.
    func testRankWithVideosOnly() throws {
        let (_, _, vectors) = try Fixtures.shared()
        let j = try Fixtures.json("rank-videos-only.json") as! [String: Any]
        let store = try Fixtures.scratchCopy()
        try store.db.exec("DELETE FROM embeddings WHERE uuid IN (SELECT uuid FROM assets WHERE kind = 0)")
        let s = try Taste.rankAndWrite(store, vectors: vectors)
        XCTAssertEqual(s.ids.count, (j["summary"] as! [String: Any])["ranked"] as! Int)
        var mine: [String: Int] = [:]
        try store.db.each("SELECT uuid, dup_group FROM assets") { c in if let u = c.string(0), let g = c.int(1) { mine[u] = g } }
        let py = j["dup_group"] as! [String: Any]
        let same = py.filter { u, g in (g as? Int).map { mine[u] == $0 } ?? (mine[u] == nil) }.count
        let scored = store.db.scalarInt("SELECT COUNT(*) FROM assets WHERE taste IS NOT NULL OR suggest IS NOT NULL")
        Fixtures.report("rank videos only: \(s.ids.count) photos ranked, dup_group \(same)/\(py.count) the same, \(scored)/\(j["scored"]!) rows keep scores")
        XCTAssertEqual(same, py.count)
        XCTAssertEqual(scored, j["scored"] as! Int)
    }

    static func column(_ j: [String: Any], _ name: String) -> [String: Double] {
        let cols = j["columns"] as! [String], rows = j["rows"] as! [[Any]]
        let k = cols.firstIndex(of: name)!
        var out: [String: Double] = [:]
        for r in rows { if let v = r[k] as? Double { out[r[0] as! String] = v } else if let v = r[k] as? Int { out[r[0] as! String] = Double(v) } }
        return out
    }

    /// Scores against a taste fixture: weights, counts, and every column within 1e-3 with the same top 300.
    private func compareTaste(_ s: Taste.Scores, _ j: [String: Any], label: String) {
        let w = j["weights"] as! [String: Double]
        XCTAssertEqual(s.weights, Quality.Weights(beauty: w["beauty"]!, keeper: w["keeper"]!, quality: w["quality"]!), label)
        let summary = j["summary"] as! [String: Any]
        XCTAssertEqual(s.ids.count, summary["ranked"] as! Int, label)
        XCTAssertEqual(s.hearts, summary["hearts"] as! Int, label)
        XCTAssertEqual(s.keeper != nil, summary["keeper"] as! Bool, label)
        func compare(_ name: String, _ mine: [Double]?, top: Bool) {
            let py = Self.column(j, name)
            guard let mine else { XCTAssertTrue(py.isEmpty, "\(label) \(name)"); return }
            var d = 0.0, missing = 0
            for (i, u) in s.ids.enumerated() {
                guard let p = py[u] else { if mine[i].isFinite { missing += 1 }; continue }
                d = max(d, abs(p - mine[i]))
            }
            var line = String(format: "%@ %-12@ %d photos, max diff %.2e", label, name, py.count, d)
            if top {
                let mineTop = Set(Stats.descending(mine.map { $0.isNaN ? -.infinity : $0 }).prefix(300).map { s.ids[$0] })
                let pyTop = Set(py.sorted { $0.value > $1.value }.prefix(300).map(\.key))
                line += ", top 300 same set \(mineTop == pyTop) (\(mineTop.intersection(pyTop).count))"
                XCTAssertEqual(mineTop, pyTop, "\(label) \(name)")
            }
            Fixtures.report(line)
            XCTAssertEqual(missing, 0, "\(label) \(name)")
            XCTAssertLessThan(d, 1e-3, "\(label) \(name)")
        }
        compare("taste", s.keeper, top: true)
        compare("taste_pct", s.keeperPct, top: false)
        compare("beauty", s.beauty, top: true)
        compare("suggest", s.suggest, top: true)
        compare("suggest_pct", s.suggestPct, top: false)
    }

    /// The This or That answers core-fixtures.py made, in its order, through Core's own calls.
    private func replayAnswers(_ store: IndexStore, _ j: [String: Any]) throws {
        let now = j["now"] as! Double
        for st in j["steps"] as! [[String: Any]] {
            let us = st["uuids"] as! [String], ctx = st["context"] as? String
            switch st["step"] as! String {
            case "reject": try Feedback.reject(store, us, context: ctx!, now: now)
            case "undo": try Feedback.undoReject(store, us, context: ctx!, now: now)
            case "approve": XCTAssertEqual(try ThisOrThat.approve(store, us, now: now), st["ok"] as! Bool)
            default: XCTFail("unknown step")
            }
        }
    }

    /// next_pair after "Neither is good", a lens's "Not this one", "Both are good" and a turn-down taken back.
    func testThisOrThatAfterAnswers() throws {
        let j = try Fixtures.json("pairs-feedback.json") as! [String: Any]
        let store = try Fixtures.scratchCopy()
        try replayAnswers(store, j)
        let now = j["now"] as! Double
        for r in j["runs"] as! [[String: Any]] {
            let days = r["days"] as! Int
            let (cands, done) = try ThisOrThat.candidates(store, days: days, now: now)
            let want = (r["drawn"] as! [[Any]]).map { ThisOrThat.Candidate(gap: $0[0] as! Double, a: $0[1] as! String, b: $0[2] as! String) }
            let got = Array(cands.prefix(ThisOrThat.drawFrom))
            Fixtures.report("this-or-that after answers \(days) days: \(cands.count)/\(r["remaining"] as? Int ?? 0) candidates, \(zip(got, want).filter { $0 == $1 }.count)/\(want.count) of the closest identical")
            XCTAssertEqual(got, want, "\(days) days")
            if let rem = r["remaining"] as? Int { XCTAssertEqual(cands.count, rem); XCTAssertEqual(done, r["done"] as! Int) }
            else { XCTAssertTrue(cands.isEmpty) }
        }
        XCTAssertEqual(try Quality.keeperExamples(store).count, j["examples"] as! Int)
        XCTAssertEqual(Quality.libraryStrength(store), j["strength"] as! Double, accuracy: 1e-12)
    }

    func testDupes() throws {
        let (store, _, _) = try Fixtures.shared()
        let j = try Fixtures.json("dupes.json") as! [String: [String: Any]]
        for kind in ["duplicates", "similar"] {
            let got = try Dupes.find(store, kind: kind)
            let want = j[kind]!["groups"] as! [[String: Any]]
            let counts = j[kind]!["counts"] as! [String: Int]
            let same = zip(got.groups, want).filter { $0.uuids == $1["uuids"] as! [String] && $0.keep == $1["keep"] as! String }.count
            Fixtures.report("dupes \(kind): \(got.groups.count)/\(want.count) groups, \(same) identical (members and keeper)")
            XCTAssertEqual(got.duplicates, counts["duplicates"]); XCTAssertEqual(got.duplicateExtras, counts["duplicate_extras"])
            XCTAssertEqual(got.similar, counts["similar"]); XCTAssertEqual(got.similarExtras, counts["similar_extras"])
            XCTAssertEqual(same, want.count, kind)
        }
    }

    /// Duplicates after core-fixtures.py made some copies frames of one burst and one copy in others a video.
    func testDupesWithBurstsAndVideos() throws {
        let j = try Fixtures.json("dupes-edited.json") as! [String: Any]
        let store = try Fixtures.scratchCopy()
        let edits = j["edits"] as! [[String: Any]]
        try store.db.transaction {
            for e in edits {
                if let b = e["burst"] as? String { _ = try store.db.run("UPDATE assets SET burst = ? WHERE uuid = ?", b, e["uuid"] as! String) }
                if let k = e["kind"] as? Int { _ = try store.db.run("UPDATE assets SET kind = ? WHERE uuid = ?", k, e["uuid"] as! String) }
            }
        }
        for kind in ["duplicates", "similar"] {
            let got = try Dupes.find(store, kind: kind)
            let want = (j[kind] as! [String: Any])["groups"] as! [[String: Any]]
            let counts = (j[kind] as! [String: Any])["counts"] as! [String: Int]
            let same = zip(got.groups, want).filter { $0.uuids == $1["uuids"] as! [String] && $0.keep == $1["keep"] as! String }.count
            Fixtures.report("dupes with bursts and videos (\(edits.count) edits) \(kind): \(got.groups.count)/\(want.count) groups, \(same) identical")
            XCTAssertEqual(got.duplicates, counts["duplicates"]); XCTAssertEqual(got.duplicateExtras, counts["duplicate_extras"])
            XCTAssertEqual(got.similar, counts["similar"]); XCTAssertEqual(got.similarExtras, counts["similar_extras"])
            XCTAssertEqual(same, want.count, kind)
        }
    }

    /// Daily esoji: digest.py's daily window and hearts on the same index, at the moments core-fixtures.py chose (today,
    /// the busiest days as first digests, and one after a ten-day-old digest, the seven-day cap).
    func testDailyDigestHearts() throws {
        let (store, _, _) = try Fixtures.shared()
        let j = try Fixtures.json("digest.json") as! [String: Any]
        let cases = j["cases"] as! [[String: Any]]
        var identical = 0, hearts = 0
        for c in cases {
            let now = c["now"] as! Double, period = c["period"] as! String
            var s = store
            if let p = c["previous"] as? [String: Any] {
                s = try Fixtures.scratchCopy()
                try s.db.exec("DELETE FROM digests")
                let until = p["until"] as! Double
                try s.db.run("INSERT INTO digests(kind, period, since, until, sections, counts, created) VALUES ('daily', ?, ?, ?, '{}', '{}', ?)",
                             p["period"] as! String, until - 86400, until, until)
            }
            let got = try Digest.build(s, period: period, now: now)
            let want = c["hearts"] as! [String]
            XCTAssertEqual(got.since, c["since"] as! Double, accuracy: 1e-6)
            XCTAssertEqual(got.until, c["until"] as! Double, accuracy: 1e-6)
            XCTAssertEqual(got.hearts, want, "\(Int((got.until - got.since) / 3600)) h window")
            if got.hearts == want { identical += 1 }
            hearts += want.count
        }
        Fixtures.report("daily digest: \(identical)/\(cases.count) windows with identical hearts (\(hearts) photos in all)")
    }

    /// The Mac's index opens as is: the schema runs on it without error and adds nothing it already has.
    func testMacIndexOpensAsIs() throws {
        let src = try Fixtures.require("index.sqlite")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-core-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let copy = tmp.appendingPathComponent("index.sqlite")
        try FileManager.default.copyItem(at: src, to: copy)        // a clone on APFS: instant
        let before = try IndexStore(path: copy, readOnly: true).db.columns("assets")
        let store = try IndexStore(path: copy)
        XCTAssertEqual(store.db.columns("assets"), before)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM embeddings"), try IndexStore(path: src, readOnly: true).db.scalarInt("SELECT COUNT(*) FROM embeddings"))
    }
}
