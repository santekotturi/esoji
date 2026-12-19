import Foundation

/// The keeper score, beauty and the suggestion score (taste/worker.py rank()), and near-duplicate groups.
///
/// keeper = how much a photo stands out from its own moment the way your keeper examples do (favorites, and photos
/// approved as a pair in This or That: Quality.keeperExamples); beauty = closeness to descriptions of beautiful
/// photos; suggest = beauty + keeper + photo quality, standardised and weighted by how much the examples can teach
/// (Quality.weights). Fewer than 5 examples (and no picks): no keeper, and suggest is beauty and quality alone.
/// Utility photos get no suggestion score.
public enum Taste {
    // Gemma embeds text and images in one space, so "beautiful" can be described rather than learned.
    public static let beautyPositive = [
        "a breathtaking landscape photograph",
        "beautiful nature scenery, mountains, lake, forest, golden hour light",
        "an award-winning travel photograph",
        "a stunning ocean coastline at sunset",
        "wildflowers in an alpine meadow",
    ]
    public static let beautyNegative = [
        "a parked car, truck or camper van",
        "the inside of a vehicle",
        "a cluttered everyday snapshot",
        "a blurry dark photo",
        "a screenshot, receipt or document",
    ]
    public static let dupSimilarity: Float = 0.95   // consecutive shots this alike are the same picture (bursts ~0.99)
    public static let dupMaxGap = 60.0

    /// Average, over moments with a keeper example ("heart"), of (heart - the rest of its moment): the subject cancels
    /// out, so this learns what makes a keeper stand out from its moment, not what you like to photograph. extra: (winner - loser)
    /// from this-or-that picks, each counted Quality.pairWeight times. Nothing to learn from: nil.
    /// `rows`: which matrix rows the hearts and moments describe, in their order (nil: every row).
    public static func keeperDirection(_ mat: Vectors, rows: [Int]? = nil, hearts y: [Bool], moments mom: [Int], extra: [[Float]] = []) -> [Float]? {
        var diffs: [[Float]] = []
        for d in extra { for _ in 0..<Quality.pairWeight { diffs.append(d) } }
        let n = rows?.count ?? mat.count
        func row(_ i: Int) -> Int { rows?[i] ?? i }
        var byMoment: [Int: [Int]] = [:]
        for i in 0..<n { byMoment[mom[i], default: []].append(i) }
        let withHeart = Set((0..<n).filter { y[$0] }.map { mom[$0] })
        for m in withHeart.sorted() {
            let idx = byMoment[m]!
            let pos = idx.filter { y[$0] }, neg = idx.filter { !y[$0] }
            if !neg.isEmpty {
                let a = mat.meanFloat32(pos.map(row)), b = mat.meanFloat32(neg.map(row))
                diffs.append(zip(a, b).map { $0 - $1 })
            }
        }
        guard let first = diffs.first else { return nil }
        var acc = [Float](repeating: 0, count: first.count)
        for d in diffs { for k in acc.indices { acc[k] += d[k] } }
        return acc.map { $0 / Float(diffs.count) }
    }

    public struct Scores: Sendable {
        public var ids: [String]
        public var keeper: [Double]?          // assets.taste
        public var keeperPct: [Double]?       // assets.taste_pct
        public var beauty: [Double]
        public var suggest: [Double]          // NaN for utility photos
        public var suggestPct: [Double]
        public var weights: Quality.Weights
        public var hearts: Int                // favorites among the ranked photos (worker.rank's "hearts")
        public var utility: Int
    }

    /// Computes the scores for every embedded photo (not screenshots, not videos). Writes nothing. No embedded photos
    /// (a videos-only index): no scores, and `ids` is empty. `matrix`: the embeddings already in memory (a
    /// SearchLibrary's), so the phone doesn't hold a second copy; rows outside the ranked photos are skipped, and when
    /// there are none the matrix is used as is. nil loads them from the index.
    public static func rank(_ store: IndexStore, vectors: TextVectors, matrix: Vectors? = nil) throws -> Scores {
        struct M { var favorite: Int; var moment: Int?; var aesthetic, vision: Double?; var utility: Int? }
        var meta: [String: M] = [:]
        try store.db.each("SELECT uuid, favorite, moment, aesthetic, vision_aesthetic, utility FROM assets WHERE is_screenshot = 0 AND kind = 0") { c in
            if let u = c.string(0) { meta[u] = M(favorite: c.int(1) ?? 0, moment: c.int(2), aesthetic: c.double(3), vision: c.double(4), utility: c.int(5)) }
        }
        // The ranked rows of the matrix, by position: never a copy of it (the phone has none to spare). Products are
        // taken over the whole matrix and then picked, which gives each row the same value as on a copy.
        let mat = try matrix ?? store.loadVectors()
        let keep = (0..<mat.count).filter { meta[mat.ids[$0]] != nil }
        func pick<T>(_ full: [T]) -> [T] { keep.count == mat.count ? full : keep.map { full[$0] } }
        let ids = pick(mat.ids)
        guard !ids.isEmpty else {
            return Scores(ids: [], keeper: nil, keeperPct: nil, beauty: [], suggest: [], suggestPct: [],
                          weights: Quality.weights(hearts: 0), hearts: 0, utility: 0)
        }
        let m = ids.map { meta[$0]! }
        let examples = try Quality.keeperExamples(store)
        let y = ids.map(examples.contains)
        let mom = m.map { $0.moment ?? -1 }
        var pos: [String: Int] = [:]
        for (i, u) in ids.enumerated() { pos[u] = keep[i] }
        let pairs = try store.pairs().compactMap { p -> [Float]? in
            guard let w = pos[p.winner], let l = pos[p.loser] else { return nil }
            return zip(mat.row(w), mat.row(l)).map { $0 - $1 }
        }
        let hearts = m.filter { $0.favorite != 0 }.count
        var w = Quality.weights(hearts: y.filter { $0 }.count, pairs: pairs.count)
        var keeper: [Double]?
        if w.keeper > 0, let d = keeperDirection(mat, rows: keep, hearts: y, moments: mom, extra: pairs), d.allSatisfy(\.isFinite) {
            keeper = pick(mat.dot(d)).map(Double.init)
        }
        if keeper == nil { w = Quality.weights(hearts: 0) }
        let bp = pick(mat.dot(vectors.mean(beautyPositive))), bn = pick(mat.dot(vectors.mean(beautyNegative)))
        let beauty = zip(bp, bn).map { Double($0 - $1) }
        let quality = Quality.combined(vision: m.map { $0.vision ?? .nan }, photos: m.map { $0.aesthetic ?? .nan })
        let zb = Stats.zWorker(beauty), zq = Stats.zWorker(quality), zk = keeper.map(Stats.zWorker)
        let utility = m.map { ($0.utility ?? 0) != 0 }
        let suggest = (0..<ids.count).map { i -> Double in
            utility[i] ? .nan : w.beauty * zb[i] + w.quality * zq[i] + (zk.map { w.keeper * $0[i] } ?? 0)
        }
        return Scores(ids: ids, keeper: keeper, keeperPct: keeper.map(Stats.rankFraction), beauty: beauty, suggest: suggest,
                      suggestPct: Stats.percentile(suggest), weights: w, hearts: hearts, utility: utility.filter { $0 }.count)
    }

    /// Stores the scores as worker.rank() does: every other asset's scores are cleared.
    public static func write(_ s: Scores, to store: IndexStore, now: Double = Date().timeIntervalSince1970) throws {
        func f(_ x: Double?) -> SQLValue { x.map { $0.isFinite ? .real($0) : .null } ?? .null }
        try store.db.transaction {
            try store.db.exec("UPDATE assets SET taste = NULL, taste_pct = NULL, beauty = NULL, suggest = NULL, suggest_pct = NULL")
            let st = try store.db.statement("UPDATE assets SET taste = ?, taste_pct = ?, beauty = ?, suggest = ?, suggest_pct = ? WHERE uuid = ?")
            for (i, u) in s.ids.enumerated() {
                try st.run(f(s.keeper?[i]), f(s.keeperPct?[i]), f(s.beauty[i]), f(s.suggest[i]), f(s.suggestPct[i]), u)
            }
            try store.setMeta("taste_ranked_at", String(now))
            let w = String(format: "{\"beauty\": %@, \"keeper\": %@, \"quality\": %@}", py(s.weights.beauty), py(s.weights.keeper), py(s.weights.quality))
            try store.setMeta("suggest_weights", w)
        }
    }

    private static func py(_ x: Double) -> String { x == x.rounded() ? String(format: "%.1f", x) : String(x) }

    /// Near-identical consecutive shots share a dup_group: same moment, under a minute apart, Gemma similarity
    /// >= 0.95. Returns uuid -> group, numbered from 1 in time order (worker.group_duplicates).
    public static func duplicateGroups(_ store: IndexStore, matrix: Vectors? = nil) throws -> [String: Int] {
        struct R { let uuid: String; let moment: Int?; let created: Double? }
        var rows: [R] = []
        try store.db.each("SELECT uuid, moment, created FROM assets WHERE is_screenshot = 0 ORDER BY created") { c in
            rows.append(R(uuid: c.string(0) ?? "", moment: c.int(1), created: c.double(2)))
        }
        let mat = try matrix ?? store.loadVectors(rows.map(\.uuid))
        var pos: [String: Int] = [:]
        for (i, u) in mat.ids.enumerated() { pos[u] = i }
        var group: [String: Int] = [:], gid = 0
        var prev: R?
        for r in rows {
            var same = false
            if let p = prev, let a = pos[r.uuid], let b = pos[p.uuid], r.moment == p.moment,
               (r.created ?? 0) - (p.created ?? 0) <= dupMaxGap {
                same = mat.dot(mat.row(b), rows: [a])[0] >= dupSimilarity
            }
            if !same { gid += 1 }
            group[r.uuid] = gid
            prev = r
        }
        return group
    }

    public static func writeDuplicateGroups(_ groups: [String: Int], to store: IndexStore) throws {
        try store.db.transaction {
            let st = try store.db.statement("UPDATE assets SET dup_group = ? WHERE uuid = ?")
            for (u, g) in groups { try st.run(g, u) }
        }
    }

    /// The whole rank op: scores, then near-duplicate groups, both written to the index (never to Photos). With no
    /// embedded photos the scores are left as they are, and videos still get their near-duplicate groups.
    public static func rankAndWrite(_ store: IndexStore, embedder: some TextEmbedder, matrix: Vectors? = nil) async throws -> Scores {
        let v = try await TextVectors.fetch(beautyPositive + beautyNegative, with: embedder)
        return try rankAndWrite(store, vectors: v, matrix: matrix)
    }

    /// The same with the description vectors already embedded.
    public static func rankAndWrite(_ store: IndexStore, vectors v: TextVectors, matrix: Vectors? = nil) throws -> Scores {
        let s = try rank(store, vectors: v, matrix: matrix)
        if !s.ids.isEmpty { try write(s, to: store) }
        try writeDuplicateGroups(try duplicateGroups(store, matrix: matrix), to: store)
        return s
    }
}
