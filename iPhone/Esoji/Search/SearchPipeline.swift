import EsojiCore
import Foundation

/// The search screen's two steps, shared by SearchModel and the search benchmark (SearchEval), so the benchmark runs
/// exactly the code a person's search runs. Reads the index only.
///
/// Places: the caller resolves the place the words name (`placeName`, then PlaceResolver) and passes the outcome. Only
/// a found place (Apple Maps' answer, with the setting on) filters by GPS; otherwise the search runs as if no place
/// were named, and the screen says why.
enum SearchPipeline {
    struct Step: Sendable {
        var plan: Plan
        var hits: LibraryIndex.Hits
        var seconds: Double
        var place: PlaceStatus?
    }

    /// The place these words name: by rule in the words as typed ("photos from Paris"; the instant path), else the
    /// first one the model read that the words themselves back (PlaceSearch.typed). Never a person People knows.
    static func placeName(_ q: String, planned: [String: JSONValue]?, people: [String]) -> String? {
        if let n = PlaceSearch.names(in: q, people: people).first { return n }
        guard let planned else { return nil }
        return Plan.normalize(planned).places.first { PlaceSearch.typed($0, in: q, people: people) }
    }

    /// Instant results: EsojiCore's quick understanding of the words as typed (dates, kind, exclusions), a found place,
    /// then the engine. `today` is what relative dates count from.
    static func instant(_ q: String, index: LibraryIndex, embedder: QueryEmbedder, place: PlaceStatus? = nil,
                        today: Understand.Day = .today()) async throws -> (quick: [String: JSONValue], step: Step) {
        let t0 = Date()
        let quick = try await index.quickPlan(q, today: today)
        let (plan, hits) = try await ranked(Plan.normalize(quick), place: place, index: index, embedder: embedder)
        return (quick, Step(plan: plan, hits: hits, seconds: Date().timeIntervalSince(t0), place: place))
    }

    /// Ranks with a found place applied. When no photo with a location is near it (or none passes the other filters
    /// there), the engine doesn't filter (unmatchedNear), and the search falls back to the plan without the place, so
    /// "photos from London" with no London photos shows the words as typed, not the whole library best first.
    private static func ranked(_ base: Plan, place: PlaceStatus?, index: LibraryIndex,
                               embedder: QueryEmbedder) async throws -> (Plan, LibraryIndex.Hits) {
        guard let place, let a = place.answer else { return (base, try await index.rank(base, embedder: embedder)) }
        let plan = PlaceSearch.applying(a, place: place.name, to: base)
        let hits = try await index.rank(plan, embedder: embedder)
        guard hits.unmatchedNear else { return (plan, hits) }
        var plain = try await index.rank(base, embedder: embedder)
        plain.unmatchedNear = true
        return (base, plain)
    }

    /// Refined results: a planner's plan (Apple Intelligence's, or the one remembered for these words), kept honest by
    /// the quick one (LibraryIndex.merged, which also drops any coordinates a planner gave), a found place, then the
    /// engine.
    static func refine(_ q: String, quick: [String: JSONValue], planned: [String: JSONValue], index: LibraryIndex,
                       embedder: QueryEmbedder, place: PlaceStatus? = nil) async throws -> Step {
        let t0 = Date()
        let merged = try await index.merged(quick: quick, planned: planned, query: q)
        let (plan, hits) = try await ranked(merged, place: place, index: index, embedder: embedder)
        return Step(plan: plan, hits: hits, seconds: Date().timeIntervalSince(t0), place: place)
    }
}
