import Foundation

/// Remove a Person's faces: the `faces` and `faces_scanned` tables (schema/index.sql, the Mac's format: one row per
/// face, its box 0..1 top-left origin and a fingerprint of the face as float16), the Mac's face ranking
/// (`people.face_matches`, parity-tested) and, for the phone, which has no People names, faces grouped into unnamed
/// people. Only numbers: never an image, never Photos, nothing here hides or deletes anything.
///
/// Two fingerprints exist, named by `meta.faces_model`: the Mac's is Vision's general image feature print (no tag),
/// which ranks well but can't decide "same person" alone; the phone's is a face-identity model (FaceIdentity,
/// "facenet-160/512"). Each has its own grouping numbers (`grouping(for:)`), and the person reviews every photo
/// before anything changes.
public enum Faces {
    /// A face as the scan found it (FaceScan on the Mac and the phone).
    public struct Found: Sendable, Equatable {
        public var idx: Int
        public var x: Double, y: Double, w: Double, h: Double
        public var vec: [Float]
        /// Vision's face capture quality, 0..1 (sharp, frontal, well lit), for the avatar; nil when not measured.
        public var quality: Double?
        public init(idx: Int, x: Double, y: Double, w: Double, h: Double, vec: [Float], quality: Double? = nil) {
            self.idx = idx; self.x = x; self.y = y; self.w = w; self.h = h; self.vec = vec; self.quality = quality
        }
    }

    /// Every face of photos still in the index (people._face_index): photo ids, face numbers, boxes, areas and the
    /// fingerprints as one matrix, in the order the Python reads them.
    public struct Index: Sendable {
        public var uuids: [String] = []
        public var idx: [Int] = []
        public var boxes: [(x: Double, y: Double, w: Double, h: Double)] = []
        public var area: [Double] = []
        /// Capture quality by row, -1 when not measured (the Mac's rows).
        public var quality: [Double] = []
        public var mat: Vectors
        public var count: Int { uuids.count }

        public init(dim: Int = Vectors.defaultDim) { mat = Vectors(dim: dim) }

        /// Faces per photo, by row.
        public func rows(of uuid: String) -> [Int] { uuids.indices.filter { uuids[$0] == uuid } }
    }

    // MARK: The tables

    /// The faces of photos still in `assets` (hidden or deleted photos' faces never count), as people._face_index
    /// reads them: the same join, so rows come in the same order. Rows of another length than the first are skipped
    /// (a fingerprint of another Vision revision never mixes in).
    public static func load(_ store: IndexStore) throws -> Index {
        var dim: Int?
        var rows: [(String, Int, Double?, Double?, Double?, Double?, Data, Double)] = []
        let q = hasQuality(store) ? "q.q" : "NULL"
        let join = hasQuality(store) ? "LEFT JOIN face_quality q ON q.uuid = f.uuid AND q.idx = f.idx" : ""
        try store.db.each("SELECT f.uuid, f.idx, f.w, f.h, f.vec, f.x, f.y, \(q) FROM faces f JOIN assets a USING (uuid) \(join)") { c in
            guard let u = c.string(0), let b = c.blob(4) else { return }
            rows.append((u, c.int(1) ?? 0, c.double(5), c.double(6), c.double(2), c.double(3), Data(b), c.double(7) ?? -1))
        }
        for r in rows where dim == nil { dim = r.6.count / 2 }
        var F = Index(dim: dim ?? Vectors.defaultDim)
        F.mat.reserveCapacity(rows.count)
        for (u, i, x, y, w, h, v, q) in rows where v.count == F.mat.dim * 2 {
            v.withUnsafeBytes { F.mat.appendFloat16(id: u, $0) }
            F.uuids.append(u)
            F.idx.append(i)
            F.boxes.append((x ?? 0, y ?? 0, w ?? 0, h ?? 0))
            F.area.append((w ?? 0) * (h ?? 0))
            F.quality.append(q)
        }
        return F
    }

    /// Capture qualities are the phone's own table (not in schema/index.sql: the Mac's index opens unchanged),
    /// created when the scan first measures one.
    static func hasQuality(_ store: IndexStore) -> Bool {
        store.db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'face_quality'") > 0
    }

    /// Changes when faces are added or photos leave (people._face_index's cache key), so a cached Index and its
    /// groups are rebuilt only then.
    public static func generation(_ store: IndexStore) -> String {
        let rows = (try? store.db.query("SELECT COUNT(*) AS n, COALESCE(MAX(f.rowid), 0) AS m FROM faces f JOIN assets a USING (uuid)")) ?? []
        return "\(rows.first?.int("n") ?? 0)|\(rows.first?.int("m") ?? 0)"
    }

    /// Saves what the scan found, as the Mac's Indexer.scanFaces: each face (INSERT OR REPLACE) and the photo as
    /// checked with its count, in one transaction. A photo that left the index meanwhile is skipped.
    public static func write(_ store: IndexStore, _ scanned: [(uuid: String, faces: [Found])]) throws {
        guard !scanned.isEmpty else { return }
        let measured = scanned.contains { $0.faces.contains { $0.quality != nil } }
        if measured {
            try store.db.exec("CREATE TABLE IF NOT EXISTS face_quality (uuid TEXT NOT NULL, idx INTEGER NOT NULL, q REAL NOT NULL, PRIMARY KEY (uuid, idx))")
        }
        try store.db.transaction {
            let f = try store.db.statement("INSERT OR REPLACE INTO faces(uuid, idx, x, y, w, h, vec) VALUES (?,?,?,?,?,?,?)")
            let s = try store.db.statement("INSERT OR REPLACE INTO faces_scanned(uuid, n) VALUES (?, ?)")
            let q = measured ? try store.db.statement("INSERT OR REPLACE INTO face_quality(uuid, idx, q) VALUES (?, ?, ?)") : nil
            for (u, fs) in scanned where store.db.scalarInt("SELECT COUNT(*) FROM assets WHERE uuid = ?", u) > 0 {
                for x in fs {
                    try f.run(u, x.idx, x.x, x.y, x.w, x.h, Vectors.float16Data(x.vec))
                    if let v = x.quality { try q?.run(u, x.idx, v) }
                }
                try s.run(u, fs.count)
            }
        }
    }

    /// Photos to look at, newest first (the Mac's order): photos (not videos or screenshots) in the index that were
    /// never checked.
    public static func todo(_ store: IndexStore) throws -> [String] {
        var out: [String] = []
        try store.db.each("""
            SELECT a.uuid FROM assets a WHERE a.kind = 0 AND a.is_screenshot = 0
              AND NOT EXISTS (SELECT 1 FROM faces_scanned s WHERE s.uuid = a.uuid) ORDER BY a.created DESC
            """) { c in if let u = c.string(0) { out.append(u) } }
        return out
    }

    /// (photos checked, photos to check in all, photos with a face), over photos still in the index.
    public static func progress(_ store: IndexStore) -> (checked: Int, total: Int, withFaces: Int) {
        let db = store.db
        return (db.scalarInt("SELECT COUNT(*) FROM faces_scanned s JOIN assets a USING (uuid) WHERE a.kind = 0 AND a.is_screenshot = 0"),
                db.scalarInt("SELECT COUNT(*) FROM assets WHERE kind = 0 AND is_screenshot = 0"),
                db.scalarInt("SELECT COUNT(*) FROM faces_scanned s JOIN assets a USING (uuid) WHERE s.n > 0"))
    }

    /// Which fingerprint the faces are, in `meta` (`faces_model`). A different one clears the faces first, so two
    /// fingerprints never share a table (the Mac writes no tag: its faces are Vision's default revision at 768). The
    /// person's labels (`PeopleLabels`) stay: they name faces by photo and face number, which a rescan finds again.
    public static let modelKey = "faces_model"

    public static func useModel(_ store: IndexStore, _ tag: String) throws {
        let have = store.meta(modelKey)
        guard have != tag else { return }
        // Another tag: another fingerprint. No tag (the Mac's faces): kept only when this one has the Mac's length.
        let other = have != nil || (store.db.scalarInt("SELECT COUNT(*) FROM faces") > 0 && !tag.hasSuffix("/\(macDim)"))
        if other {
            try store.db.transaction {
                try store.db.exec("DELETE FROM faces")
                try store.db.exec("DELETE FROM faces_scanned")
                if hasQuality(store) { try store.db.exec("DELETE FROM face_quality") }
            }
        }
        try store.setMeta(modelKey, tag)
    }

    static let macDim = 768

    // MARK: Face alignment

    /// The least-squares similarity transform (rotation, one scale, shift; no shear, no mirror) taking `from` points
    /// onto `to` points (Umeyama's closed form in 2-D), as CGAffineTransform's [a, b, c, d, tx, ty]:
    /// x' = a·x + c·y + tx, y' = b·x + d·y + ty. nil for fewer than two points or points that all coincide.
    /// An identity model expects its crop aligned this way from five landmarks (FaceIdentity on the phone).
    public static func similarity(from: [[Double]], to: [[Double]]) -> [Double]? {
        let n = min(from.count, to.count)
        guard n >= 2 else { return nil }
        var fx = 0.0, fy = 0.0, tx = 0.0, ty = 0.0
        for i in 0..<n { fx += from[i][0]; fy += from[i][1]; tx += to[i][0]; ty += to[i][1] }
        fx /= Double(n); fy /= Double(n); tx /= Double(n); ty /= Double(n)
        var dot = 0.0, cross = 0.0, norm = 0.0
        for i in 0..<n {
            let ax = from[i][0] - fx, ay = from[i][1] - fy, bx = to[i][0] - tx, by = to[i][1] - ty
            dot += ax * bx + ay * by
            cross += ax * by - ay * bx
            norm += ax * ax + ay * ay
        }
        guard norm > 1e-12 else { return nil }
        let p = dot / norm, q = cross / norm
        return [p, q, -q, p, tx - (p * fx - q * fy), ty - (q * fx + p * fy)]
    }

    // MARK: Ranking by face (people.face_matches)

    /// One face per example photo: the one most like the faces in the other examples, or the largest
    /// (people._example_faces).
    public static func exampleFaces(_ F: Index, _ examples: [String]) -> [Int] {
        var at: [String: [Int]] = [:]
        for (i, u) in F.uuids.enumerated() { at[u, default: []].append(i) }
        let per = examples.map { at[$0] ?? [] }.filter { !$0.isEmpty }
        var chosen: [Int] = []
        for (k, idxs) in per.enumerated() {
            if idxs.count == 1 { chosen.append(idxs[0]); continue }
            let others = per.count > 1 ? per.enumerated().filter { $0.offset != k }.flatMap(\.element) : []
            if !others.isEmpty {
                var best = -Float.infinity, pick = idxs[0]
                for i in idxs {
                    let m = F.mat.dot(F.mat.row(i), rows: others).max() ?? -.infinity
                    if m > best { best = m; pick = i }      // np.argmax: the first maximum
                }
                chosen.append(pick)
            } else {
                var best = -Double.infinity, pick = idxs[0]
                for i in idxs where F.area[i] > best { best = F.area[i]; pick = i }
                chosen.append(pick)
            }
        }
        return chosen
    }

    public struct Matches: Sendable, Equatable {
        /// The examples first, then the other photos best match first.
        public var uuids: [String]
        public var scores: [Double]
        public var note: String?
    }

    /// Photos ranked by how closely their faces match the faces in `examples`, best first (people.face_matches): each
    /// face scores the mean of its top 3 similarities to the example faces, a photo its best face. Ranking only.
    public static func matches(_ F: Index, examples: [String], limit: Int = 600, exclude: [String] = []) -> Matches {
        let ex = exampleFaces(F, examples)
        guard !ex.isEmpty else {
            return Matches(uuids: [], scores: [], note: "No faces found in those photos yet (faces are still being found).")
        }
        let k = min(3, ex.count)
        let cols = ex.map { F.mat.dot(F.mat.row($0)) }       // S[:, j] = mat @ mat[ex[j]]
        var best: [String: Float] = [:]
        var order: [String] = []
        for i in 0..<F.count {
            var top = cols.map { $0[i] }.sorted()
            top = Array(top.suffix(k))
            let sc = top.reduce(0, +) / Float(k)
            let u = F.uuids[i]
            if let b = best[u] { if sc > b { best[u] = sc } } else { best[u] = sc; order.append(u) }
        }
        let skip = Set(examples).union(exclude)
        let pos = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let ranked = order.filter { !skip.contains($0) }
            .sorted { best[$0]! != best[$1]! ? best[$0]! > best[$1]! : pos[$0]! < pos[$1]! }
            .prefix(limit)
        return Matches(uuids: examples + ranked, scores: examples.map { _ in 1.0 } + ranked.map { Double(best[$0]!) })
    }

    // MARK: Grouping faces into people (the phone)

    /// How faces become people, for one fingerprint: Vision's feature print and an identity model put the same person
    /// at very different similarities, so each has its own numbers (`grouping(for:)`, by `meta.faces_model`), chosen
    /// on the public benchmark (scripts/face-bench) to never put two people in one group first, and then to split one
    /// person as little as that allows.
    public struct Grouping: Sendable, Equatable {
        /// Stage 1: faces join while the average similarity between two groups is at least this (average linkage).
        public var same: Float
        /// Stage 2: two groups of at least `joinMin` faces join when their averages are at least `join` alike and at
        /// least `share` of the face pairs across them are too (glasses on and off, another angle: many faces agree,
        /// not one face bridging two people). nil: no stage 2.
        public var join: Float?
        public var share: Float
        public var joinMin: Int
        /// Two faces in one photo are two people: never one group, and never a bridge between two.
        public var apart: Bool
        /// A group is a person only with at least this many photos, taken on at least `minMoments` occasions
        /// (moments): someone in one burst at one party is a stranger in the background.
        public var minPhotos: Int
        public var minMoments: Int
        /// At most this many faces are grouped (the largest first: a pairwise table of 4,000 faces is 32 MB); the rest
        /// join the group whose average they match at `same`, or none.
        public var maxGrouped: Int

        public init(same: Float, join: Float? = nil, share: Float = 1, joinMin: Int = 2, apart: Bool = true,
                    minPhotos: Int = 3, minMoments: Int = 2, maxGrouped: Int = 4000) {
            self.same = same; self.join = join; self.share = share; self.joinMin = joinMin; self.apart = apart
            self.minPhotos = minPhotos; self.minMoments = minMoments; self.maxGrouped = maxGrouped
        }
    }

    /// Vision's feature print, as first shipped: average linkage at 0.80, nothing else. Measured on the Mac's own index
    /// (2,536 faces, People names as truth on 895 single-face photos): at 0.80 no named person's face landed in a group
    /// of another's; at 0.75 a few did, at 0.70 13% of the second person's. It split one person into many groups.
    public static let visionFirst = Grouping(same: 0.80, apart: false)
    /// Vision's feature print now (no model on the phone, or the Mac's rows): the same, and two faces of one photo kept
    /// apart. On public LFW faces (scripts/face-bench) no setting of Vision's print tells people apart (pairwise
    /// precision 0.14 to 0.39), and a stage 2 only merges more, so it has none.
    public static let visionGrouping = Grouping(same: 0.80)
    /// The identity model (FaceIdentity, FaceNet): on LFW (15,257 faces, 5,748 people, glasses, hats, small faces and
    /// couples' photos added) pairwise precision 0.976 and recall 0.844, against 0.157 / 0.081 for the first grouping;
    /// the 66 people with 20 or more faces are 1.2 groups each (the first: 2.6, with 7 never grouped). Stage 1 at 0.65
    /// alone: precision 0.977 but recall 0.47; a looser stage 1 (0.60) or stage 2 (0.50, or groups of 2 joining) puts
    /// two people in one group twice as often.
    public static let identityGrouping = Grouping(same: 0.65, join: 0.55, share: 0.5, joinMin: 3)

    /// The grouping for the faces' fingerprint tag (`meta.faces_model`; nil or a Vision tag: Vision's).
    public static func grouping(for tag: String?) -> Grouping {
        tag?.hasPrefix("facenet") == true ? identityGrouping : visionGrouping
    }

    /// The people grid lists groups of at least this many photos at first ("Show 12 smaller groups" for the rest),
    /// unless fewer than `listedFew` groups have that many (a small library): then every group.
    public static let listedPhotos = 10
    public static let listedFew = 4

    public static func listedMinimum(_ photoCounts: [Int]) -> Int {
        photoCounts.filter { $0 >= listedPhotos }.count >= listedFew ? listedPhotos : 0
    }

    /// Kept for the screens' words ("3 photos taken on different occasions").
    public static let minPhotos = 3
    public static let minMoments = 2

    /// Average-linkage clustering of unit vectors (UPGMA by the nearest-neighbour chain): groups of row positions
    /// whose merges all had average cosine similarity ≥ threshold. Rows with the same `apart` number (faces of one
    /// photo), and rows with two different `labels` (≥ 0: the person's, kept apart), never share a group: their
    /// similarity is replaced by a penalty no average can climb back from, which is still exact average linkage, on
    /// that table. Deterministic: ties go to the lower position. O(n²) time and n(n-1)/2 floats.
    public static func cluster(_ v: Vectors, threshold: Float = visionGrouping.same, apart: [Int]? = nil, labels: [Int]? = nil) -> [[Int]] {
        let n = v.count
        guard n > 1 else { return n == 1 ? [[0]] : [] }
        // Similarities, upper triangle, in blocks (never the whole n × n matrix).
        var s = [Float](repeating: 0, count: n * (n - 1) / 2)
        let t = v.transposed()
        @inline(__always) func at(_ i: Int, _ j: Int) -> Int {
            let (a, b) = i < j ? (i, j) : (j, i)
            return a * n - a * (a + 1) / 2 + (b - a - 1)
        }
        for a in stride(from: 0, to: n, by: 256) {
            let b = min(a + 256, n)
            let blk = v.block(a, b, times: t, pCount: n)
            for i in a..<b where i + 1 < n {
                let base = at(i, i + 1)
                for j in (i + 1)..<n { s[base + (j - i - 1)] = blk[(i - a) * n + j] }
            }
        }
        if let apart {
            // -1e9 over at most 4,000² pairs still averages below -60: such groups never reach a threshold.
            for rows in Dictionary(grouping: 0..<n, by: { apart[$0] }).values where rows.count > 1 {
                for x in rows.indices { for y in rows.indices where y > x { s[at(rows[x], rows[y])] = Self.apartPenalty } }
            }
        }
        if let labels {
            let by = Dictionary(grouping: (0..<n).filter { labels[$0] >= 0 }, by: { labels[$0] }).sorted { $0.key < $1.key }
            for x in by.indices { for y in by.indices where y > x {
                for i in by[x].value { for j in by[y].value { s[at(i, j)] = Self.apartPenalty } }
            } }
        }
        var size = [Int](repeating: 1, count: n)
        var active = [Bool](repeating: true, count: n)
        var parent = Array(0..<n)
        func root(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        var chain: [Int] = []
        var left = n
        while left > 1 {
            if chain.isEmpty { chain.append(active.firstIndex(of: true)!) }
            let a = chain.last!
            var b = -1, best = -Float.infinity
            if chain.count >= 2 { b = chain[chain.count - 2]; best = s[at(a, b)] }
            for j in 0..<n where active[j] && j != a {
                let x = s[at(a, j)]
                if x > best { best = x; b = j }
            }
            if chain.count >= 2, b == chain[chain.count - 2] {
                chain.removeLast(2)
                // Merge a and b into the lower slot (Lance-Williams, average linkage).
                let (keep, gone) = a < b ? (a, b) : (b, a)
                let na = Float(size[keep]), nb = Float(size[gone])
                for k in 0..<n where active[k] && k != keep && k != gone {
                    s[at(k, keep)] = (na * s[at(k, keep)] + nb * s[at(k, gone)]) / (na + nb)
                }
                active[gone] = false
                size[keep] += size[gone]
                left -= 1
                // Average linkage is monotone, so the merges at or above the threshold are the dendrogram's cut.
                if best >= threshold { parent[root(gone)] = root(keep) }
            } else {
                chain.append(b)
            }
        }
        var groups: [Int: [Int]] = [:]
        for i in 0..<n { groups[root(i), default: []].append(i) }
        return groups.values.map { $0 }.sorted { $0[0] < $1[0] }
    }

    static let apartPenalty: Float = -1e9

    /// A group of faces esoji thinks is one person (no name: the phone can't read Photos' People).
    public struct Person: Sendable, Identifiable, Hashable {
        /// Stable while the faces are: "person-<n>" once the person taught esoji something about this group (its
        /// label, below), else the group's first face ("uuid#idx").
        public var id: String
        /// Its photos, newest first.
        public var photos: [String]
        /// Rows of `Index` in this group.
        public var faces: [Int]
        /// The photo and face box for the avatar: the sharpest, most frontal large face among photos of just them
        /// (Vision's face capture quality × size; the largest when there's no quality), else among all.
        public var cover: String
        public var coverBox: [Double]
        /// The person's own labels (`PeopleLabels`) on its faces: "Same Person", "This Is Me", "Hide from this list".
        public var labels: [Int] = []
    }

    /// What the photos are: when taken and in which moment (assets.created, assets.moment).
    public struct PhotoInfo: Sendable {
        public var created: Double
        public var moment: Int?
        public init(created: Double, moment: Int?) { self.created = created; self.moment = moment }
    }

    /// A face's key in the person's labels: "uuid#idx".
    public static func key(_ F: Index, _ row: Int) -> String { "\(F.uuids[row])#\(F.idx[row])" }

    /// Everyone esoji can tell apart, most photographed first. `labels` (face key → label, `PeopleLabels`) are what
    /// the person taught: faces with one label are one person whatever the numbers say ("Same Person"), and faces or
    /// groups with two different labels are never joined (the person kept them apart), so a group has one label at
    /// most. No one is special-cased
    /// here (the Mac leaves the owner out by their People name; the phone's "This Is Me" is a label).
    public static func people(_ F: Index, info: [String: PhotoInfo], grouping g: Grouping = visionGrouping,
                              labels: [String: Int] = [:]) -> [Person] {
        guard F.count > 0 else { return [] }
        var photoNum: [String: Int] = [:]
        let photo = F.uuids.map { u in photoNum[u] ?? { photoNum[u] = photoNum.count; return photoNum.count - 1 }() }
        // The largest faces are grouped; ties by photo and face number, so the choice is deterministic.
        let byArea = F.uuids.indices.sorted {
            F.area[$0] != F.area[$1] ? F.area[$0] > F.area[$1] : (F.uuids[$0], F.idx[$0]) < (F.uuids[$1], F.idx[$1])
        }
        // With stage 2, every face is grouped: stage 1 runs on chunks of `maxGrouped` faces, largest first (the
        // pairwise table stays 32 MB), and stage 2 joins one person's groups across chunks. Without it (the first
        // grouping), the faces past the first chunk join a group whose average they match.
        let chunks = g.join == nil ? [Array(byArea.prefix(g.maxGrouped))]
            : stride(from: 0, to: byArea.count, by: g.maxGrouped).map { Array(byArea[$0..<min($0 + g.maxGrouped, byArea.count)]) }
        var groups: [[Int]] = []
        for c in chunks {
            let rows = c.sorted()
            let own = rows.map { labels[key(F, $0)] ?? -1 }
            groups += cluster(F.mat.rows(rows), threshold: g.same, apart: g.apart ? rows.map { photo[$0] } : nil,
                              labels: own.contains { $0 >= 0 } ? own : nil)
                .map { $0.map { rows[$0] } }
        }
        // The rest join the group whose average they match (the dot with a group's mean is the mean of the dots),
        // never one that already has a face of their photo or another label.
        let rest = g.join == nil ? Array(byArea.dropFirst(g.maxGrouped)) : []
        var assigned = Set<Int>()
        if !rest.isEmpty {
            let big = groups.indices.filter { groups[$0].count >= 2 }
            let means = big.map { F.mat.mean(groups[$0]) }
            let photosOf = big.map { Set(groups[$0].map { photo[$0] }) }
            let ownOf = big.map { Set(groups[$0].compactMap { labels[key(F, $0)] }) }
            var extra: [Int: [Int]] = [:]
            for i in rest {
                let q = F.mat.row(i)
                let mine = labels[key(F, i)]
                var best = g.same, pick = -1
                for (k, m) in means.enumerated() where !(g.apart && photosOf[k].contains(photo[i]))
                    && !(mine != nil && !ownOf[k].isEmpty && !ownOf[k].contains(mine!)) {
                    var d: Float = 0
                    for j in 0..<q.count { d += q[j] * m[j] }
                    if d >= best { best = d; pick = k }
                }
                if pick >= 0 { extra[big[pick], default: []].append(i); assigned.insert(i) }
            }
            for (k, add) in extra.sorted(by: { $0.key < $1.key }) { groups[k] += add }
        }
        // A labelled face left out above still counts: it's a group of its own until its label joins it to the rest.
        for i in rest where !assigned.contains(i) && labels[key(F, i)] != nil { groups.append([i]) }
        groups = joinLabelled(F, groups, labels: labels)
        if let join = g.join { groups = joinGroups(F, groups, g: g, join: join, photo: photo, labels: labels) }

        let facesIn = Dictionary(grouping: F.uuids.indices, by: { F.uuids[$0] }).mapValues(\.count)
        var out: [Person] = []
        for g0 in groups {
            let photos = Array(Set(g0.map { F.uuids[$0] }))
            let own = Set(g0.compactMap { labels[key(F, $0)] }).sorted()
            // what the person labelled stays in the list (hidden there if they asked), however few its photos
            if own.isEmpty {
                guard photos.count >= g.minPhotos else { continue }
                let moments = Set(photos.map { u in info[u]?.moment.map { "m\($0)" } ?? "p\(u)" })
                guard moments.count >= g.minMoments else { continue }
            }
            let sorted = photos.sorted { (info[$0]?.created ?? 0, $0) > (info[$1]?.created ?? 0, $1) }
            let solo = g0.filter { facesIn[F.uuids[$0]] == 1 }
            let c = cover(F, solo.isEmpty ? g0 : solo)
            let first = g0.min { (F.uuids[$0], F.idx[$0]) < (F.uuids[$1], F.idx[$1]) }!
            let b = F.boxes[c]
            out.append(Person(id: own.first.map { "person-\($0)" } ?? key(F, first), photos: sorted, faces: g0.sorted(),
                              cover: F.uuids[c], coverBox: [b.x, b.y, b.w, b.h], labels: own))
        }
        return out.sorted {
            $0.photos.count != $1.photos.count ? $0.photos.count > $1.photos.count
                : (info[$0.photos[0]]?.created ?? 0, $0.id) > (info[$1.photos[0]]?.created ?? 0, $1.id)
        }
    }

    /// The avatar's face: the best of capture quality (sharp, frontal, open eyes: Vision's face capture quality,
    /// 0..1) times size (full marks from a face a third of the picture's side), so a sharp face beats a large blurry
    /// one and a tiny sharp one doesn't win. Without qualities (the Mac's rows), the largest. Ties: the lower row.
    static func cover(_ F: Index, _ rows: [Int]) -> Int {
        func score(_ i: Int) -> Double {
            let q = i < F.quality.count ? F.quality[i] : -1
            let size = min(1, F.area[i].squareRoot() / 0.33)
            return q >= 0 ? q * size : F.area[i]
        }
        let hasQ = rows.contains { $0 < F.quality.count && F.quality[$0] >= 0 }
        return rows.max { a, b in
            let (x, y) = hasQ ? (score(a), score(b)) : (F.area[a], F.area[b])
            return x != y ? x < y : a > b
        }!
    }

    /// "Same Person": groups that share a label become one (the person said so, over the numbers and over two faces
    /// in one photo: a mirror selfie is one person twice).
    static func joinLabelled(_ F: Index, _ groups: [[Int]], labels: [String: Int]) -> [[Int]] {
        guard !labels.isEmpty else { return groups }
        var parent = Array(groups.indices)
        func root(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        var owner: [Int: Int] = [:]
        for (k, g) in groups.enumerated() {
            for i in g { if let l = labels[key(F, i)] { if let o = owner[l] { parent[root(k)] = root(o) } else { owner[l] = k } } }
        }
        return merged(groups, root)
    }

    static func merged(_ groups: [[Int]], _ root: (Int) -> Int) -> [[Int]] {
        var out: [Int: [Int]] = [:]
        for k in groups.indices { out[root(k), default: []] += groups[k] }
        return out.values.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    /// Stage 2: groups of at least `joinMin` faces whose averages are `join` alike join when `share` of their cross
    /// pairs are `join` alike too, the most agreeing pair first, round after round until none is left. Never across
    /// a photo (two faces of one photo), never two groups with different labels.
    static func joinGroups(_ F: Index, _ start: [[Int]], g: Grouping, join: Float, photo: [Int], labels: [String: Int]) -> [[Int]] {
        var groups = start
        while true {
            let big = groups.indices.filter { groups[$0].count >= g.joinMin }
            guard big.count > 1 else { return groups }
            let cents = big.map { Vectors.normalized(F.mat.mean(groups[$0])) }
            let photos = big.map { Set(groups[$0].map { photo[$0] }) }
            let own = big.map { Set(groups[$0].compactMap { labels[key(F, $0)] }) }
            let C = Vectors(ids: big.map(String.init), rows: cents)
            let ct = C.transposed()
            var pairs: [(score: Float, a: Int, b: Int)] = []
            for a0 in stride(from: 0, to: big.count, by: 256) {
                let a1 = min(a0 + 256, big.count)
                let blk = C.block(a0, a1, times: ct, pCount: big.count)
                for a in a0..<a1 {
                    for b in (a + 1)..<big.count where blk[(a - a0) * big.count + b] >= join {
                        if g.apart, !photos[a].isDisjoint(with: photos[b]) { continue }
                        if !own[a].isEmpty, !own[b].isEmpty, own[a].isDisjoint(with: own[b]) { continue }
                        let s = shareAbove(F.mat, groups[big[a]], groups[big[b]], join)
                        if s >= g.share { pairs.append((s, a, b)) }
                    }
                }
            }
            guard !pairs.isEmpty else { return groups }
            pairs.sort { $0.score != $1.score ? $0.score > $1.score : ($0.a, $0.b) < ($1.a, $1.b) }
            // One merge per group a round: the scores were measured on the groups as they were.
            var touched = Set<Int>(), parent = Array(groups.indices)
            for p in pairs where !touched.contains(p.a) && !touched.contains(p.b) {
                touched.insert(p.a); touched.insert(p.b)
                parent[big[p.b]] = big[p.a]
            }
            groups = merged(groups) { parent[$0] }
        }
    }

    /// The share of face pairs across two groups whose similarity is at least t.
    static func shareAbove(_ m: Vectors, _ a: [Int], _ b: [Int], _ t: Float) -> Float {
        let A = m.rows(a), B = m.rows(b)
        let prod = A.block(0, A.count, times: B.transposed(), pCount: B.count)
        return Float(prod.reduce(0) { $0 + ($1 >= t ? 1 : 0) }) / Float(prod.count)
    }

    /// Someone's photos for review, as the Mac's people.photos_of splits them: just them (no other face in the
    /// photo), with others, and photos esoji wasn't sure of whose faces match theirs best (face_matches from up to 12
    /// photos of just them, at most 60).
    public struct Review: Sendable, Equatable {
        public var alone: [String]
        public var withOthers: [String]
        public var maybe: [String]
    }

    public static func review(_ F: Index, _ p: Person) -> Review {
        let facesIn = Dictionary(grouping: F.uuids.indices, by: { F.uuids[$0] }).mapValues(\.count)
        let alone = p.photos.filter { facesIn[$0] == 1 }
        let others = p.photos.filter { (facesIn[$0] ?? 0) > 1 }
        let examples = Array((alone.isEmpty ? p.photos : alone).prefix(12))
        let m = matches(F, examples: examples, limit: 120, exclude: p.photos)
        let maybe = Array(m.uuids.dropFirst(examples.count).prefix(60))
        return Review(alone: alone, withOthers: others, maybe: maybe)
    }
}
