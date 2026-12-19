import Foundation

/// Moments inside videos (the `segments` table): one row per short stretch of picture or sound.
public struct Segments: Sendable {
    public let mat: Vectors
    public let item: [Int]          // library position of each segment's video
    public let t: [Double]          // start second

    /// Each library item's best segment for q: (similarity, start second); -inf where it has none.
    func best(_ q: [Float], n: Int) -> (sim: [Double], t: [Double]) {
        let ss = mat.dot(q)
        var best = [Double](repeating: -.infinity, count: n), bt = [Double](repeating: 0, count: n)
        for (j, s) in ss.enumerated() {
            let i = item[j], v = Double(s)
            if v >= best[i] { best[i] = v; bt[i] = t[j] }      // ties: the later moment, as numpy's ascending assignment
        }
        return (best, bt)
    }
}

/// Everything searchable, loaded once: ids, vectors and the metadata the engine filters on (engine.Library).
/// Screenshots have no picture embedding: they are kept apart, findable by the text in them.
public final class SearchLibrary {
    public let store: IndexStore
    public let ids: [String]
    public let pos: [String: Int]
    public let mat: Vectors
    public let created: [Double]
    public let kind: [Int]
    public let keeper: [Double]                 // assets.taste, NaN where missing
    public let favorite: [Double]
    public let quality: [Double]                // standardised photo quality (Quality.combined)
    public let utility: [Bool]
    public let keeperStrength: Double           // 0..1, how far the keeper score can be trusted
    public let videoScore: [Double]             // good-video score, NaN for photos and unscored videos
    public let dup: [Int]                       // near-duplicate group, -1 when none
    public let people: [String]
    public let places: [String]
    let peopleLower: [[Unicode.Scalar]]
    let placesLower: [[Unicode.Scalar]]
    let cap: Vectors?                           // caption text embeddings, aligned with ids (zeros where none)
    let hasCap: [Bool]
    let postings: [String: [Int]]               // word -> positions (labels, captions, text in the image, places, people)
    public let frames: Segments?
    public let audio: Segments?
    public let shots: [String]
    let shotCreated: [Double]
    let shotPostings: [String: [Int]]
    public let placeNames: [String: Int]        // lowercased place name -> photo count
    public let personNames: [String: Int]
    let placeNameOrder: [String]                // the names in the order the library first has them (Python's dict order)
    let personNameOrder: [String]
    public let owner: String?                   // the person most often in the photos ("me")
    public let pet: String?                     // the named pet ("my dog"): a person whose photos are mostly labelled dog
    public let lat: [Double?]                   // GPS, for a plan's `near`
    public let lon: [Double?]
    var genericSim: [Float]?                    // every item's similarity to a generic "a photo" (cached)
    var placeIndexCache: [String: [(String, String)]]?

    /// since: only items taken after this unix time. screenshotPictures: screenshots join the picture search too (the
    /// phone embeds them and can't read the text in them); the Mac keeps them apart, findable by their text.
    public init(store: IndexStore, since: Double? = nil, screenshotPictures: Bool = false) throws {
        self.store = store
        let db = store.db
        struct Meta { var created, taste, aesthetic, vision, lat, lon: Double?; var kind, utility, favorite, dup: Int?; var people, places, labels: String? }
        var meta: [String: Meta] = [:], order: [String] = []
        try db.each("SELECT uuid, created, kind, people, places, labels, taste, aesthetic, vision_aesthetic, utility, "
                    + "favorite, dup_group, lat, lon FROM assets WHERE (is_screenshot = 0 OR ?) AND created >= ?",
                    [screenshotPictures, since ?? 0]) { c in
            guard let u = c.string(0) else { return }
            if meta[u] == nil { order.append(u) }
            meta[u] = Meta(created: c.double(1), taste: c.double(6), aesthetic: c.double(7), vision: c.double(8),
                           lat: c.double(12), lon: c.double(13),
                           kind: c.int(2), utility: c.int(9), favorite: c.int(10), dup: c.int(11),
                           people: c.string(3), places: c.string(4), labels: c.string(5))
        }
        let mat = try store.loadVectors(order)
        self.mat = mat
        ids = mat.ids
        var pos: [String: Int] = [:]
        for (i, u) in ids.enumerated() { pos[u] = i }
        self.pos = pos
        let m = ids.map { meta[$0]! }
        created = m.map { $0.created ?? 0 }
        kind = m.map { $0.kind ?? 0 }
        keeper = m.map { $0.taste ?? .nan }
        favorite = m.map { Double($0.favorite ?? 0) }
        quality = Quality.combined(vision: m.map { $0.vision ?? .nan }, photos: m.map { $0.aesthetic ?? .nan })
        utility = m.map { ($0.utility ?? 0) > 0 }
        let tables = db.tables()
        let pairs = tables.contains("pairs") ? db.scalarInt("SELECT COUNT(*) FROM pairs") : 0
        let hearts = zip(favorite, kind).filter { $0 > 0 && $1 == 0 }.count
        keeperStrength = Quality.strength(hearts: hearts, pairs: pairs)
        dup = m.map { $0.dup ?? -1 }
        lat = m.map(\.lat)
        lon = m.map(\.lon)
        people = m.map { $0.people ?? "" }
        places = m.map { $0.places ?? "" }
        peopleLower = people.map { Py.scalars(Py.lower($0)) }
        placesLower = places.map { Py.scalars(Py.lower($0)) }

        var caps: [String: String] = [:], ocr: [String: String] = [:]
        var hasCap = [Bool](repeating: false, count: ids.count)
        if tables.contains("captions") {
            var capStore = [Float](repeating: 0, count: ids.count * mat.dim)
            try db.each("SELECT uuid, vec, caption FROM captions") { c in
                guard let u = c.string(0) else { return }
                caps[u] = c.string(2)
                if let i = pos[u], let b = c.blob(1) {
                    var v = Vectors(dim: mat.dim); v.appendFloat16(id: u, b)
                    guard v.count == 1 else { return }
                    for d in 0..<mat.dim { capStore[i * mat.dim + d] = v.storage[d] }
                    hasCap[i] = true
                }
            }
            cap = Vectors(ids: ids, storage: capStore, dim: mat.dim)
        } else {
            cap = nil
        }
        self.hasCap = hasCap
        if tables.contains("ocr") {
            try db.each("SELECT uuid, text FROM ocr WHERE text != ''") { c in
                if let u = c.string(0), let t = c.string(1) { ocr[u] = t }
            }
        }

        // word postings for coverage
        var post: [String: [Int]] = [:]
        for (i, u) in ids.enumerated() {
            let r = m[i]
            var words = Set(Words.tokens(r.labels))
            words.formUnion(Words.tokens(caps[u]))
            words.formUnion(Words.tokens(ocr[u]))
            words.formUnion(Words.tokens((r.places ?? "").replacingOccurrences(of: "|", with: " ")))
            words.formUnion(Words.tokens((r.people ?? "").replacingOccurrences(of: "|", with: " ")))
            for w in words { post[w, default: []].append(i) }
        }
        postings = post

        // screenshots: findable by their text only
        var shots: [String] = [], shotCreated: [Double] = [], sp: [String: [Int]] = [:]
        try db.each("SELECT uuid, created FROM assets WHERE is_screenshot = 1 AND created >= ?", [since ?? 0]) { c in
            guard let u = c.string(0), let t = ocr[u] else { return }
            let j = shots.count
            shots.append(u)
            shotCreated.append(c.double(1) ?? .nan)
            for w in Set(Words.tokens(t)) { sp[w, default: []].append(j) }
        }
        self.shots = shots; self.shotCreated = shotCreated; shotPostings = sp

        var vs = [Double](repeating: .nan, count: ids.count)
        if tables.contains("video_stats") {
            try db.each("SELECT uuid, score FROM video_stats WHERE score IS NOT NULL") { c in
                if let u = c.string(0), let i = pos[u], let s = c.double(1) { vs[i] = s }
            }
        }
        videoScore = vs

        // moments inside videos
        func segments(_ kind: String) throws -> Segments? {
            guard tables.contains("segments") else { return nil }
            var v = Vectors(dim: mat.dim), item: [Int] = [], t: [Double] = []
            try db.each("SELECT uuid, t0, vec FROM segments WHERE kind = ? ORDER BY uuid, t0", [kind]) { c in
                guard let u = c.string(0), let i = pos[u], let b = c.blob(2) else { return }
                let before = v.count
                v.appendFloat16(id: u, b)
                if v.count > before { item.append(i); t.append(c.double(1) ?? 0) }
            }
            return v.count > 0 ? Segments(mat: v, item: item, t: t) : nil
        }
        frames = try segments("frames")
        audio = try segments("audio")

        // names for the quick understanding step (engine.Library.load)
        var pc: [String: Int] = [:], nc: [String: Int] = [:], dogs: [String: Int] = [:]
        var po: [String] = [], no: [String] = []
        for r in m {
            for p in (r.places ?? "").split(separator: "|", omittingEmptySubsequences: true) {
                let k = Py.lower(String(p))
                if pc[k] == nil { po.append(k) }
                pc[k, default: 0] += 1
            }
            let labels = Py.lower(r.labels ?? "")
            let isDog = (" " + labels + " ").contains(" dog ") || labels.contains("canine")
            for p in (r.people ?? "").split(separator: "|", omittingEmptySubsequences: true) {
                let k = String(p)
                if nc[k] == nil { no.append(k) }
                nc[k, default: 0] += 1
                if isDog { dogs[k, default: 0] += 1 }
            }
        }
        placeNames = pc
        personNames = nc
        placeNameOrder = po
        personNameOrder = no
        // max() keeps the first of equal counts, in the library's order
        func most(_ names: [String]) -> String? { names.reduce(nil as String?) { best, p in best.map { nc[p]! > nc[$0]! ? p : $0 } ?? p } }
        let pets = no.filter { nc[$0]! >= 20 && Double(dogs[$0] ?? 0) / Double(nc[$0]!) > 0.3 }
        pet = most(pets)
        owner = most(no.filter { !pets.contains($0) })
    }

    /// FTS5 matches in one column of assets_fts (any of the words, as prefixes).
    func ftsHits(_ column: String, _ words: [String]) throws -> Set<String> {
        let q = Words.ftsAny(words)
        guard !q.isEmpty else { return [] }
        var out = Set<String>()
        try store.db.each("SELECT uuid FROM assets_fts WHERE \(column) MATCH ?", [q]) { c in if let u = c.string(0) { out.insert(u) } }
        return out
    }

    /// Share of `words` each item contains (0..1). prefixLast: the last word may be half-typed.
    func coverage(_ words: [String], prefixLast: Bool = false, shots: Bool = false) -> [Double] {
        let post = shots ? shotPostings : postings
        let n = shots ? self.shots.count : ids.count
        var cov = [Double](repeating: 0, count: n)
        guard !words.isEmpty else { return cov }
        for (k, w) in words.enumerated() {
            var hit = [Bool](repeating: false, count: n)
            for i in post[w] ?? [] { hit[i] = true }
            if prefixLast && k == words.count - 1 && Py.len(w) >= 2 {
                let ws = Array(w.unicodeScalars)
                for (v, p) in post where v != w && v.unicodeScalars.starts(with: ws) { for i in p { hit[i] = true } }
            }
            for i in 0..<n where hit[i] { cov[i] += 1 }
        }
        return cov.map { $0 / Double(words.count) }
    }

    /// Items with one of the names among their place words, as whole words (case-insensitive).
    func placeMask(_ names: [String]) -> [Bool] {
        let pats = names.filter { !Py.strip($0).isEmpty }.map(WholeWord.init)
        return placesLower.map { pl in pats.contains { $0.matches(pl) } }
    }

    /// Items with this person among their people (Engine.named: whole names or whole words of one).
    func peopleMatch(_ name: String) -> [Bool] {
        guard !Py.strip(name).isEmpty else { return [Bool](repeating: false, count: peopleLower.count) }
        let w = WholeWord(name)
        return peopleLower.map(w.matches)
    }

    /// What the user wrote, as the library's own place words: a known place as is, else the closest known name.
    func resolvePlaces(_ names: [String]) -> [String] {
        var out: [String] = []
        let known = Array(placeNames.keys)
        let knownLower = known.map(Py.scalars)
        for n in names {
            let nl = Py.strip(Py.lower(n))
            if nl.isEmpty { continue }
            let w = WholeWord(nl)
            if knownLower.contains(where: w.matches) { out.append(nl); continue }
            let close = Difflib.closeMatches(nl, known, n: 2, cutoff: 0.8)
            out += close.isEmpty ? [nl] : close
        }
        return out
    }
}
