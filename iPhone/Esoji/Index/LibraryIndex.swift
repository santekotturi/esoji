import EsojiCore
import Foundation

/// One embedder's index: an EsojiCore IndexStore (`index.sqlite`, schema/index.sql, the Mac's file format) in that
/// embedder's folder, with float16 embeddings keyed by asset UUID and tagged with the embedder's signature, and the
/// `assets` rows PhotoKit fills. An actor, so the index is never touched from the main thread.
///
/// Search holds one SearchLibrary (the whole matrix, about 4.5 KB a photo as float32) and the ranking pass reuses it,
/// so the vectors are in memory once. Nothing here reads or changes Photos.
actor LibraryIndex {
    nonisolated let kind: EmbedderKind
    nonisolated let signature: String
    /// Internal (not private) for the taste features in LibraryIndex+Taste.swift.
    let store: IndexStore
    private var embedded: Set<String> = []
    /// Thumbnail failures per localIdentifier (failed.txt, as phase 1 kept it); skipped after `maxAttempts`.
    private var failures: [String: Int] = [:]
    static let maxAttempts = 3
    /// uuid -> PhotoKit localIdentifier, from the last read of the library.
    private var localIds: [String: String] = [:]
    /// What indexing embeds (AssetReader.Library.indexable), as (localIdentifier, uuid), from the last read.
    private var indexable: [(id: String, uuid: String)] = []
    private var lib: SearchLibrary?
    private var libBuilt = Date.distantPast
    /// What search reads changed since `lib` was built.
    private var stale = true
    var textCache = TextVectors()
    /// Photos with no 512 px thumbnail this session (offline): not asked again until the next launch.
    private var unscorable: Set<String> = []
    /// Remove a Person's people, grouped from the faces table (LibraryIndex+Faces.swift), until the faces change.
    var faceCache: FaceGroups?

    static let fileName = "index.sqlite"
    static let signatureKey = "embedder"
    private var failURL: URL { kind.indexURL.appendingPathComponent("failed.txt") }

    // MARK: Opening (and converting the phase 1 index)

    enum Conversion: Sendable {
        case none
        case converted(FlatIndex.Report)
        /// meta.txt named another embedder: those vectors were never usable with this one (phase 1 reset them too).
        case otherEmbedder(String)
    }

    /// Opens this embedder's index, converting the phase 1 flat files (vectors.f32 + ids.txt) first if they are there
    /// and no index exists yet. Blocking (seconds at 38k photos): call off the main thread. The flat files are never
    /// changed or removed. A conversion that doesn't verify throws, and no index is created.
    static func open(_ kind: EmbedderKind, progress: @escaping @Sendable (Int, Int) -> Void) throws -> (LibraryIndex, Conversion) {
        let dir = kind.indexURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppPaths.excludeFromBackup(dir)
        let url = dir.appendingPathComponent(fileName)
        var conversion = Conversion.none
        if !FileManager.default.fileExists(atPath: url.path), FlatIndex.exists(in: dir) {
            if let found = FlatIndex.signature(in: dir), found != kind.signature {
                conversion = .otherEmbedder(found)
            } else {
                conversion = .converted(try FlatIndex.migrate(from: dir, to: url, signature: kind.signature, progress: progress))
            }
        }
        return (try LibraryIndex(kind: kind, url: url), conversion)
    }

    private init(kind: EmbedderKind, url: URL) throws {
        self.kind = kind
        let signature = kind.signature
        self.signature = signature
        let store = try IndexStore(path: url)
        self.store = store
        // Never mix vector spaces: another embedder's rows (a model update) leave, as phase 1 reset its files.
        if store.meta(Self.signatureKey) != signature || store.embeddingModels().contains(where: { $0 != signature }) {
            try store.db.run("DELETE FROM embeddings WHERE model != ?", signature)
            try store.setMeta(Self.signatureKey, signature)
        }
        var embedded = Set<String>()
        try store.db.each("SELECT uuid FROM embeddings") { c in if let u = c.string(0) { embedded.insert(u) } }
        self.embedded = embedded
        var failures: [String: Int] = [:]
        for line in ((try? String(contentsOf: kind.indexURL.appendingPathComponent("failed.txt"), encoding: .utf8)) ?? "").split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2, let n = Int(parts[0]) { failures[String(parts[1])] = n }
        }
        self.failures = failures
    }

    var count: Int { embedded.count }

    // MARK: Library rows

    /// Brings `assets` in line with PhotoKit. With limited Photos access nothing leaves the index; with full access,
    /// photos gone from the library leave it, unless suspiciously many at once (see IndexStore.Missing).
    func reconcile(_ library: AssetReader.Library, fullAccess: Bool) throws -> IndexStore.Reconciled {
        localIds = library.localIds
        indexable = library.indexable.map { ($0, AssetReader.uuid($0)) }
        let limit = max(100, embedded.count / 20)
        let r = try store.reconcileAssets(library.records, missing: fullAccess ? .remove(maxEmbeddings: limit) : .keep)
        if r.removedEmbeddings > 0 { embedded = Set(try uuids("SELECT uuid FROM embeddings")) }
        if r.inserted + r.updated + r.removed + r.removedEmbeddings > 0 { stale = true }
        return r
    }

    /// Photos PhotoKit reported deleted (its persistent change history): out of the index, rows and embeddings.
    func remove(deleted localIdentifiers: Set<String>) throws {
        let gone = localIdentifiers.map(AssetReader.uuid).filter(embedded.contains)
        if !gone.isEmpty {
            try store.removeEmbeddings(gone)
            gone.forEach { embedded.remove($0) }
            stale = true
        }
        if !localIdentifiers.isDisjoint(with: failures.keys) {
            localIdentifiers.forEach { failures.removeValue(forKey: $0) }
            saveFailures()
        }
    }

    func localIdentifier(_ uuid: String) -> String { localIds[uuid] ?? "\(uuid)/L0/001" }

    // MARK: Indexing

    /// Positions in `localIdentifiers` still to embed (not indexed, not given up on).
    func todo(_ localIdentifiers: [String]) -> [Int] {
        localIdentifiers.indices.filter { i in
            let id = localIdentifiers[i]
            return !embedded.contains(AssetReader.uuid(id)) && (failures[id] ?? 0) < Self.maxAttempts
        }
    }

    /// Settings' "waiting to be indexed": photos of the last library read that a run would embed (todo's rule: not
    /// indexed, not given up on), and the ones given up on (no thumbnail after maxAttempts). A pass over a list held in
    /// memory, no PhotoKit fetch, so it's cheap enough to call after every batch.
    func waiting() -> (waiting: Int, unreadable: Int) {
        var w = 0, u = 0
        for p in indexable where !embedded.contains(p.uuid) {
            if (failures[p.id] ?? 0) < Self.maxAttempts { w += 1 } else { u += 1 }
        }
        return (w, u)
    }

    func append(_ rows: [(localId: String, vector: [Float])],
                quality: [(localId: String, score: QualityScore?, fileType: String?)]) throws {
        let fresh = rows.filter { $0.vector.count == Vectors.defaultDim && !embedded.contains(AssetReader.uuid($0.localId)) }
        try store.writeEmbeddings(fresh.map { (AssetReader.uuid($0.localId), $0.vector) }, model: signature)
        fresh.forEach { embedded.insert(AssetReader.uuid($0.localId)) }
        try store.saveQuality(quality.map { (AssetReader.uuid($0.localId), $0.score, $0.fileType) })
        if !fresh.isEmpty { stale = true }
    }

    func markFailed(_ localIdentifiers: [String]) {
        guard !localIdentifiers.isEmpty else { return }
        for id in localIdentifiers { failures[id, default: 0] += 1 }
        saveFailures()
    }

    private func saveFailures() {
        try? failures.map { "\($0.value)\t\($0.key)\n" }.joined().write(to: failURL, atomically: true, encoding: .utf8)
    }

    /// Clears this embedder's embeddings and esoji's scores. The file stays (so the phase 1 files are never converted
    /// again); asset rows and Vision's quality scores stay too (they don't depend on the embedder).
    func reset() throws {
        try store.db.transaction {
            try store.db.exec("DELETE FROM embeddings")
            try store.db.exec("UPDATE assets SET taste = NULL, taste_pct = NULL, beauty = NULL, suggest = NULL, suggest_pct = NULL, dup_group = NULL")
            try store.db.exec("DELETE FROM meta WHERE k = 'taste_ranked_at'")
        }
        embedded = []
        failures = [:]
        try? FileManager.default.removeItem(at: failURL)
        lib = nil
        stale = true
    }

    // MARK: Photo quality

    /// Photos (not screenshots or videos) without Vision's score, favorites first, then newest; as localIdentifiers.
    func qualityTodo() throws -> [String] {
        try store.qualityBackfill().filter { !unscorable.contains($0) }.map(localIdentifier)
    }

    func saveQuality(_ rows: [(localId: String, score: QualityScore?, fileType: String?)]) throws {
        for r in rows where r.score == nil { unscorable.insert(AssetReader.uuid(r.localId)) }
        try store.saveQuality(rows.map { (AssetReader.uuid($0.localId), $0.score, $0.fileType) })
        if rows.contains(where: { $0.score != nil }) { stale = true }
    }

    // MARK: Ranking pass (taste, beauty, suggest, percentiles, near-duplicate groups)

    var rankedAt: Double? { store.meta("taste_ranked_at").flatMap(Double.init) }

    struct RankReport: Sendable { var photos: Int; var hearts: Int; var keeper: Bool; var seconds: Double }

    /// EsojiCore's Taste.rank and write, over the search library's own matrix (no second copy of the vectors).
    func rankPass(embedder: QueryEmbedder) async throws -> RankReport {
        let texts = Taste.beautyPositive + Taste.beautyNegative
        let v = try await TextVectors.fetch(texts, with: embedder, into: textCache)
        textCache = v
        let t0 = Date()
        let lib = try library(fresh: true)
        let s = try Taste.rankAndWrite(store, vectors: v, matrix: lib.mat)
        stale = true
        _ = try library(fresh: true)        // search sees the new scores (the old library is dropped first)
        return RankReport(photos: s.ids.count, hearts: s.hearts, keeper: s.keeper != nil, seconds: Date().timeIntervalSince(t0))
    }

    // MARK: Search

    /// The search library, rebuilt when what it reads changed: at most once a minute while indexing adds photos,
    /// right away when `fresh`. The old one is dropped before the new one loads, so the vectors are never held twice.
    func library(fresh: Bool = false) throws -> SearchLibrary {
        if let lib, !stale || (!fresh && Date().timeIntervalSince(libBuilt) < 60) { return lib }
        lib = nil
        // The phone embeds screenshots and can't read their text, so they're searched by picture with the rest.
        let l = try SearchLibrary(store: store, screenshotPictures: true)
        lib = l
        libBuilt = Date()
        stale = false
        return l
    }

    /// Loads the search library now (after opening, so the first search doesn't wait for it).
    func warm() throws { _ = try library() }

    /// Drops the matrix (the overnight task, which doesn't search).
    func releaseLibrary() { lib = nil; stale = true; faceCache = nil }

    var libraryLoaded: Bool { lib != nil }

    /// `today`: what relative dates ("last summer", "this year") count from; the benchmark pins it.
    func quickPlan(_ text: String, today: Understand.Day = .today()) throws -> [String: JSONValue] {
        Understand.quickPlan(try library(), text, today: today)
    }

    /// An on-device planner's plan, kept to names People has (none on a phone yet) and merged with the quick step.
    /// Unlike the Mac, dates the quick step's rules found ("this year", "last summer", "March 2024") win over the
    /// model's: the small model gets relative dates wrong (it read "this year" as last year in testing), the rules don't.
    ///
    /// A planner's `near` (coordinates) is always dropped: where a place is comes only from Apple Maps, when the person
    /// turned that on (PlaceResolver, applied by SearchPipeline), never from a model. Plans remembered before this rule
    /// may still hold one.
    func merged(quick: [String: JSONValue], planned: [String: JSONValue], query: String) throws -> Plan {
        var planned = planned
        planned["near"] = nil
        var p = Understand.merge(quick: quick, planned: Understand.knownPeople(try library(), planned), query: query)
        p.near = nil
        if case .string(let from)? = quick["date_from"], case .string(let to)? = quick["date_to"] {
            p.dateFrom = from
            p.dateTo = to
        }
        // The same for "no …" / "without …": the small model often leaves `avoid` empty ("a street with no cars"), and
        // engine.merge doesn't carry the quick step's over, so refining used to drop an exclusion the instant results
        // had (search benchmark, docs/evals/iphone-search-2026-11-17.md).
        let q = Plan.normalize(quick)
        if p.avoids.isEmpty, let a = q.avoid {
            p.avoids = [a]
            p.avoid = a
        }
        // Words that were only a time or a kind ("2025", "last summer", "videos"): nothing to look like, so the quick
        // plan's filter (everything in it, best first) stands. Otherwise the model's invented looks ("old film photo
        // of street" for "2025") ranked the year's photos and hid most of them behind Show more.
        if q.text == nil, q.dateFrom != nil || q.kind != nil, p.people.isEmpty {
            p.text = nil
            p.gateText = nil
            p.queries = []
            p.words = []
            p.quality = q.quality
        }
        return p
    }

    struct Hits: Sendable {
        var localIds: [String]
        /// The same results as index uuids, with the engine's scores (see Ranked.scores).
        var ids: [String] = []
        var scores: [Double] = []
        var strong: Int
        var total: Int
        var unmatchedNear: Bool
        /// Place names the plan filters by that no photo has (on a phone, every name until sync brings Photos' places).
        var unmatchedPlaces: [String] = []
        var embedMs: Double
        var rankMs: Double
    }

    /// Ranks with EsojiCore's engine; query texts are embedded once and kept for the session.
    func rank(_ plan: Plan, embedder: QueryEmbedder, k: Int = 600) async throws -> Hits {
        let lib = try library()
        let t0 = Date()
        let v = try await TextVectors.fetch(lib.textsNeeded(plan), with: embedder, into: textCache)
        if v.byText.count > 300 { textCache = TextVectors() } else { textCache = v }
        let t1 = Date()
        let r = try lib.rank(plan, k: k, vectors: v)
        let t2 = Date()
        return Hits(localIds: r.ids.map(localIdentifier), ids: r.ids, scores: r.scores, strong: r.strong, total: r.total, unmatchedNear: r.unmatchedNear,
                    unmatchedPlaces: r.unmatchedPlaces, embedMs: t1.timeIntervalSince(t0) * 1000, rankMs: t2.timeIntervalSince(t1) * 1000)
    }

    /// The query vectors a plan ranks with (and the generic "a photo" texts the strong-match bar compares against), for
    /// the search benchmark's copy of the ranking on the Mac (Core's SearchEvalTests).
    func queryVectors(_ plan: Plan, embedder: QueryEmbedder) async throws -> [String: [Float]] {
        let texts = Array(Set(try library().textsNeeded(plan) + Engine.generic))
        let v = try await TextVectors.fetch(texts, with: embedder, into: textCache)
        if v.byText.count <= 300 { textCache = v }
        let wanted = Set(texts)
        return v.byText.filter { wanted.contains($0.key) }
    }

    /// The on-device planner's understanding of these words, made today (relative dates go stale), as the Mac
    /// remembers it (search_plans, planner "apple"), so the same words give the same results without asking again.
    func rememberedPlan(_ query: String) -> [String: JSONValue]? {
        let rows = (try? store.db.query("SELECT plan, created FROM search_plans WHERE query = ? AND planner = 'apple'", Self.key(query))) ?? []
        guard let r = rows.first, let created = r.double("created"),
              Calendar.current.isDate(Date(timeIntervalSince1970: created), inSameDayAs: Date()),
              let data = r.string("plan")?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String: JSONValue].self, from: data)
    }

    func remember(_ query: String, plan: [String: JSONValue]) {
        guard let data = try? JSONEncoder().encode(plan), let json = String(data: data, encoding: .utf8) else { return }
        try? store.db.run("INSERT OR REPLACE INTO search_plans(query, planner, plan, created) VALUES (?, 'apple', ?, ?)",
                          Self.key(query), json, Date().timeIntervalSince1970)
    }

    static func key(_ query: String) -> String { query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    // MARK: Places looked up with Apple Maps (PlaceResolver)

    /// A remembered lookup, by PlaceSearch.key: `.some(answer)` found (kept for good), `.some(nil)` not found (kept
    /// until its time is up), nil when there's nothing remembered. Stored in `meta` as `place:<key>`, on this phone only.
    func cachedPlace(_ key: String) -> PlaceSearch.Answer?? {
        guard let s = store.meta("place:" + key), let data = s.data(using: .utf8),
              let e = try? JSONDecoder().decode(PlaceEntry.self, from: data) else { return nil }
        if let a = e.answer { return .some(a) }
        if let until = e.until, until > Date().timeIntervalSince1970 { return .some(nil) }
        return nil
    }

    func rememberPlace(_ key: String, _ answer: PlaceSearch.Answer?, until: Date? = nil) {
        let e = PlaceEntry(answer: answer, at: Date().timeIntervalSince1970, until: until?.timeIntervalSince1970)
        guard let data = try? JSONEncoder().encode(e), let json = String(data: data, encoding: .utf8) else { return }
        try? store.setMeta("place:" + key, json)
    }

    private struct PlaceEntry: Codable { var answer: PlaceSearch.Answer?; var at: Double; var until: Double? }

    /// The library's People names (none on a phone until sync): never read as places.
    func personNames() -> [String] { (try? library().personNames.keys.map { $0 }) ?? [] }

    // MARK: Numbers for Settings and stats.json

    struct Counts: Sendable, Equatable {
        var embedded = 0, assets = 0, photos = 0, videos = 0, screenshots = 0
        var qualityDone = 0, qualityTodo = 0, ranked = 0
        /// Favorites (photos) and Taste Machine picks: what the keeper score learns from.
        var hearts = 0, pairs = 0
        /// Keeper examples (favorites and photos approved as a pair: Quality.keeperExamples), for the Taste Machine's
        /// learning bar (Quality.strength).
        var keeperExamples = 0
        var rankedAt: Double?
        var converted: String?
        /// Remove a Person's face scan: photos looked at, photos to look at in all, photos with a face.
        var facesChecked = 0, facesTotal = 0, facesFound = 0
        var facesTodo: Int { max(facesTotal - facesChecked, 0) }
    }

    func counts() -> Counts {
        let db = store.db
        let f = Faces.progress(store)
        var c = Counts(embedded: embedded.count, assets: db.scalarInt("SELECT COUNT(*) FROM assets"),
                      photos: db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 0 AND is_screenshot = 0"),
                      videos: db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 1"),
                      screenshots: db.scalarInt("SELECT COUNT(*) FROM assets WHERE is_screenshot = 1"),
                      qualityDone: db.scalarInt("SELECT COUNT(*) FROM assets WHERE vision_aesthetic IS NOT NULL"),
                      qualityTodo: db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 0 AND is_screenshot = 0 AND vision_aesthetic IS NULL"),
                      ranked: db.scalarInt("SELECT COUNT(*) FROM assets WHERE beauty IS NOT NULL"),
                      hearts: db.scalarInt("SELECT COUNT(*) FROM assets WHERE favorite = 1 AND kind = 0 AND is_screenshot = 0"),
                      pairs: db.scalarInt("SELECT COUNT(*) FROM pairs"),
                      keeperExamples: (try? Quality.keeperExamples(store).count) ?? 0,
                      rankedAt: rankedAt, converted: store.meta(FlatIndex.migratedKey))
        (c.facesChecked, c.facesTotal, c.facesFound) = f
        return c
    }

    private func uuids(_ sql: String) throws -> [String] {
        var out: [String] = []
        try store.db.each(sql) { c in if let u = c.string(0) { out.append(u) } }
        return out
    }
}

/// The app's embedder as EsojiCore's TextEmbedder: each text embedded as a search query
/// ("task: search result | query: " + text), as the Mac's worker embeds them.
struct QueryEmbedder: TextEmbedder {
    let embedder: PhotoEmbedder
    func embed(_ texts: [String]) async throws -> [[Float]] {
        var out: [[Float]] = []
        for t in texts { out.append(try await embedder.embed(query: t)) }
        return out
    }
}
