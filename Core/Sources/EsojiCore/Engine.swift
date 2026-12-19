import Foundation

/// The search engine (searcheval/engine.py rank()): filters, then a fused score. See that file's module doc for what
/// each part does and why; the constants here are its constants, tuned on the search eval.
public enum Engine {
    public static let coverageWeight = 1.0
    public static let captionBlend = 0.4     // share of a captioned photo's meaning score that comes from its caption
    public static let labelWeight = 0.8
    public static let soundWeight = 1.0
    public static let marginGate = 0.10      // strong match: clearly closer to the request than to a generic "a photo"
    public static let strongFirst = true
    public static let avoidTau = 1.0
    public static let avoidWeight = 1.5
    public static let avoidClearZ = 2.0
    public static let avoidMargin = 0.03
    public static let likeWeight = 0.65
    public static let likeGate = 1.0
    public static let coverageGate = 0.66    // share of words for 3+ word queries; 1- and 2-word queries need every word
    public static let altWeight = 0.9        // an alternative phrasing counts a little less than the main one
    public static let generic = ["a photo", "a picture", "an everyday snapshot", "an image"]

    /// engine.named(): this name is one of the people in a photo ("A Name|Another Name"): the whole name or whole words
    /// of it, case-insensitive, so "Dan" finds "Dan Example" and never "Jordan".
    public static func named(_ name: String, _ people: String?) -> Bool {
        guard let people, !people.isEmpty, !Py.strip(name).isEmpty else { return false }
        return WholeWord(name).matches(Py.scalars(Py.lower(people)))
    }
}

public struct Ranked: Sendable {
    public var ids: [String]
    public var strong: Int                   // how many of ids (from the top) are strong matches
    public var seek: [String: Double]        // video uuid -> second of its best moment
    public var total: Int                    // items that passed the filters
    /// The ranked photos' scores in order. As in the Python, screenshots that join the strong matches have no score,
    /// so after them ids and scores no longer line up.
    public var scores: [Double] = []
    public var avoided = 0                   // items that clearly look like `avoid`, moved below the strong matches
    public var unmatchedPlaces: [String] = []
    public var unmatchedNear = false         // the plan's `near` matched no photo with GPS, so it didn't filter
}

extension SearchLibrary {
    /// The texts rank() needs vectors for.
    public func textsNeeded(_ plan: Plan) -> [String] {
        guard plan.kind != "screenshot" else { return [] }
        var t: [String] = []
        if let text = plan.text { t.append(text); if let g = plan.gateText { t.append(g) }; t += plan.queries }
        if genericSim == nil && (plan.text != nil || !plan.avoids.isEmpty) { t += Engine.generic }
        if let s = plan.sound, audio != nil { t.append(s) }
        t += plan.avoids
        return Words.unique(t)
    }

    /// Embeds what the plan needs, then ranks.
    public func rank(_ plan: Plan, k: Int = 600, captions: Bool = true, prefixLast: Bool = false,
                     embedder: some TextEmbedder) async throws -> Ranked {
        let v = try await TextVectors.fetch(textsNeeded(plan), with: embedder)
        return try rank(plan, k: k, captions: captions, prefixLast: prefixLast, vectors: v)
    }

    /// Filters (people, places, dates, kind), then the fused ranking. `vectors` holds every text in textsNeeded(plan).
    public func rank(_ plan: Plan, k: Int = 600, captions: Bool = true, prefixLast: Bool = false,
                     vectors: TextVectors) throws -> Ranked {
        if plan.kind == "screenshot" { return rankShots(plan, k: k, prefixLast: prefixLast) }
        let n = ids.count
        var mask = [Bool](repeating: true, count: n)
        var filtered = false
        func and(_ m: [Bool]) { for i in 0..<n where !m[i] { mask[i] = false } }
        // whole names and whole words of a name (Engine.named): "Dan" never finds "Jordan"
        for name in plan.people {
            and(peopleMatch(name)); filtered = true
        }
        for name in plan.notPeople {
            and(peopleMatch(name).map { !$0 })
        }
        if let t = Dates.engineTimestamp(plan.dateFrom) { and(created.map { $0 >= t }); filtered = true }
        if let t = Dates.engineTimestamp(plan.dateTo, end: true) { and(created.map { $0 <= t }); filtered = true }
        if plan.kind == "photo" || plan.kind == "video" { let want = plan.kind == "photo" ? 0 : 1; and(kind.map { $0 == want }) }
        if plan.favorite { and(favorite.map { $0 > 0 }); filtered = true }
        if plan.nobody { and(people.map(\.isEmpty)) }
        if !plan.notPlaces.isEmpty { and(placeMask(resolvePlaces(plan.notPlaces)).map { !$0 }) }
        if !plan.exclude.isEmpty { let gone = Set(plan.exclude); and(ids.map { !gone.contains($0) }) }
        var withinPos: [String: Int]?
        if !plan.within.isEmpty {
            var w: [String: Int] = [:]
            for (i, u) in plan.within.enumerated() { w[u] = i }      // a repeated id keeps its last place, as a dict
            withinPos = w
            and(ids.map { w[$0] != nil }); filtered = true
        }
        var unmatched: [String] = []
        if !plan.places.isEmpty {
            let pm = placeMask(resolvePlaces(plan.places))
            if (0..<n).contains(where: { mask[$0] && pm[$0] }) {   // a place the index doesn't know shouldn't empty the result
                and(pm); filtered = true
            } else {
                unmatched = plan.places
            }
        }
        var unmatchedNear = false
        if let near = plan.near, let box = Search.nearBox((near.lat, near.lon, near.km)) {
            // as places: a point no photo was taken near (or a library without GPS) shouldn't empty the result
            let nm = (0..<n).map { Search.kmBetween(box.lat, box.lon, lat[$0], lon[$0]) <= box.km }
            if (0..<n).contains(where: { mask[$0] && nm[$0] }) { and(nm); filtered = true } else { unmatchedNear = true }
        }
        let idx = (0..<n).filter { mask[$0] }
        guard !idx.isEmpty else { return Ranked(ids: [], strong: 0, seek: [:], total: 0, unmatchedPlaces: unmatched, unmatchedNear: unmatchedNear) }
        let m = idx.count

        var score = [Double](repeating: 0, count: m)
        var seek: [String: Double] = [:]
        var hasSignal = false
        var strongMask = [Bool](repeating: false, count: m)
        if genericSim == nil && (plan.text != nil || !plan.avoids.isEmpty) {
            genericSim = mat.dot(vectors.mean(Engine.generic))
        }
        let gsimAll = genericSim
        func generic(_ j: Int) -> Double { Double(gsimAll![idx[j]]) }
        var zi = [Double](repeating: 0, count: m)
        if let text = plan.text {
            hasSignal = true
            let r = meaning(idx, vectors[text], captions: captions)
            zi = r.z; seek = r.seek
            let gsim = plan.gateText.map { mat.dot(vectors[$0], rows: idx).map(Double.init) } ?? r.sim
            for j in 0..<m where gsim[j] - generic(j) >= Engine.marginGate { strongMask[j] = true }
            // fan-out: each alternative phrasing can lift the photos it matches best, and one it clearly matches is
            // a strong match too
            for alt in plan.queries {
                let a = meaning(idx, vectors[alt], captions: captions)
                for j in 0..<m {
                    zi[j] = max(zi[j], Engine.altWeight * a.z[j])
                    if a.sim[j] - generic(j) >= Engine.marginGate { strongMask[j] = true }
                }
            }
        }
        let liked = plan.like.compactMap { pos[$0] }
        if !liked.isEmpty {
            // Rocchio: the mean of the chosen photos' vectors stands for "like these"
            var c = mat.meanFloat32(liked)
            let norm = c.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
            c = c.map { $0 / (norm + 1e-9) }
            let sl = mat.dot(c, rows: idx).map(Double.init)
            let zl = Stats.z(sl)
            zi = plan.text != nil ? (0..<m).map { (1 - Engine.likeWeight) * zi[$0] + Engine.likeWeight * zl[$0] } : zl
            let bar = Double(mat.dot(c, rows: liked).min()!)
            let likedSet = Set(liked)
            for j in 0..<m where (sl[j] >= bar && zl[j] >= Engine.likeGate) || likedSet.contains(idx[j]) { strongMask[j] = true }
            hasSignal = true
        }
        if plan.text != nil || !liked.isEmpty { for j in 0..<m { score[j] += zi[j] } }
        let words = plan.words.isEmpty ? Words.contentWords(plan.text) : plan.words
        if !words.isEmpty && liked.isEmpty {
            hasSignal = true
            let covAll = coverage(words, prefixLast: prefixLast)
            let gate = words.count >= 3 ? Engine.coverageGate : 0.999
            let boost = plan.text == nil ? 3.0 : 1.0
            for j in 0..<m {
                let cov = covAll[idx[j]]
                if cov >= gate { strongMask[j] = true }
                score[j] += Engine.coverageWeight * pow(cov, 1.5) * boost
            }
        }
        if let sound = plan.sound, let audio {
            hasSignal = true
            let b = audio.best(vectors[sound], n: n)
            let bi = idx.map { b.sim[$0] }
            let zfin = Stats.z(bi.map { $0.isFinite ? $0 : .nan })
            for j in 0..<m {
                let zs = bi[j].isFinite ? zfin[j] : -1.0
                score[j] += Engine.soundWeight * zs
                if zs > 2.5 { strongMask[j] = true }
                if bi[j].isFinite && zs > 1.5 { seek[ids[idx[j]]] = b.t[idx[j]] }
            }
        }
        var clearAvoid = [Bool](repeating: false, count: m)
        for a in plan.avoids {
            let asim = mat.dot(vectors[a], rows: idx).map(Double.init)
            let za = Stats.z(asim)
            for j in 0..<m {
                score[j] -= Engine.avoidWeight * max(0, za[j] - Engine.avoidTau)
                let margin = asim[j] - generic(j)
                if za[j] > Engine.avoidTau && (margin >= Engine.marginGate || (za[j] >= Engine.avoidClearZ && margin >= Engine.avoidMargin)) {
                    clearAvoid[j] = true
                }
            }
        }
        if !plan.labels.isEmpty {
            hasSignal = true
            let hits = try ftsHits("labels", plan.labels)
            for j in 0..<m where hits.contains(ids[idx[j]]) { score[j] += Engine.labelWeight }
        }
        var notBest = [Bool](repeating: false, count: m)
        if plan.quality {
            hasSignal = true
            if plan.kind == "video" {
                let good = Stats.z(idx.map { kind[$0] == 1 ? videoScore[$0] : .nan })
                for j in 0..<m { score[j] += 1.2 * good[j] }
            } else {
                // many hearts: 0.8 keeper + 0.4 quality; few: quality takes over what the keeper can't carry yet
                let kp = idx.map { keeper[$0] }
                let s = kp.contains(where: \.isFinite) ? keeperStrength : 0
                let zk = Stats.z(kp), zq = Stats.z(idx.map { quality[$0] })
                for j in 0..<m {
                    score[j] += 0.8 * s * zk[j] + (0.4 + 0.4 * (1 - s)) * zq[j]
                    notBest[j] = utility[idx[j]]           // a receipt is never one of "the best"
                    if notBest[j] { score[j] -= 2.0 }
                }
            }
        }
        if !hasSignal, let w = withinPos {
            for j in 0..<m { score[j] -= Double(w[ids[idx[j]]]!) / Double(max(w.count, 1)) }   // as it was
        } else if !hasSignal {
            for j in 0..<m { score[j] += created[idx[j]] / 1e10 }                             // newest first
        }
        if !hasSignal || (plan.text == nil && words.isEmpty && plan.sound == nil && liked.isEmpty) {
            strongMask = [Bool](repeating: true, count: m)   // a pure filter or "best of": everything fits
        }
        for j in 0..<m { strongMask[j] = strongMask[j] && !clearAvoid[j] && !notBest[j] }
        let o = (0..<m).sorted { a, b in
            if Engine.strongFirst && strongMask[a] != strongMask[b] { return strongMask[a] }
            return score[a] != score[b] ? score[a] > score[b] : a < b
        }
        var strong = strongMask.filter { $0 }.count
        var out = o.prefix(k).map { ids[idx[$0]] }
        let sSorted = o.prefix(k).map { score[$0] }
        // screenshots whose text contains every word of the query join the strong matches
        if !words.isEmpty && !shots.isEmpty && !filtered && plan.kind != "photo" && plan.kind != "video" {
            let sc = coverage(words, prefixLast: prefixLast, shots: true)
            let full = (0..<shots.count).filter { sc[$0] >= 0.999 }
            if !full.isEmpty {
                let extra = full.sorted { shotCreated[$0] != shotCreated[$1] ? shotCreated[$0] > shotCreated[$1] : $0 < $1 }
                    .prefix(50).map { shots[$0] }
                out = Array(out.prefix(strong)) + extra + Array(out.dropFirst(strong))
                strong += extra.count
                out = Array(out.prefix(k))
            }
        }
        let shown = Set(out)
        return Ranked(ids: out, strong: min(strong, out.count), seek: seek.filter { shown.contains($0.key) }, total: m,
                      scores: sSorted, avoided: clearAvoid.filter { $0 }.count, unmatchedPlaces: unmatched, unmatchedNear: unmatchedNear)
    }

    /// How well each item looks like q: z-scored picture similarity (a video as well as its best moment), blended
    /// with its caption's. Returns (z, raw similarity, video uuid -> second of that moment).
    func meaning(_ idx: [Int], _ q: [Float], captions: Bool) -> (z: [Double], sim: [Double], seek: [String: Double]) {
        var seek: [String: Double] = [:]
        var sim = mat.dot(q, rows: idx).map(Double.init)
        if let frames {
            let b = frames.best(q, n: ids.count)
            for (j, i) in idx.enumerated() where b.sim[i].isFinite {
                sim[j] = max(sim[j], b.sim[i])
                seek[ids[i]] = b.t[i]
            }
        }
        var z = Stats.z(sim)
        if captions, let cap {
            let hc = idx.map { hasCap[$0] }
            if hc.filter({ $0 }).count >= 50 {
                // The caption is text, so compare text with text, blended into the picture score (see engine.py)
                let rows = zip(idx, hc).filter(\.1).map(\.0)
                let zc = Stats.z(cap.dot(q, rows: rows).map(Double.init))
                var k = 0
                for j in 0..<idx.count where hc[j] {
                    z[j] = (1 - Engine.captionBlend) * z[j] + Engine.captionBlend * zc[k]; k += 1
                }
            }
        }
        return (z, sim, seek)
    }

    func rankShots(_ plan: Plan, k: Int, prefixLast: Bool) -> Ranked {
        let words = plan.words.isEmpty ? Words.contentWords(plan.text) : plan.words
        guard !shots.isEmpty else { return Ranked(ids: [], strong: 0, seek: [:], total: 0) }
        let cov = words.isEmpty ? [Double](repeating: 0, count: shots.count) : coverage(words, prefixLast: prefixLast, shots: true)
        let from = Dates.engineTimestamp(plan.dateFrom), to = Dates.engineTimestamp(plan.dateTo, end: true)
        var idx = (0..<shots.count).filter { j in
            (from.map { shotCreated[j] >= $0 } ?? true) && (to.map { shotCreated[j] <= $0 } ?? true) && (words.isEmpty || cov[j] > 0)
        }
        idx.sort { a, b in
            if cov[a] != cov[b] { return cov[a] > cov[b] }
            if shotCreated[a] != shotCreated[b] { return shotCreated[a] > shotCreated[b] }
            return a < b
        }
        let top = Array(idx.prefix(k))
        let out = top.map { shots[$0] }
        let strong = words.isEmpty ? out.count : top.filter { cov[$0] >= 0.999 }.count
        return Ranked(ids: out, strong: strong, seek: [:], total: idx.count)
    }
}

extension Vectors {
    /// Mean of these rows summed in float32 row by row, as numpy's mat[rows].mean(0).
    func meanFloat32(_ rows: [Int]) -> [Float] {
        var acc = [Float](repeating: 0, count: dim)
        storage.withUnsafeBufferPointer { s in
            for i in rows { for d in 0..<dim { acc[d] += s[i * dim + d] } }
        }
        return acc.map { $0 / Float(rows.count) }
    }
}
