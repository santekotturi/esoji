import Foundation

/// The chat's search (taste/search.py search()): cheap filters first (SQL and Apple's words), then Gemma
/// text-to-image similarity, then a sort. The app's search box uses the plan engine (Engine) instead.
public enum Search {
    public static let minNearKm = 1.0       // no finer than this: a search can't pin down where a photo was taken to the metre
    public static let maxNearKm = 500.0

    public enum Sort: String, Sendable { case auto, relevance, taste, date, dateDesc = "date_desc" }

    public struct Query: Sendable {
        public var text: String?
        public var dateFrom: String?, dateTo: String?
        public var person: String?, label: String?, place: String?
        public var favorite: Bool?
        public var kind: String?
        public var minTastePct: Double?
        public var includeScreenshots = false
        public var sort: Sort = .auto
        public var limit = 200
        public var near: (lat: Double, lon: Double, km: Double?)?
        public init() {}
    }

    public struct Result: Sendable {
        public var uuids: [String]
        public var count: Int
        public var relevance: [Double]      // aligned with uuids when ranked by text, else empty
    }

    /// (lat, lon, km), km kept within 1...500 (25 when missing). nil when it isn't a point on Earth.
    public static func nearBox(_ near: (lat: Double, lon: Double, km: Double?)?) -> (lat: Double, lon: Double, km: Double)? {
        guard let near else { return nil }
        let km = (near.km == nil || near.km == 0) ? 25 : near.km!
        guard (-90...90).contains(near.lat), (-180...180).contains(near.lon), !km.isNaN else { return nil }
        return (near.lat, near.lon, min(maxNearKm, max(minNearKm, km)))
    }

    /// Great-circle distance in km (infinite when a point is missing).
    public static func kmBetween(_ lat1: Double, _ lon1: Double, _ lat2: Double?, _ lon2: Double?) -> Double {
        guard let lat2, let lon2 else { return .infinity }
        let p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let a = pow(sin((p2 - p1) / 2), 2) + cos(p1) * cos(p2) * pow(sin((lon2 - lon1) * .pi / 180 / 2), 2)
        return 2 * 6371.0 * asin(min(1.0, a.squareRoot()))
    }

    public static func search(_ store: IndexStore, _ q: Query, embedder: some TextEmbedder) async throws -> Result {
        let v = try await TextVectors.fetch(q.text.map { [$0] } ?? [], with: embedder)
        return try search(store, q, vectors: v)
    }

    public static func search(_ store: IndexStore, _ q: Query, vectors: TextVectors) throws -> Result {
        var whereSQL = ["1=1"], args: [SQLBindable] = []
        let box = nearBox(q.near)
        if let box {
            let dlat = box.km / 111.0, dlon = box.km / (111.0 * max(0.01, cos(box.lat * .pi / 180)))
            whereSQL.append("a.lat BETWEEN ? AND ? AND a.lon BETWEEN ? AND ?")
            args += [box.lat - dlat, box.lat + dlat, box.lon - dlon, box.lon + dlon]
        }
        if !q.includeScreenshots { whereSQL.append("a.is_screenshot = 0") }
        if let t = Dates.searchTimestamp(q.dateFrom) { whereSQL.append("a.created >= ?"); args.append(t) }
        if let t = Dates.searchTimestamp(q.dateTo, end: true) { whereSQL.append("a.created <= ?"); args.append(t) }
        if let f = q.favorite { whereSQL.append("a.favorite = ?"); args.append(f ? 1 : 0) }
        if q.kind == "photo" || q.kind == "video" { whereSQL.append("a.kind = ?"); args.append(q.kind == "photo" ? 0 : 1) }
        if let p = q.minTastePct {
            // the taste ranking, or the suggestion score's while there are too few hearts for one
            whereSQL.append("COALESCE(a.taste_pct, a.suggest_pct) >= ?"); args.append(p)
        }
        if let person = q.person, !person.isEmpty { whereSQL.append("a.people LIKE ?"); args.append("%\(person)%") }
        for (col, val) in [("labels", q.label), ("places", q.place)] {
            guard let val, !val.isEmpty else { continue }
            let fq = col == "labels" ? Words.ftsQuery(val) : Words.ftsPhrase(val)
            if !fq.isEmpty { whereSQL.append("a.uuid IN (SELECT uuid FROM assets_fts WHERE \(col) MATCH ?)"); args.append(fq) }
        }
        struct R { let uuid: String; let created, suggest, lat, lon: Double?; let people: String? }
        var rows: [R] = []
        try store.db.each("SELECT a.uuid, a.created, a.taste, a.suggest, a.labels, a.places, a.lat, a.lon, a.people FROM assets a WHERE "
                          + whereSQL.joined(separator: " AND "), args) { c in
            rows.append(R(uuid: c.string(0) ?? "", created: c.double(1), suggest: c.double(3), lat: c.double(6), lon: c.double(7), people: c.string(8)))
        }
        if let box { rows = rows.filter { kmBetween(box.lat, box.lon, $0.lat, $0.lon) <= box.km } }   // the box's corners are further than km
        // LIKE also finds "Dan" inside "Jordan": keep whole names and whole words of a name
        if let person = q.person, !person.isEmpty { rows = rows.filter { Engine.named(person, $0.people) } }
        var uuids = rows.map(\.uuid)
        var info: [String: R] = [:]
        for r in rows { info[r.uuid] = r }
        var rel: [String: Double] = [:]

        if let text = q.text, !text.isEmpty, !uuids.isEmpty {
            let mat = try store.loadVectors(uuids)
            if mat.count > 0 {
                let sim = mat.dot(vectors[text])
                // Apple's own words are a strong extra hint when they match the request
                var hits = Set<String>()
                let fq = Words.ftsQuery(text)
                if !fq.isEmpty {
                    try store.db.each("SELECT uuid FROM assets_fts WHERE assets_fts MATCH ?", [fq]) { c in if let u = c.string(0) { hits.insert(u) } }
                }
                for (u, s) in zip(mat.ids, sim) { rel[u] = Double(s) + (hits.contains(u) ? 0.05 : 0) }
                // keep the clearly relevant part: above the 90th percentile of similarity, or Apple-labelled
                let cut = sim.count > 50 ? Stats.percentileValue(sim, 90) : -1
                uuids = mat.ids.filter { rel[$0]! >= cut || hits.contains($0) }
            }
        }

        var sort = q.sort
        if sort == .auto { sort = rel.isEmpty ? .dateDesc : .relevance }
        func stable(_ key: (String) -> Double) { uuids = uuids.enumerated().sorted { key($0.element) != key($1.element) ? key($0.element) < key($1.element) : $0.offset < $1.offset }.map(\.element) }
        switch sort {
        case .relevance where !rel.isEmpty: stable { -(rel[$0] ?? -1) }
        case .taste: stable { -(info[$0]?.suggest ?? -1e9) }      // best first: the suggestion score
        case .date: stable { info[$0]?.created ?? 0 }
        default: stable { -(info[$0]?.created ?? 0) }
        }
        let top = Array(uuids.prefix(q.limit))
        return Result(uuids: top, count: uuids.count, relevance: rel.isEmpty ? [] : top.map { rel[$0] ?? .nan })
    }
}
