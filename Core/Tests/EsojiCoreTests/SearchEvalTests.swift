import Foundation
import XCTest
@testable import EsojiCore

/// The search benchmark's fast layer (scripts/search-eval/README.md): the eval simulator's finished index and the query
/// vectors it recorded, replayed through the instant path (Understand.quickPlan with the benchmark's pinned day) and
/// SearchLibrary.rank, so a ranking change can be measured in seconds without the simulator. Public COCO photos only.
/// Skips when the cache (~/Library/Caches/esoji-search-eval, or ESOJI_SEARCH_EVAL_CACHE) has no finished run.
///
/// Writes core-results.json (the replayed rankings, in results.json's format) and margins.json (each photo's
/// similarity to the query minus its similarity to the generic "a photo" texts: what the strong-match bar compares,
/// for score.py's sweep). It checks that the replay ranks as the simulator did.
///
/// Place queries replay without network: the simulator recorded Apple Maps' answer for each place name it looked up
/// (results.json "places"), and the instant path applies the recorded answer as the app applied the live one.
final class SearchEvalTests: XCTestCase {
    static var cache: URL {
        if let d = ProcessInfo.processInfo.environment["ESOJI_SEARCH_EVAL_CACHE"] { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/esoji-search-eval")
    }
    static let queriesFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../scripts/search-eval/queries.json").standardized

    func testReplayBenchmark() throws {
        let c = Self.cache
        let need = ["index.sqlite", "results.json", "vectors.json"].map { c.appendingPathComponent($0) }
        try XCTSkipUnless(need.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                          "no finished search benchmark in \(c.path) (run scripts/search-eval/run.sh)")
        let t0 = Date()
        let queries = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.queriesFile)) as! [String: Any]
        let parts = (queries["today"] as! String).split(separator: "-").map { Int($0)! }
        let today = Understand.Day(parts[0], parts[1], parts[2])
        let results = try JSONSerialization.jsonObject(with: Data(contentsOf: need[1])) as! [String: Any]
        let raw = try JSONDecoder().decode([String: [Float]].self, from: Data(contentsOf: need[2]))
        let vectors = TextVectors(raw)
        let store = try IndexStore(path: need[0], readOnly: true)
        let lib = try SearchLibrary(store: store, screenshotPictures: true)     // as the phone's LibraryIndex opens it
        let generic = lib.mat.dot(vectors.mean(Engine.generic))

        func ranked(_ plan: Plan) -> Ranked? {
            guard lib.textsNeeded(plan).allSatisfy({ vectors.byText[$0] != nil }) else { return nil }
            return try? lib.rank(plan, k: 600, vectors: vectors)
        }
        func row(_ id: String, _ q: String, _ plan: Plan, _ r: Ranked) -> [String: Any] {
            ["id": id, "q": q, "plan": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(plan.json))) ?? [:],
             "ids": r.ids, "scores": r.scores, "strong": r.strong, "total": r.total, "unmatched_near": r.unmatchedNear]
        }
        func sameTop10(_ a: [String], _ b: [String]) -> Bool { Array(a.prefix(10)) == Array(b.prefix(10)) }

        // Apple Maps' answers, as the simulator recorded them (none when its setting was off).
        var answers: [String: PlaceSearch.Answer] = [:]
        for (k, v) in (results["places"] as? [String: [String: Any]]) ?? [:] where v["status"] as? String == "found" {
            if let lat = v["lat"] as? Double, let lon = v["lon"] as? Double, let km = v["km"] as? Double {
                answers[k] = PlaceSearch.Answer(lat: lat, lon: lon, km: km, name: v["display"] as? String ?? k)
            }
        }
        var placeReplayed = 0

        // Instant path, as the simulator ran it.
        let sim = Dictionary(uniqueKeysWithValues: (results["instant"] as! [[String: Any]]).map { ($0["id"] as! String, $0) })
        var instant: [[String: Any]] = [], margins: [String: [String: Double]] = [:]
        var compared = 0, same = 0, missing = 0
        for q in queries["queries"] as! [[String: Any]] {
            let id = q["id"] as! String, text = q["q"] as! String
            var plan = Plan.normalize(Understand.quickPlan(lib, text, today: today))
            var r = ranked(plan)
            // as the app's SearchPipeline: a found place filters; with no photo near it, the words as typed
            if let name = PlaceSearch.names(in: text, people: Array(lib.personNames.keys)).first,
               let a = answers[PlaceSearch.key(name)] {
                placeReplayed += 1
                let placed = PlaceSearch.applying(a, place: name, to: plan)
                if let p = ranked(placed) {
                    if p.unmatchedNear { r?.unmatchedNear = true } else { plan = placed; r = p }
                }
            }
            guard let r else { missing += 1; continue }
            instant.append(row(id, text, plan, r))
            if let s = sim[id], let ids = s["ids"] as? [String] {
                compared += 1
                if sameTop10(ids, r.ids) { same += 1 } else { print("SEARCHEVAL instant differs from the simulator: \(id)") }
            }
            if let t = plan.gateText ?? plan.text {
                let sim = lib.mat.dot(vectors[t])
                var m: [String: Double] = [:]
                for (i, u) in lib.ids.enumerated() { m[u] = ((Double(sim[i]) - Double(generic[i])) * 1e4).rounded() / 1e4 }
                margins[id] = m
            }
        }

        // Refined: the simulator's final plans, replayed.
        var rCompared = 0, rSame = 0
        var refined: [[[String: Any]]] = []
        for rows in (results["refined"] as? [[[String: Any]]]) ?? [] {
            var out: [[String: Any]] = []
            for s in rows {
                guard let p = s["plan"] as? [String: Any], let ids = s["ids"] as? [String],
                      let data = try? JSONSerialization.data(withJSONObject: p),
                      let pj = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { continue }
                let plan = Plan.normalize(pj)
                guard let r = ranked(plan) else { continue }
                rCompared += 1
                if sameTop10(ids, r.ids) { rSame += 1 } else { print("SEARCHEVAL refined replay differs: \(s["id"] ?? "")") }
                out.append(row(s["id"] as! String, s["q"] as! String, plan, r))
            }
            refined.append(out)
        }

        let summary: [String: Any] = ["instant": instant, "refined": refined, "assets": results["assets"] ?? [:],
                                      "instant_compared": compared, "instant_same_top10": same,
                                      "refined_compared": rCompared, "refined_same_top10": rSame, "missing_vectors": missing,
                                      "place_replayed": placeReplayed, "places": results["places"] ?? [:]]
        try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]).write(to: c.appendingPathComponent("core-results.json"))
        try JSONSerialization.data(withJSONObject: margins, options: [.sortedKeys]).write(to: c.appendingPathComponent("margins.json"))
        print(String(format: "SEARCHEVAL %d photos, %d queries replayed in %.2f s: instant top 10 same as the simulator %d/%d, refined %d/%d, %d without vectors, %d with a recorded Apple Maps answer",
                     lib.ids.count, instant.count, Date().timeIntervalSince(t0), same, compared, rSame, rCompared, missing, placeReplayed))
        XCTAssertEqual(missing, 0, "the simulator run didn't record every query vector")
        XCTAssertGreaterThanOrEqual(Double(same), 0.95 * Double(compared), "the replay should rank as the simulator did")
    }
}
