import Foundation

/// Find More Like These, and saved sets: photos you chose, used as a target for what to find (taste/sets.py).
///
/// A small set (under smallSet photos) ranks by each photo's closest match to any one photo in the set, so a mixed
/// set finds more of each kind, not the blur between them. A larger set: the mean of its knnLarge closest matches,
/// plus half a z-score of a learned direction (the set's mean minus the library's). Photos like ones you turned
/// down are pushed down; Apple's aesthetic nudges the order a little. A saved set is a name (the sets table) and
/// feedback rows with context "set:N". Nothing here reads or writes Photos.
public enum Sets {
    public static let smallSet = 20
    public static let knnLarge = 3
    public static let directionWeight = 0.5
    public static let qualityNudge = 0.1
    public static let alreadySim: Float = 0.95   // this alike to a photo in the set = the same shot: never a result
    public static let strongSim: Float = 0.75
    public static let maxResults = 300
    public static let maxMatched = 1000          // a bigger set is matched against 1,000 of its photos, spread evenly
    public static let negativePush = 0.8         // living.NEGATIVE_PUSH

    /// At most maxMatched of these, evenly spaced (the same ones every time).
    static func spread(_ idx: [Int]) -> [Int] {
        guard idx.count > maxMatched else { return idx }
        // np.linspace(0, n - 1, maxMatched).astype(int)
        let n = idx.count
        return (0..<maxMatched).map { k in
            let v = k == maxMatched - 1 ? Double(n - 1) : Double(k) * (Double(n - 1) / Double(maxMatched - 1))
            return idx[Int(v)]
        }
    }

    /// Every row's similarity to its closest row of P, and the mean of its k closest, a few thousand rows at a time.
    static func nearest(_ mat: Vectors, _ P: Vectors, k: Int) -> (closest: [Float], knn: [Float]) {
        let pt = P.transposed(), pc = P.count
        var closest = [Float](repeating: 0, count: mat.count), knn = closest
        for a in stride(from: 0, to: mat.count, by: 4096) {
            let b = min(a + 4096, mat.count)
            let S = mat.block(a, b, times: pt, pCount: pc)
            for r in 0..<(b - a) {
                let row = S[r * pc..<(r + 1) * pc]
                if k > 1 {
                    var top = [Float](repeating: -.infinity, count: k)     // descending
                    for v in row where v > top[k - 1] {
                        var i = k - 1
                        while i > 0 && top[i - 1] < v { top[i] = top[i - 1]; i -= 1 }
                        top[i] = v
                    }
                    closest[a + r] = top[0]
                    // np.partition(...)[:, -k:] holds the k largest, smallest first; numpy sums them in that order
                    knn[a + r] = top.reversed().reduce(Float(0), +) / Float(k)
                } else {
                    closest[a + r] = row.max()!
                    knn[a + r] = closest[a + r]
                }
            }
        }
        return (closest, knn)
    }

    /// (score, closest) for every row of `mat`: how much it looks like the photos at `pos`, pushed away from those
    /// at `neg`. `closest` is the plain similarity to the nearest photo in the set.
    public static func scores(_ mat: Vectors, positives pos: [Int], negatives neg: [Int] = [], quality: [Double]? = nil) -> (score: [Double], closest: [Float]) {
        let P = mat.rows(spread(pos))
        let k = pos.count < smallSet ? 1 : min(knnLarge, P.count)
        let (closest, knn) = nearest(mat, P, k: k)
        var score: [Double]
        if pos.count < smallSet {
            score = Stats.zSets(closest.map(Double.init))
        } else {
            let a = mat.meanFloat32(pos), b = mat.meanFloat32(Array(0..<mat.count))
            var d = zip(a, b).map { $0 - $1 }
            let norm = d.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
            d = d.map { $0 / (norm + 1e-9) }
            let zk = Stats.zSets(knn.map(Double.init)), zd = Stats.zSets(mat.dot(d).map(Double.init))
            score = zip(zk, zd).map { $0 + directionWeight * $1 }
        }
        if !neg.isEmpty {
            // only photos more like a turned-down one than usual are pushed: being unlike it earns nothing
            let zn = Stats.zSets(nearest(mat, mat.rows(spread(neg)), k: 1).closest.map(Double.init))
            for i in score.indices { score[i] -= negativePush * max(zn[i], 0) }
        }
        if let quality, quality.contains(where: \.isFinite) {
            let zq = Stats.zSets(quality)
            for i in score.indices { score[i] += qualityNudge * zq[i] }
        }
        return (score, closest)
    }

    static func clean(_ uuids: [String]) -> [String] { Words.unique(uuids.filter { !$0.isEmpty }) }

    public struct Result: Sendable {
        public var uuids: [String]
        public var strong: Int
        public var set: Int
        public var turnedDown: Int
        public var scores: [Double]            // aligned with uuids
        public var error: String?
    }

    /// Photos like these, best first: never the set's own photos, the ones turned down, or near-copies of either
    /// (same near-duplicate group, or 0.95 alike); one per near-duplicate group. Videos find videos when the set has
    /// videos, photos find photos.
    public static func moreLike(_ lib: SearchLibrary, positives: [String], negatives: [String] = [], limit: Int = maxResults) -> Result {
        let posU = clean(positives)
        let posSet = Set(posU)
        let negU = clean(negatives).filter { !posSet.contains($0) }
        let pos = posU.compactMap { lib.pos[$0] }, neg = negU.compactMap { lib.pos[$0] }
        guard !pos.isEmpty else {
            return Result(uuids: [], strong: 0, set: 0, turnedDown: 0, scores: [],
                          error: "These photos aren't understood yet. Try again once indexing gets to them.")
        }
        let (score, closest) = scores(lib.mat, positives: pos, negatives: neg, quality: lib.quality)
        let kinds = Set(pos.map { lib.kind[$0] })
        var ok = (0..<lib.ids.count).map { kinds.contains(lib.kind[$0]) && closest[$0] < alreadySim }
        for i in pos + neg { ok[i] = false }
        var taken = Set((pos + neg).map { lib.dup[$0] }.filter { $0 >= 0 })
        var out: [String] = [], outScores: [Double] = [], strong = 0
        for j in Stats.descending(score) where ok[j] {
            let d = lib.dup[j]
            if d >= 0 {
                if taken.contains(d) { continue }
                taken.insert(d)
            }
            out.append(lib.ids[j]); outScores.append(score[j])
            if closest[j] >= strongSim { strong += 1 }
            if out.count >= limit { break }
        }
        return Result(uuids: out, strong: strong, set: pos.count, turnedDown: neg.count, scores: outScores)
    }

    /// Suggested Hearts ranked by how much each recent photo looks like a set or an album, instead of by the keeper
    /// score: recent photos you haven't hearted, at most `perMoment` per moment and one per near-duplicate group, the
    /// top `keepFraction`. Never a photo in the set, one you said "Not this one" to, or a near-identical shot of one
    /// you hearted in the same moment (Suggest.nearFavorites).
    public static func suggestLike(_ store: IndexStore, _ lib: SearchLibrary, positives: [String] = [], setID: Int? = nil,
                                   days: Int = 183, perMoment: Int = 2, keepFraction: Double = 0.5, limit: Int = 600,
                                   now: Double = Date().timeIntervalSince1970) throws -> [String] {
        var positives = positives, negU: [String] = []
        if let setID { (positives, negU) = try members(store, setID) }
        let pos = clean(positives).compactMap { lib.pos[$0] }
        guard !pos.isEmpty else { return [] }
        let neg = negU.compactMap { lib.pos[$0] }
        let since = now - Double(days) * 86400
        let (score, closest) = scores(lib.mat, positives: pos, negatives: neg, quality: lib.quality)
        var ok = (0..<lib.ids.count).map { lib.kind[$0] == 0 && lib.favorite[$0] == 0 && lib.created[$0] >= since && closest[$0] < alreadySim }
        for i in pos + neg { ok[i] = false }
        let never = try store.negatives(["hearts"] + store.lensContexts())
        let cand = (0..<lib.ids.count).filter { ok[$0] && !never.contains(lib.ids[$0]) }
        guard !cand.isEmpty else { return [] }
        let moment = try store.moments(cand.map { lib.ids[$0] })
        var taken = Set(pos.map { lib.dup[$0] }.filter { $0 >= 0 })
        let covered = try Suggest.nearFavorites(store, cand.map { (lib.ids[$0], moment[lib.ids[$0]] ?? nil, lib.dup[$0] >= 0 ? lib.dup[$0] : nil) })
        var per: [Int?: Int] = [:], picked: [String] = []
        let order = cand.indices.sorted { score[cand[$0]] != score[cand[$1]] ? score[cand[$0]] > score[cand[$1]] : $0 < $1 }
        for c in order {
            let j = cand[c]
            let d = lib.dup[j], m = moment[lib.ids[j]] ?? nil
            if (d >= 0 && taken.contains(d)) || covered.contains(lib.ids[j]) { continue }
            if per[m, default: 0] >= perMoment { continue }
            if d >= 0 { taken.insert(d) }
            per[m, default: 0] += 1
            picked.append(lib.ids[j])
        }
        let cut = keepFraction < 1 ? max(1, Int(Double(picked.count) * keepFraction)) : picked.count
        return Array(picked.prefix(min(cut, limit)))
    }

    // MARK: saved sets

    public static func context(_ id: Int) -> String { "set:\(id)" }

    /// (in the set, turned down), each in the order first added; the latest signal for a photo wins.
    public static func members(_ store: IndexStore, _ id: Int) throws -> (positive: [String], negative: [String]) {
        let (pos, neg) = try store.feedback(context(id))
        var first: [String: Int] = [:], n = 0
        try store.db.each("SELECT uuid FROM feedback WHERE context = ? ORDER BY id", [context(id)]) { c in
            if let u = c.string(0), first[u] == nil { first[u] = n }
            n += 1
        }
        return (pos.sorted { first[$0]! < first[$1]! }, neg.sorted { first[$0]! < first[$1]! })
    }

    public struct Saved: Sendable { public let id: Int; public let name: String; public let count: Int; public let created: Double }

    public static func list(_ store: IndexStore) throws -> [Saved] {
        try store.db.query("SELECT id, name, created FROM sets ORDER BY name COLLATE NOCASE").map { r in
            let id = r.int("id") ?? 0
            return Saved(id: id, name: r.string("name") ?? "", count: try store.feedback(context(id)).positive.count, created: r.double("created") ?? 0)
        }
    }

    static func cleanName(_ name: String) -> String {
        String(name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").unicodeScalars.prefix(120).reduce(into: "") { $0.unicodeScalars.append($1) })
    }

    /// Saves photos (and the ones turned down while looking) as a named set. Returns its id.
    public static func create(_ store: IndexStore, name: String, positives: [String], negatives: [String] = [],
                              now: Double = Date().timeIntervalSince1970) throws -> Int {
        let name = cleanName(name), pos = clean(positives)
        guard !name.isEmpty, !pos.isEmpty else { throw SQLError(description: "A set needs a name and at least one photo.") }
        let ps = Set(pos)
        let neg = clean(negatives).filter { !ps.contains($0) }
        var id = 0
        try store.db.transaction {
            id = Int(try store.db.run("INSERT INTO sets(name, created) VALUES (?, ?)", name, now))
            for (u, s) in pos.map({ ($0, 1) }) + neg.map({ ($0, -1) }) {
                try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, ?, ?)", u, context(id), s, now)
            }
        }
        return id
    }

    public static func rename(_ store: IndexStore, _ id: Int, name: String) throws {
        let name = cleanName(name)
        guard !name.isEmpty else { throw SQLError(description: "A set needs a name.") }
        try store.db.run("UPDATE sets SET name = ? WHERE id = ?", name, id)
    }

    /// The set and everything it learned (its feedback rows). Photos are untouched.
    public static func delete(_ store: IndexStore, _ id: Int) throws {
        try store.db.transaction {
            try store.db.run("DELETE FROM feedback WHERE context = ?", context(id))
            try store.db.run("DELETE FROM sets WHERE id = ?", id)
        }
    }

    /// Thumbs up (+1, into the set) or down (-1, turned down) on results of a saved set.
    public static func teach(_ store: IndexStore, _ id: Int, uuids: [String], signal: Int, now: Double = Date().timeIntervalSince1970) throws {
        guard !(try store.db.query("SELECT 1 FROM sets WHERE id = ?", id)).isEmpty else { throw SQLError(description: "That set was deleted.") }
        try store.db.transaction {
            for u in clean(uuids) {
                try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, ?, ?)", u, context(id), signal > 0 ? 1 : -1, now)
            }
        }
    }

    public static func moreLikeSaved(_ store: IndexStore, _ lib: SearchLibrary, _ id: Int, limit: Int = maxResults) throws -> Result {
        let (pos, neg) = try members(store, id)
        return moreLike(lib, positives: pos, negatives: neg, limit: limit)
    }
}
