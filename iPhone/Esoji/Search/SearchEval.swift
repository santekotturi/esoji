import EsojiCore
import Foundation
import Photos

/// The search benchmark (scripts/search-eval/README.md). Started by a launch argument, never from the screen:
///
///     xcrun simctl launch <sim> com.santekotturi.esoji -searchEval queries.json [-searchEvalRuns 3]
///
/// It indexes every photo (as a foreground run does), then runs each query of `Documents/search-eval/<file>` through
/// SearchPipeline, the search screen's own code: once on the instant path (deterministic), then `runs` times with
/// Apple Intelligence's refinement (the model isn't deterministic). Results go to `Documents/search-eval/results.json`
/// and the query vectors to `vectors.json`; `done.json` is written last.
///
/// Places, three ways: each query that names a place runs with Settings › Places as the simulator has it (run.sh turns
/// it on with `-placeLookup YES`, so Apple Maps is asked live; the answers go to results.json's "places" for the Mac
/// replay) and again as with the setting off (`instant_off`, `refined_off`: no lookup, no place filter).
///
/// Read-only: it reads PhotoKit (each photo's original filename, to map results back to the benchmark's photos) and the
/// index, and writes only those files. It never favorites, adds to an album or changes Photos, and it doesn't save
/// the model's plans or place answers in the index (search_plans, meta), so every run asks the model and Apple Maps
/// again.
@MainActor
enum SearchEval {
    static var requestedFile: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-searchEval"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var dir: URL { URL.documentsDirectory.appending(path: "search-eval") }

    struct Query: Decodable { var id: String; var q: String }
    struct Input: Decodable { var today: String; var queries: [Query]; var refine_runs: Int? }

    static func run(_ file: String) async {
        let app = AppModel.shared
        let t0 = Date()
        var out: [String: Any] = ["started": ISO8601DateFormatter().string(from: t0)]
        func finish(_ error: String? = nil) {
            if let error { out["error"] = error }
            out["seconds"] = Date().timeIntervalSince(t0)
            write(out, "results.json")
            write(["ok": error == nil, "error": error as Any], "done.json")
        }
        try? FileManager.default.removeItem(at: dir.appending(path: "done.json"))
        guard let data = try? Data(contentsOf: dir.appending(path: file)),
              let input = try? JSONDecoder().decode(Input.self, from: data),
              let today = day(input.today) else { return finish("can't read \(file) in Documents/search-eval") }
        let runs = argInt("-searchEvalRuns") ?? input.refine_runs ?? 3

        // 1. Every photo indexed, with the app's own embedder.
        let i0 = Date()
        let indexed = await app.indexEverythingForEval()
        guard let index = app.index, let model = app.embedder, indexed > 0 else {
            return finish("no index (phase \(app.phase), index \(app.indexState))")
        }
        let embedder = QueryEmbedder(embedder: model)
        do { _ = try await index.library(fresh: true) } catch { return finish("library: \(error)") }
        out["index_seconds"] = Date().timeIntervalSince(i0)
        out["indexed"] = indexed
        out["embedder"] = model.signature
        out["assets"] = filenames()
        out["today"] = input.today
        #if targetEnvironment(simulator)
        out["simulator"] = true
        #else
        out["simulator"] = false
        #endif
        let counts = await index.counts()
        out["quality_scored"] = counts.qualityDone
        out["ranked"] = counts.ranked

        var vectors: [String: [Float]] = [:]
        func keep(_ plan: Plan) async {
            if let v = try? await index.queryVectors(plan, embedder: embedder) { vectors.merge(v) { a, _ in a } }
        }

        // Places: each name asked once per run (no index cache), as the setting has it.
        out["place_lookup"] = PlaceLookup.enabled
        let people = await index.personNames()
        var places: [String: PlaceStatus] = [:]
        func resolve(_ name: String?) async -> PlaceStatus? {
            guard let name else { return nil }
            let k = PlaceSearch.key(name)
            if let s = places[k] { return s }
            let s = await PlaceResolver.resolve(name, index: nil)
            places[k] = s
            return s
        }

        // 2. Instant path.
        var instant: [[String: Any]] = [], instantOff: [[String: Any]] = []
        var quicks: [String: [String: JSONValue]] = [:]
        for q in input.queries {
            do {
                let name = SearchPipeline.placeName(q.q, planned: nil, people: people)
                let place = await resolve(name)
                let (quick, step) = try await SearchPipeline.instant(q.q, index: index, embedder: embedder, place: place, today: today)
                quicks[q.id] = quick
                await keep(step.plan)
                instant.append(row(q, step) + ["quick": json(quick)])
                if let name {
                    let (_, off) = try await SearchPipeline.instant(q.q, index: index, embedder: embedder, place: .off(name), today: today)
                    await keep(off.plan)
                    instantOff.append(row(q, off))
                }
            } catch {
                instant.append(["id": q.id, "q": q.q, "error": "\(error)"])
            }
        }
        out["instant"] = instant
        out["instant_off"] = instantOff
        out["places"] = places.mapValues(\.json)
        write(out, "results.json")

        // 3. Refined with Apple Intelligence, `runs` times.
        out["ai_available"] = OnDeviceSearch.available
        out["ai_unavailable"] = OnDeviceSearch.unavailableReason as Any
        var refined: [[[String: Any]]] = [], refinedOff: [[[String: Any]]] = []
        if OnDeviceSearch.available {
            let now = noon(today)
            for _ in 0..<max(runs, 0) {
                var rows: [[String: Any]] = [], offRows: [[String: Any]] = []
                for q in input.queries {
                    guard let quick = quicks[q.id] else { continue }
                    let o = await OnDeviceSearch.understand(q.q, now: now)
                    guard let planned = o.plan else {
                        rows.append(["id": q.id, "q": q.q, "model_seconds": o.seconds, "error": o.error ?? "no plan"])
                        continue
                    }
                    do {
                        let name = SearchPipeline.placeName(q.q, planned: planned, people: people)
                        let place = await resolve(name)
                        let step = try await SearchPipeline.refine(q.q, quick: quick, planned: planned, index: index, embedder: embedder, place: place)
                        await keep(step.plan)
                        rows.append(row(q, step) + ["planned": json(planned), "model_seconds": o.seconds])
                        if let name {
                            let off = try await SearchPipeline.refine(q.q, quick: quick, planned: planned, index: index, embedder: embedder, place: .off(name))
                            await keep(off.plan)
                            offRows.append(row(q, off) + ["planned": json(planned)])
                        }
                    } catch {
                        rows.append(["id": q.id, "q": q.q, "error": "\(error)"])
                    }
                }
                refined.append(rows)
                refinedOff.append(offRows)
                out["refined"] = refined
                out["refined_off"] = refinedOff
                out["places"] = places.mapValues(\.json)
                write(out, "results.json")
            }
        }
        out["refined"] = refined
        out["refined_off"] = refinedOff
        out["places"] = places.mapValues(\.json)
        write(vectors.mapValues { $0.map(Double.init) }, "vectors.json")
        finish()
    }

    private static func row(_ q: Query, _ s: SearchPipeline.Step) -> [String: Any] {
        ["id": q.id, "q": q.q, "plan": json(s.plan.json), "ids": s.hits.ids, "scores": s.hits.scores, "strong": s.hits.strong,
         "total": s.hits.total, "unmatched_near": s.hits.unmatchedNear, "embed_ms": s.hits.embedMs, "rank_ms": s.hits.rankMs,
         "seconds": s.seconds, "place": s.place?.json ?? NSNull()]
    }

    /// uuid -> the photo's original filename (coco-<id>.jpg for the benchmark's photos).
    private static func filenames() -> [String: String] {
        var out: [String: String] = [:]
        PHAsset.fetchAssets(with: nil).enumerateObjects { a, _, _ in
            let name = PHAssetResource.assetResources(for: a).first?.originalFilename ?? ""
            out[AssetReader.uuid(a.localIdentifier)] = name
        }
        return out
    }

    private static func json(_ v: [String: JSONValue]) -> Any {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(v))) ?? [:]
    }

    private static func write(_ value: Any, _ name: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return }
        try? data.write(to: dir.appending(path: name), options: .atomic)
    }

    private static func argInt(_ name: String) -> Int? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return Int(args[i + 1])
    }

    private static func day(_ s: String) -> Understand.Day? {
        let p = s.split(separator: "-").compactMap { Int($0) }
        return p.count == 3 ? Understand.Day(p[0], p[1], p[2]) : nil
    }

    private static func noon(_ d: Understand.Day) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(timeZone: .current, year: d.year, month: d.month, day: d.day, hour: 12)) ?? Date()
    }
}

private func + (a: [String: Any], b: [String: Any]) -> [String: Any] { a.merging(b) { _, new in new } }
