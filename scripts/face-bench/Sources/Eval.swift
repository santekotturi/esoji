import EsojiCore
import Foundation

// face-bench eval <dir> vision|ident [config …]
//
// A config is "same,join,share,apart[,joinMin[,maxGrouped]]": Faces.Grouping's numbers ("-" for no stage 2).
// Without one, the shipped groupings: Faces.visionFirst and Faces.grouping(for:) of the fingerprint.
//
// Each photo is its own moment (LFW has no dates), so a person needs 3 photos, as on the phone. Truth: LFW's name for
// the face in the middle of the picture; any other face is a stranger of its own.

struct Bench {
    var F: Faces.Index
    var who: [String]
    var how: [String]
    var info: [String: Faces.PhotoInfo]
}

func loadBench(_ dir: String, _ kind: String) -> Bench {
    let base = URL(fileURLWithPath: dir)
    let info = try! JSONSerialization.jsonObject(with: Data(contentsOf: base.appendingPathComponent("info.json"))) as! [String: Any]
    let dim = info[kind == "vision" ? "visionDim" : "identDim"] as! Int
    let raw = try! Data(contentsOf: base.appendingPathComponent(kind == "vision" ? "vision.f32" : "ident.f32"))
    let floats = raw.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    let lines = (try! String(contentsOf: base.appendingPathComponent("meta.tsv"), encoding: .utf8)).split(separator: "\n").dropFirst()
    var F = Faces.Index(dim: dim)
    var who: [String] = [], how: [String] = [], ids: [String] = []
    var photos: [String: Faces.PhotoInfo] = [:]
    for l in lines {
        let p = l.split(separator: "\t").map(String.init)
        let u = "photo-\(p[0])"
        ids.append(u)
        F.uuids.append(u); F.idx.append(Int(p[3])!)
        let x = Double(p[4])!, y = Double(p[5])!, w = Double(p[6])!, h = Double(p[7])!
        F.boxes.append((x, y, w, h)); F.area.append(w * h); F.quality.append(Double(p[8])!)
        who.append(p[1]); how.append(p[2])
        photos[u] = Faces.PhotoInfo(created: Double(p[0])!, moment: Int(p[0])!)
    }
    precondition(floats.count == ids.count * dim, "vectors and meta.tsv disagree")
    F.mat = Vectors(ids: ids, storage: floats, dim: dim)
    return Bench(F: F, who: who, how: how, info: photos)
}

func parse(_ s: String) -> Faces.Grouping {
    let p = s.split(separator: ",").map(String.init)
    var g = Faces.Grouping(same: Float(p[0])!, join: p[1] == "-" ? nil : Float(p[1])!, share: Float(p[2])!, apart: p[3] == "1")
    if p.count > 4 { g.joinMin = Int(p[4])! }
    if p.count > 5 { g.maxGrouped = Int(p[5])! }
    return g
}

func describe(_ g: Faces.Grouping) -> String {
    "same \(g.same) join \(g.join.map { "\($0)" } ?? "-") share \(g.share) apart \(g.apart ? 1 : 0) min \(g.joinMin)"
}

func evaluate() {
    let b = loadBench(args[2], args[3])
    let configs = args.count > 4 ? args[4...].map(parse) : [Faces.visionFirst, Faces.grouping(for: args[3] == "vision" ? nil : "facenet-160/512")]
    // Who matters: anyone with 20 or more faces (LFW's 62 most photographed), the people a library is full of.
    // Scored: the faces LFW names (the one in the middle). Other faces are grouped too but not scored: a
    // "stranger" in the background is often someone LFW names elsewhere.
    let named = (0..<b.F.count).map { !b.who[$0].hasPrefix("stranger-") }
    var faces: [String: Int] = [:]
    for (w, n) in zip(b.who, named) where n { faces[w, default: 0] += 1 }
    let top = Set(faces.filter { $0.value >= 20 }.keys)
    let topTen = faces.filter { top.contains($0.key) }.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(10)
    var samePairsAll = 0
    for (_, n) in faces { samePairsAll += n * (n - 1) / 2 }
    print("\(b.F.count) faces, \(Set(b.F.uuids).count) photos, \(faces.count) people (\(top.count) with ≥ 20 faces), \(args[3]) \(b.F.mat.dim)")
    for g in configs {
        let t0 = Date()
        let people = Faces.people(b.F, info: b.info, grouping: g)
        let secs = Date().timeIntervalSince(t0)
        var inPairs = 0, samePairs = 0, mixed = 0, strayFaces = 0, grouped = 0, shown = 0, mixedShown = 0, strayShown = 0
        var circles: [String: Int] = [:], biggest: [String: Int] = [:]
        var mainGroup: [String: Int] = [:]
        for (k, p) in people.enumerated() {
            var c: [String: Int] = [:]
            for r in p.faces where named[r] { c[b.who[r], default: 0] += 1 }
            let n = c.values.reduce(0, +)
            guard n > 0 else { continue }
            grouped += n
            inPairs += n * (n - 1) / 2
            for (_, m) in c { samePairs += m * (m - 1) / 2 }
            let ranked = c.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            let major = ranked[0]
            strayFaces += n - major.value
            // two people share it: the second has at least 2 faces here, or 10% of it
            let two = ranked.count > 1 && ranked[1].value >= max(2, n / 10)
            if two { mixed += 1 }
            // the grid's default: groups of at least 10 photos (PeopleModel.shownMinimum)
            if p.photos.count >= 10 { shown += 1; if two { mixedShown += 1 }; strayShown += n - major.value }
            if two, p.photos.count >= 10, ProcessInfo.processInfo.environment["SHOW_MIXED"] != nil {
                print("    mixed: \(p.photos.count) photos: " + ranked.prefix(4).map { "\($0.key) \($0.value)" }.joined(separator: ", "))
            }
            circles[major.key, default: 0] += 1
            if major.value > biggest[major.key] ?? 0 { biggest[major.key] = major.value; mainGroup[major.key] = k }
        }
        let precision = inPairs > 0 ? Double(samePairs) / Double(inPairs) : 1
        let recall = Double(samePairs) / Double(samePairsAll)
        let topCircles = top.map { circles[$0] ?? 0 }
        let mean = Double(topCircles.reduce(0, +)) / Double(top.count)
        let missing = top.filter { (circles[$0] ?? 0) == 0 }.count
        let cover = top.map { Double(biggest[$0] ?? 0) / Double(faces[$0]!) }.reduce(0, +) / Double(top.count)
        // the variations: of the top people's glasses / hat / small faces, how many are in their main circle
        var varTotal: [String: Int] = [:], varIn: [String: Int] = [:]
        let rowsIn = Dictionary(uniqueKeysWithValues: people.enumerated().flatMap { k, p in p.faces.map { ($0, k) } })
        for r in 0..<b.F.count where named[r] && top.contains(b.who[r]) {
            varTotal[b.how[r], default: 0] += 1
            if let k = rowsIn[r], k == mainGroup[b.who[r]] { varIn[b.how[r], default: 0] += 1 }
        }
        let vary = ["clean", "glasses", "hat", "small"].map { v in
            "\(v) \(String(format: "%.0f%%", 100 * Double(varIn[v] ?? 0) / Double(max(1, varTotal[v] ?? 0))))"
        }.joined(separator: " · ")
        print("""
            \(describe(g)): \(people.count) groups (\(grouped) faces), \(String(format: "%.2fs", secs))
              pairwise precision \(String(format: "%.4f", precision)) recall \(String(format: "%.3f", recall)); \
            groups shared by two people \(mixed); faces in another person's group \(strayFaces)
              groups of ≥ 10 photos: \(shown), shared by two people \(mixedShown), faces in another person's group \(strayShown)
              the \(top.count) people with ≥ 20 faces: \(String(format: "%.2f", mean)) groups each (\(missing) with none), \
            \(String(format: "%.0f%%", 100 * cover)) of their faces in their main group
              in the main group, by variation: \(vary)
              top 10: \(topTen.enumerated().map { i, e in "#\(i + 1) \(e.value) faces → \(circles[e.key] ?? 0) groups, \(String(format: "%.0f%%", 100 * Double(biggest[e.key] ?? 0) / Double(e.value))) in main" }.joined(separator: "; "))
            """)
    }
}

// face-bench verify <dir> vision|ident: threshold-free, to compare fingerprints, crops and model sizes. Over the faces
// of people with at least 2: how often a face's nearest other face (another photo) is the same person, and the share
// of same-person pairs above the similarity that only 1 in 1,000 (and 10,000) pairs of two people reach.
func verify() {
    let b = loadBench(args[2], args[3])
    var faces: [String: Int] = [:]
    for w in b.who { faces[w, default: 0] += 1 }
    let rows = (0..<b.F.count).filter { faces[b.who[$0]]! >= 2 }
    let m = b.F.mat.rows(rows)
    let t = m.transposed()
    var hit = 0
    var same: [Float] = [], diff: [Float] = []
    var r = UInt64(12345)
    for a0 in stride(from: 0, to: rows.count, by: 512) {
        let a1 = min(a0 + 512, rows.count)
        let blk = m.block(a0, a1, times: t, pCount: rows.count)
        for i in a0..<a1 {
            var best = -Float.infinity, bj = -1
            for j in 0..<rows.count where j != i && b.F.uuids[rows[j]] != b.F.uuids[rows[i]] {
                let s = blk[(i - a0) * rows.count + j]
                if s > best { best = s; bj = j }
                if j > i {
                    if b.who[rows[i]] == b.who[rows[j]] { same.append(s) } else {
                        // a sample of the other pairs (1 in 8), so the table stays small
                        r = r &* 6364136223846793005 &+ 1442695040888963407
                        if r >> 61 == 0 { diff.append(s) }
                    }
                }
            }
            if bj >= 0, b.who[rows[bj]] == b.who[rows[i]] { hit += 1 }
        }
    }
    diff.sort(by: >)
    func tar(_ far: Double) -> (Float, Double) {
        let th = diff[min(diff.count - 1, Int(Double(diff.count) * far))]
        return (th, Double(same.filter { $0 > th }.count) / Double(same.count))
    }
    let (t3, r3) = tar(1e-3), (t4, r4) = tar(1e-4)
    print(String(format: "%@ %d faces: nearest face same person %.2f%%; TAR %.3f at FAR 1e-3 (sim %.3f), %.3f at 1e-4 (sim %.3f); same-person median %.3f, others median %.3f",
                 args[3], rows.count, 100 * Double(hit) / Double(rows.count), r3, t3, r4, t4,
                 same.sorted()[same.count / 2], diff[diff.count / 2]))
}
