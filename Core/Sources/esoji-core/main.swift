// esoji-core: run EsojiCore's ranking against an index, for debugging. Opens the index read-only and never writes.
// Text needs vectors from the model, which isn't here: pass --vectors <json {text: [floats]}> (core-fixtures.py
// writes one, texts.json).
#if os(macOS)
import EsojiCore
import Foundation

let usage = """
usage: esoji-core <command> --index PATH [--vectors texts.json] [options]
  stats                              what the index holds
  search --plan '<json>' [--k N]     the plan engine (searcheval/engine.py)
  chat-search --text T [--near lat,lon,km] [--limit N]   the chat's search (search.py)
  like --ids a,b,c [--not d,e]       Find More Like These (sets.py)
  suggest [--lens nature] [--prompt T]   Suggested Hearts (suggest.py)
  taste [--top N]                    keeper, beauty and suggestion scores (worker.py rank, not written)
  dupes [--kind duplicates|similar]  duplicate groups (dupes.py)
"""

let argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else { print(usage); exit(2) }
let args = Array(argv.dropFirst())
@MainActor func opt(_ name: String) -> String? {
    guard let i = args.firstIndex(of: "--\(name)"), i + 1 < args.count else { return nil }
    return args[i + 1]
}
func fail(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }

guard let indexPath = opt("index") else { fail(usage) }
let store: IndexStore
do { store = try IndexStore(path: URL(fileURLWithPath: indexPath), readOnly: true) } catch { fail("\(error)") }
let vectors: TextVectors = {
    guard let p = opt("vectors") else { return TextVectors() }
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
          let j = try? JSONDecoder().decode([String: [Float]].self, from: d) else { fail("can't read \(p)") }
    return TextVectors(j)
}()
@MainActor func need(_ texts: [String]) {
    let missing = texts.filter { vectors.byText[$0] == nil }
    if !missing.isEmpty { fail("no vectors for: \(missing.joined(separator: " | ")) (add them to --vectors)") }
}
func show(_ ids: [String], _ scores: [Double]? = nil) {
    for (i, u) in ids.enumerated() {
        print(scores.flatMap { i < $0.count ? String(format: "%3d  %@  %.5f", i + 1, u, $0[i]) : nil } ?? String(format: "%3d  %@", i + 1, u))
    }
}
let t0 = Date()

do {
    switch command {
    case "stats":
        for t in ["assets", "embeddings", "captions", "ocr", "segments", "video_stats", "pairs", "feedback", "sets"] {
            print(t, store.db.scalarInt("SELECT COUNT(*) FROM \(t)"))
        }
        let lib = try SearchLibrary(store: store)
        print("library", lib.ids.count, "screenshots with text", lib.shots.count, "keeper strength", lib.keeperStrength)
    case "search":
        guard let s = opt("plan"), let d = s.data(using: .utf8) else { fail("--plan '<json>'") }
        let plan = Plan.normalize(try JSONDecoder().decode([String: JSONValue].self, from: d))
        let lib = try SearchLibrary(store: store)
        need(lib.textsNeeded(plan))
        let r = try lib.rank(plan, k: Int(opt("k") ?? "50") ?? 50, vectors: vectors)
        print("total \(r.total), strong \(r.strong), avoided \(r.avoided)")
        show(r.ids, r.scores)
    case "chat-search":
        var q = Search.Query()
        q.text = opt("text"); q.limit = Int(opt("limit") ?? "50") ?? 50
        if let n = opt("near")?.split(separator: ",").compactMap({ Double($0) }), n.count >= 2 { q.near = (n[0], n[1], n.count > 2 ? n[2] : nil) }
        need(q.text.map { [$0] } ?? [])
        let r = try Search.search(store, q, vectors: vectors)
        print("count \(r.count)")
        show(r.uuids, r.relevance)
    case "like":
        let ids = (opt("ids") ?? "").split(separator: ",").map(String.init)
        let neg = (opt("not") ?? "").split(separator: ",").map(String.init)
        let r = Sets.moreLike(try SearchLibrary(store: store), positives: ids, negatives: neg, limit: 50)
        print("set \(r.set), turned down \(r.turnedDown), strong \(r.strong)", r.error ?? "")
        show(r.uuids, r.scores)
    case "suggest":
        let lens = opt("lens") ?? "nature", prompt = opt("prompt")
        need(Suggest.textsNeeded(lens: lens, prompt: prompt))
        let r = try Suggest.suggest(store, lens: lens, prompt: prompt, vectors: vectors)
        show(Array(r.uuids.prefix(50)))
    case "taste":
        need(Taste.beautyPositive + Taste.beautyNegative)
        let s = try Taste.rank(store, vectors: vectors)
        print("photos \(s.ids.count), hearts \(s.hearts), keeper \(s.keeper != nil), weights \(s.weights)")
        let top = Array(s.suggest.indices.sorted { (s.suggest[$0].isNaN ? -1e9 : s.suggest[$0]) > (s.suggest[$1].isNaN ? -1e9 : s.suggest[$1]) }.prefix(Int(opt("top") ?? "30") ?? 30))
        show(top.map { s.ids[$0] }, top.map { s.suggest[$0] })
    case "dupes":
        let r = try Dupes.find(store, kind: opt("kind") ?? "duplicates")
        print("duplicates \(r.duplicates) (+\(r.duplicateExtras)), similar \(r.similar) (+\(r.similarExtras))")
        for g in r.groups.prefix(20) { print(g.keep, g.uuids.count) }
    default:
        fail(usage)
    }
} catch {
    fail("\(error)")
}
FileHandle.standardError.write(String(format: "%.2fs\n", Date().timeIntervalSince(t0)).data(using: .utf8)!)
#endif
