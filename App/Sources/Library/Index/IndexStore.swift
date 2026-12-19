import Foundation

/// Reads and writes Library's index (schema/index.sql). The Python worker writes to the same file.
final class IndexStore {
    let db: SQLite

    init(path: URL = Paths.index) throws {
        db = try SQLite(path: path.path)
        try db.exec(String(contentsOf: Paths.schema, encoding: .utf8))
        let have = Set(db.columns("assets"))
        for col in ["beauty", "suggest", "suggest_pct", "dup_group"] where !have.contains(col) {
            try db.exec("ALTER TABLE assets ADD COLUMN \(col) \(col == "dup_group" ? "INTEGER" : "REAL")")
        }
        if !have.contains("file_type") { try db.exec("ALTER TABLE assets ADD COLUMN file_type TEXT") }
        if !have.contains("first_seen") { try db.exec("ALTER TABLE assets ADD COLUMN first_seen REAL") }   // taste/digest.py
        // Apple Vision's aesthetics score and utility flag, computed on this Mac (PhotoQuality.swift)
        if !have.contains("vision_aesthetic") { try db.exec("ALTER TABLE assets ADD COLUMN vision_aesthetic REAL") }
        if !have.contains("utility") { try db.exec("ALTER TABLE assets ADD COLUMN utility INTEGER") }
        let planCols = Set(db.columns("plans"))
        if !planCols.contains("rule_id") { try db.exec("ALTER TABLE plans ADD COLUMN rule_id INTEGER") }
        if !planCols.contains("search") { try db.exec("ALTER TABLE plans ADD COLUMN search TEXT") }
    }

    // MARK: Assets

    private static let assetCols = "uuid, created, kind, favorite, duration, taste_pct, labels, places, people, moment"

    private func asset(_ r: Row) -> Asset {
        Asset(uuid: r.string("uuid") ?? "", created: r.double("created").map { Date(timeIntervalSince1970: $0) },
              isVideo: r.int("kind") == 1, favorite: r.int("favorite") == 1, duration: r.double("duration") ?? 0,
              tastePct: r.double("taste_pct"), labels: r.string("labels"), places: r.string("places"),
              people: r.string("people"), moment: r.int("moment"))
    }

    func assets(_ source: Source, limit: Int = 50_000) -> [Asset] {
        let base = "SELECT \(Self.assetCols) FROM assets"
        let sql: String
        switch source {
        case .all: sql = "\(base) WHERE is_screenshot = 0 ORDER BY created DESC LIMIT \(limit)"
        case .favorites: sql = "\(base) WHERE favorite = 1 ORDER BY created DESC LIMIT \(limit)"
        case .best: return suggestedHearts()
        case .videos: sql = "\(base) WHERE kind = 1 ORDER BY created DESC LIMIT \(limit)"
        case .home, .bestVideos, .duplicates, .albums, .removePerson, .digests, .photosAlbum, .search, .similar, .likeThese, .savedSet, .view, .chat, .plan, .rule: return []
        }
        return ((try? db.query(sql)) ?? []).map(asset)
    }

    /// Assets in the given order (unknown ids are skipped).
    func assets(uuids: [String]) -> [Asset] {
        var byID: [String: Asset] = [:]
        for i in stride(from: 0, to: uuids.count, by: 900) {
            let chunk = Array(uuids[i..<min(i + 900, uuids.count)])
            let q = "SELECT \(Self.assetCols) FROM assets WHERE uuid IN (\(chunk.map { _ in "?" }.joined(separator: ",")))"
            for r in (try? db.query(q, chunk)) ?? [] { let a = asset(r); byID[a.uuid] = a }
        }
        return uuids.compactMap { byID[$0] }
    }

    /// Of these, the ordinary photos: not videos, screenshots, or what Vision flags as receipts and documents. Home's
    /// previews lead only with these. A read.
    func ordinaryPhotos(_ uuids: [String]) -> Set<String> {
        var out = Set<String>()
        for i in stride(from: 0, to: uuids.count, by: 900) {
            let chunk = Array(uuids[i..<min(i + 900, uuids.count)])
            let q = "SELECT uuid FROM assets WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND uuid IN (\(chunk.map { _ in "?" }.joined(separator: ",")))"
            for r in (try? db.query(q, chunk)) ?? [] { if let u = r.string("uuid") { out.insert(u) } }
        }
        return out
    }

    /// Whether This or That has an unreviewed pair left: two unfavorited ordinary photos of one near-duplicate group
    /// from the last year with a score, neither already compared, marked "not this one" (latest hearts feedback
    /// negative), nor approved with "Both are good". The same candidates and exclusions as taste/living.py next_pair.
    /// A read.
    func hasPairCandidates(days: Int = 365) -> Bool {
        let since = Date().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        let sql = """
        WITH latest AS (
          SELECT uuid, signal, ROW_NUMBER() OVER (PARTITION BY uuid ORDER BY id DESC) AS rn FROM feedback WHERE context = 'hearts'
        ), seen AS (
          SELECT winner AS uuid FROM pairs UNION SELECT loser FROM pairs
          UNION SELECT uuid FROM latest WHERE rn = 1 AND signal < 0
          UNION SELECT uuid FROM feedback WHERE context = 'this-or-that' AND signal = 1
        )
        SELECT 1 FROM assets WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0
          AND created >= ? AND COALESCE(taste, suggest) IS NOT NULL AND dup_group IS NOT NULL
          AND uuid NOT IN (SELECT uuid FROM seen)
        GROUP BY dup_group HAVING COUNT(*) >= 2 LIMIT 1
        """
        return !((try? db.query(sql, since)) ?? []).isEmpty
    }

    func setFavorite(_ uuids: [String], _ on: Bool) {
        try? db.transaction {
            for u in uuids { try db.run("UPDATE assets SET favorite = ? WHERE uuid = ?", on, u) }
        }
    }

    struct Stats { var assets = 0, hearts = 0, embeddable = 0, embedded = 0, ranked = 0, captions = 0, textRead = 0, videos = 0, videosIndexed = 0, pairs = 0, photos = 0, faces = 0, facesChecked = 0, qualityScored = 0 }

    /// Clears what was read from Photos' own database with Full Disk Access: People names, Apple's scene and place
    /// words, scores, and album descriptions written from them.
    func forgetPhotosDatabase() throws {
        try db.transaction {
            try db.exec("UPDATE assets SET people = NULL, labels = NULL, places = NULL, scores = NULL, aesthetic = NULL")
            try db.exec("DELETE FROM assets_fts")
            try db.exec("INSERT INTO assets_fts(uuid, labels, places, people) SELECT uuid, '', '', '' FROM assets")
            try db.exec("DELETE FROM meta WHERE k LIKE 'album_suggestion:%'")
            try db.exec("DELETE FROM search_plans")       // remembered search understandings can hold People names
            // digest albums and memories are titled with place names from that data
            try db.exec("UPDATE digests SET sections = json_remove(sections, '$.albums', '$.memories'), counts = json_set(counts, '$.albums', 0, '$.memories', 0)")
            try bumpPrivacyGeneration()
        }
    }

    /// Tells the long-running worker and the chat's tool server to rebuild their in-memory library (index.py).
    func bumpPrivacyGeneration() throws {
        try db.exec("INSERT INTO meta(k, v) VALUES ('privacy_generation', '1') ON CONFLICT(k) DO UPDATE SET v = CAST(CAST(v AS INTEGER) + 1 AS TEXT)")
    }

    /// Every People name esoji has seen, and first names: only for taking names out of text sent to Claude.
    func personNames() -> [String] {
        var full = Set<String>()
        for r in (try? db.query("SELECT people FROM assets WHERE people IS NOT NULL AND people != ''")) ?? [] {
            for n in (r.string("people") ?? "").split(separator: "|") { full.insert(n.trimmingCharacters(in: .whitespaces)) }
        }
        // names seen before (photos since hidden, Photos' database data cleared) still count: they can sit in album
        // titles and descriptions (known_names in schema/index.sql)
        for r in (try? db.query("SELECT name FROM known_names")) ?? [] {
            if let n = r.string("name") { full.insert(n.trimmingCharacters(in: .whitespaces)) }
        }
        full.remove("")
        let first = full.compactMap { n -> String? in
            let parts = n.split(separator: " ")
            return parts.count > 1 && parts[0].count >= 3 ? String(parts[0]) : nil
        }
        return Array(full.union(first)).sorted { $0.count > $1.count }
    }

    func stats() -> Stats {
        Stats(assets: db.scalarInt("SELECT COUNT(*) FROM assets"),
              hearts: db.scalarInt("SELECT COUNT(*) FROM assets WHERE favorite = 1"),
              embeddable: db.scalarInt("SELECT COUNT(*) FROM assets WHERE is_screenshot = 0"),   // screenshots are skipped on purpose
              embedded: db.scalarInt("SELECT COUNT(*) FROM embeddings"),
              ranked: db.scalarInt("SELECT COUNT(*) FROM assets WHERE taste IS NOT NULL"),
              captions: db.scalarInt("SELECT COUNT(*) FROM captions"),
              textRead: db.scalarInt("SELECT COUNT(*) FROM ocr"),
              videos: db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 1"),
              videosIndexed: db.scalarInt("SELECT COUNT(*) FROM video_stats"),
              pairs: db.scalarInt("SELECT COUNT(*) FROM pairs"),
              photos: db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 0 AND is_screenshot = 0"),
              faces: db.scalarInt("SELECT COUNT(*) FROM faces"),
              facesChecked: db.scalarInt("SELECT COUNT(*) FROM faces_scanned"),
              qualityScored: db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 0 AND is_screenshot = 0 AND vision_aesthetic IS NOT NULL"))
    }

    // MARK: Chat views and plans

    func views(limit: Int = 30) -> [ChatView] {
        ((try? db.query("SELECT * FROM views ORDER BY id DESC LIMIT \(limit)")) ?? []).map { r in
            ChatView(id: r.int("id") ?? 0, title: r.string("title") ?? "", uuids: Self.decode(r.string("uuids")) ?? [],
                     note: r.string("note"), created: Date(timeIntervalSince1970: r.double("created") ?? 0))
        }
    }

    /// Sets of photos the chat showed (From Chat), when their chat is deleted. nil: all of them.
    func deleteViews(_ ids: [Int]?) {
        if let ids { for id in ids { _ = try? db.run("DELETE FROM views WHERE id = ?", id) } }
        else { try? db.exec("DELETE FROM views") }
    }

    /// How the search box understood past searches (search_plans): the search history esoji keeps.
    func forgetSearchHistory() { try? db.exec("DELETE FROM search_plans") }

    func plans(limit: Int = 50) -> [Plan] {
        ((try? db.query("SELECT * FROM plans WHERE status != 'discarded' ORDER BY id DESC LIMIT \(limit)")) ?? []).map(plan)
    }

    func plan(id: Int) -> Plan? { ((try? db.query("SELECT * FROM plans WHERE id = ?", id)) ?? []).first.map(plan) }

    private func plan(_ r: Row) -> Plan {
        Plan(id: r.int("id") ?? 0, kind: Plan.Kind(rawValue: r.string("kind") ?? "") ?? .album, title: r.string("title") ?? "",
             status: Plan.Status(rawValue: r.string("status") ?? "") ?? .proposed,
             items: Self.decode(r.string("items")) ?? [], leftOut: Self.decode(r.string("left_out")) ?? [],
             summary: r.string("summary"), created: Date(timeIntervalSince1970: r.double("created") ?? 0),
             ruleID: r.int("rule_id"))
    }

    // MARK: Living albums

    func rules() -> [Rule] {
        ((try? db.query("SELECT * FROM rules WHERE status != 'deleted' ORDER BY id DESC")) ?? []).map { r in
            let id = r.int("id") ?? 0
            let pending = ((try? db.query("SELECT id, items FROM plans WHERE rule_id = ? AND status = 'proposed' ORDER BY id DESC LIMIT 1", id)) ?? []).first
            let items: [PlanItem] = Self.decode(pending?.string("items")) ?? []
            return Rule(id: id, title: r.string("title") ?? "", albumLocalID: r.string("album_local_id"),
                        likeAlbum: r.string("plan")?.contains("\"like_album\": true") == true,
                        status: r.string("status") ?? "active", pendingPlanID: pending?.int("id"), pendingCount: items.count,
                        members: ruleMembers(id).count)
        }
    }

    func rule(id: Int) -> Rule? { rules().first { $0.id == id } }

    /// Photos in the living album: what you kept from its applied plans.
    func ruleMembers(_ id: Int) -> [String] {
        var out: [String] = [], seen = Set<String>()
        for r in (try? db.query("SELECT items FROM plans WHERE rule_id = ? AND status = 'applied' ORDER BY id", id)) ?? [] {
            for i in (Self.decode(r.string("items")) as [PlanItem]?) ?? [] where seen.insert(i.uuid).inserted { out.append(i.uuid) }
        }
        let rejected = Set(((try? db.query("SELECT uuid FROM feedback WHERE context = ? AND signal < 0", "rule:\(id)")) ?? []).compactMap { $0.string("uuid") })
        return out.filter { !rejected.contains($0) }
    }

    func setRuleAlbum(_ id: Int, albumLocalID: String) { try? db.run("UPDATE rules SET album_local_id = ? WHERE id = ?", albumLocalID, id) }

    /// Suggested hearts: recent photos you haven't hearted, the best one or two of each moment,
    /// ranked by the suggestion score (beauty, keeper-of-its-moment, photo quality; see taste/quality.py).
    /// Only above-median photos, so quiet moments don't pad the list. Never receipts, documents and the like, nor a
    /// photo in the near-duplicate group of one you hearted in its moment (suggest.near_favorites without the vectors:
    /// this is the fallback when the worker can't rank).
    static let suggestionDays = 183

    func suggestedHearts(days: Int = suggestionDays, perMoment: Int = 2, minPct: Double = 0.5) -> [Asset] {
        let since = Date().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        let sql = """
        WITH latestFeedback AS (
          SELECT uuid, signal, ROW_NUMBER() OVER (PARTITION BY uuid ORDER BY id DESC) AS rn
          FROM feedback WHERE context = 'hearts' OR context LIKE 'lens:%'
        )
        SELECT \(Self.assetCols) FROM (
          SELECT *, ROW_NUMBER() OVER (PARTITION BY moment ORDER BY suggest DESC) AS rn FROM assets a
          WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0 AND suggest IS NOT NULL AND created >= ?
            AND uuid NOT IN (SELECT uuid FROM latestFeedback WHERE rn = 1 AND signal < 0)
            AND NOT EXISTS (SELECT 1 FROM assets f WHERE f.favorite = 1 AND f.kind = 0 AND f.moment = a.moment AND f.dup_group = a.dup_group)
        ) WHERE rn <= ? AND suggest_pct >= ? ORDER BY suggest DESC
        """
        return ((try? db.query(sql, since, perMoment, minPct)) ?? []).map(asset)
    }

    /// Your hearts, and the share of them with people in them (People names, or a face found on this Mac), for the
    /// note in Suggested Hearts that offers This or That while esoji knows little of your eye. Hearts not checked for
    /// faces yet don't count toward the share.
    func heartsMix() -> (hearts: Int, peopleShare: Double) {
        let hearts = db.scalarInt("SELECT COUNT(*) FROM assets WHERE favorite = 1 AND kind = 0")
        let checked = db.scalarInt("""
            SELECT COUNT(*) FROM assets a LEFT JOIN faces_scanned f ON f.uuid = a.uuid
            WHERE a.favorite = 1 AND a.kind = 0 AND (f.uuid IS NOT NULL OR COALESCE(a.people, '') != '')
            """)
        let people = db.scalarInt("""
            SELECT COUNT(*) FROM assets a LEFT JOIN faces_scanned f ON f.uuid = a.uuid
            WHERE a.favorite = 1 AND a.kind = 0 AND (COALESCE(f.n, 0) > 0 OR COALESCE(a.people, '') != '')
            """)
        return (hearts, checked > 0 ? Double(people) / Double(checked) : 0)
    }

    /// Photos in the same period, for the "about 5% of the period" cap on a hearts batch.
    func photoCount(days: Int = suggestionDays) -> Int {
        let since = Date().addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
        return db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 0 AND is_screenshot = 0 AND created >= ?", since)
    }

    func setPlanItems(_ id: Int, kept: [PlanItem]) {
        guard let json = String(data: (try? JSONEncoder().encode(kept)) ?? Data(), encoding: .utf8) else { return }
        try? db.run("UPDATE plans SET items = ? WHERE id = ?", json, id)
    }

    func createPlan(kind: Plan.Kind, title: String, items: [PlanItem], summary: String?, leftOut: [LeftOut] = []) -> Int? {
        guard let itemsJSON = String(data: (try? JSONEncoder().encode(items)) ?? Data(), encoding: .utf8),
              let leftJSON = String(data: (try? JSONEncoder().encode(leftOut)) ?? Data(), encoding: .utf8),
              let id = try? db.run("INSERT INTO plans(kind, title, items, left_out, summary, created) VALUES (?, ?, ?, ?, ?, ?)",
                                   kind.rawValue, title, itemsJSON, leftJSON, summary, Date().timeIntervalSince1970) else { return nil }
        return Int(id)
    }

    func setStatus(plan id: Int, _ s: Plan.Status) { try? db.run("UPDATE plans SET status = ? WHERE id = ?", s.rawValue, id) }

    // MARK: Morning and Weekly esoji (taste/digest.py makes them; the app only reads them and notes what was opened)

    func digests(limit: Int = 60) -> [Digest] {
        ((try? db.query("SELECT * FROM digests ORDER BY period DESC, kind LIMIT ?", limit)) ?? []).compactMap { r in
            guard let id = r.int("id"), let kind = r.string("kind"), let period = r.string("period"),
                  let sections: Digest.Sections = Self.decode(r.string("sections")) else { return nil }
            let acted: [String: Int] = Self.decode(r.string("acted")) ?? [:]
            func date(_ c: String) -> Date? { r.double(c).map { Date(timeIntervalSince1970: $0) } }
            return Digest(id: id, kind: kind, period: period, since: date("since") ?? .distantPast, until: date("until") ?? .distantPast,
                          sections: sections, created: date("created") ?? .distantPast, notified: date("notified"),
                          opened: date("opened"), acted: acted)
        }
    }

    func markDigestsOpened(_ ids: [Int]) {
        for id in ids { try? db.run("UPDATE digests SET opened = ? WHERE id = ? AND opened IS NULL", Date().timeIntervalSince1970, id) }
    }

    func setDigestActed(_ id: Int, _ key: String, _ value: Int) {
        try? db.run("UPDATE digests SET acted = json_set(COALESCE(acted, '{}'), ?, ?) WHERE id = ?", "$.\"\(key)\"", value, id)
    }

    // MARK: Journal

    struct JournalPayload: Codable {
        var albumLocalID: String?
        var createdAlbum: Bool
        var folderLocalID: String?
        var added: [String]                 // asset uuids added to the album
        var heartsBefore: [String: Bool]    // uuid -> favorite before apply
    }

    func addJournal(plan: Int, _ p: JournalPayload) throws {
        try db.run("INSERT INTO journal(plan_id, applied_at, payload) VALUES (?, ?, ?)",
                   plan, Date().timeIntervalSince1970, String(data: try JSONEncoder().encode(p), encoding: .utf8)!)
    }

    func lastJournal(plan: Int) -> (id: Int, payload: JournalPayload)? {
        guard let r = ((try? db.query("SELECT id, payload FROM journal WHERE plan_id = ? AND undone_at IS NULL ORDER BY id DESC LIMIT 1", plan)) ?? []).first,
              let p: JournalPayload = Self.decode(r.string("payload")) else { return nil }
        return (r.int("id") ?? 0, p)
    }

    func markUndone(journal id: Int) { try? db.run("UPDATE journal SET undone_at = ? WHERE id = ?", Date().timeIntervalSince1970, id) }

    static func decode<T: Decodable>(_ s: String?) -> T? {
        guard let s, let d = s.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
}
