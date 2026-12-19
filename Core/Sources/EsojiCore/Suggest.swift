import Foundation

/// Suggested hearts, steered by a lens: a few descriptions of what "good" means right now (taste/suggest.py).
/// A photo's lens score is how close it is to the lens's descriptions minus how close it is to things to avoid,
/// mixed with the keeper score and photo quality. Utility photos are never suggested.
public enum Suggest {
    public struct Lens: Sendable { public let title: String; public let like: [String]; public let avoid: [String]; public let labels: [String] }

    public static let avoid = ["a blurry dark photo", "a cluttered everyday snapshot", "a screenshot, receipt or document"]

    public static let lenses: [String: Lens] = [
        "nature": Lens(title: "Nature",
                       like: ["a breathtaking landscape photograph", "beautiful nature scenery, mountains, lake, forest, golden hour light",
                              "an award-winning travel photograph", "a stunning ocean coastline at sunset", "wildflowers in an alpine meadow"],
                       avoid: ["a parked car, truck or camper van", "the inside of a vehicle"] + avoid, labels: []),
        "people": Lens(title: "People",
                       like: ["a joyful candid photo of friends laughing together", "a beautiful portrait of a person in natural light",
                              "a couple smiling together on a trip", "a family moment full of emotion"],
                       avoid: ["a photo with no people in it", "a parked car, truck or camper van"] + avoid, labels: []),
        "pets": Lens(title: "Pets",
                     like: ["a beautiful photo of a dog outdoors", "a happy dog running", "a sweet portrait of a pet in soft light",
                            "a dog with a beautiful view behind it"],
                     avoid: ["a photo with no animals in it"] + avoid, labels: ["Dog", "Cat", "Canine", "Pet"]),
        "adventure": Lens(title: "Adventure",
                          like: ["an epic adventure photo: hiking, climbing, swimming, skiing", "a person on a mountain summit with a huge view",
                                 "an action shot outdoors", "jumping into a lake from a rock"],
                          avoid: ["an indoor everyday photo", "a parked car, truck or camper van"] + avoid, labels: []),
        "city": Lens(title: "City & Travel",
                     like: ["beautiful street photography in a city", "striking architecture and famous landmarks",
                            "a lively market or cafe scene while travelling", "city lights at night"],
                     avoid: ["a photo of nature with no buildings"] + avoid, labels: []),
        "everything": Lens(title: "Everything", like: [], avoid: [], labels: []),
    ]

    public static let lensWeight = 0.60, keeperWeight = 0.25     // the keeper's at full strength (Quality.strength)

    /// The mix for a lens (or for Everything, lens false: the keeper of its moment and quality only).
    public static func weights(strength: Double, lens: Bool = true) -> (lens: Double, keeper: Double, quality: Double) {
        if !lens { let k = 0.7 * strength; return (0, k, 1 - k) }
        let k = keeperWeight * strength
        return (lensWeight, k, 1 - lensWeight - k)
    }

    /// The texts suggest() needs vectors for.
    public static func textsNeeded(lens: String, prompt: String?) -> [String] {
        let spec = lenses[lens] ?? lenses["nature"]!
        return prompt.map { [$0] + avoid } ?? spec.like + spec.avoid
    }

    public struct Result: Sendable { public var uuids: [String]; public var lens: String; public var prompt: String? }

    /// The candidates a hearted photo of the same moment already covers: in its near-duplicate group, or as alike as
    /// a Similar Shot (Taste.dupSimilarity) (suggest.near_favorites). Only the same moment is compared, since a
    /// look-alike from another day is a different photo. A filter, not a rejection: nothing is written, and the photo
    /// comes back if the heart is taken off.
    public static func nearFavorites(_ store: IndexStore, _ cands: [(uuid: String, moment: Int?, dup: Int?)]) throws -> Set<String> {
        var byMoment: [Int: [(String, Int?)]] = [:]
        for c in cands { if let m = c.moment { byMoment[m, default: []].append((c.uuid, c.dup)) } }
        var favs: [Int: [(String, Int?)]] = [:], favOrder: [Int] = []
        let ms = Array(byMoment.keys)
        for i in stride(from: 0, to: ms.count, by: 900) {
            let chunk = Array(ms[i..<min(i + 900, ms.count)])
            try store.db.each("SELECT uuid, moment, dup_group FROM assets WHERE favorite = 1 AND kind = 0 "
                              + "AND moment IN (\(chunk.map { _ in "?" }.joined(separator: ",")))", chunk) { c in
                guard let u = c.string(0), let m = c.int(1) else { return }
                if favs[m] == nil { favOrder.append(m) }
                favs[m, default: []].append((u, c.int(2)))
            }
        }
        guard !favs.isEmpty else { return [] }
        let mat = try store.loadVectors(favOrder.flatMap { m in (favs[m]! + byMoment[m]!).map(\.0) })
        var pos: [String: Int] = [:]
        for (i, u) in mat.ids.enumerated() { pos[u] = i }
        var out = Set<String>()
        for m in favOrder {
            let fs = favs[m]!
            let groups = Set(fs.compactMap(\.1))
            let rows = fs.compactMap { pos[$0.0] }
            for (u, d) in byMoment[m]! {
                if let d, groups.contains(d) { out.insert(u); continue }
                if let p = pos[u], !rows.isEmpty, mat.dot(mat.row(p), rows: rows).max()! >= Taste.dupSimilarity { out.insert(u) }
            }
        }
        return out
    }

    /// Recent photos you haven't hearted, the best `perMoment` of each moment under the lens, ranked, never a
    /// near-identical shot of one you hearted in the same moment (nearFavorites).
    /// `prompt` (your own words) replaces the lens's descriptions. `now` pins "recent" (tests).
    /// `useLabels` false: a lens that filters on Apple's scene labels (Pets) ranks by its descriptions alone instead,
    /// for an index without labels (the phone has none until sync); with labels it is the Python's filter.
    public static func suggest(_ store: IndexStore, lens: String = "nature", prompt: String? = nil, days: Int = 183,
                               perMoment: Int = 2, keepFraction: Double = 0.5, limit: Int = 600, useLabels: Bool = true,
                               now: Double = Date().timeIntervalSince1970, vectors: TextVectors) throws -> Result {
        let since = now - Double(days) * 86400
        struct M { var moment: Int?; var taste, aesthetic, vision: Double?; var labels: String?; var dup: Int? }
        var meta: [String: M] = [:], order: [String] = []
        let spec = lenses[lens] ?? lenses["nature"]!
        try store.db.each("SELECT uuid, moment, taste, aesthetic, vision_aesthetic, labels, dup_group FROM assets "
                          + "WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0 AND favorite = 0 AND created >= ?", [since]) { c in
            guard let u = c.string(0) else { return }
            let r = M(moment: c.int(1), taste: c.double(2), aesthetic: c.double(3), vision: c.double(4), labels: c.string(5), dup: c.int(6))
            if useLabels && !spec.labels.isEmpty && prompt == nil && !spec.labels.contains(where: { (r.labels ?? "").contains($0) }) { return }
            if meta[u] == nil { order.append(u) }
            meta[u] = r
        }
        let mat = try store.loadVectors(order)
        let ids = mat.ids
        guard !ids.isEmpty else { return Result(uuids: [], lens: lens, prompt: prompt) }
        let m = ids.map { meta[$0]! }

        let like = prompt.map { [$0] } ?? spec.like
        let avoid = prompt != nil ? Self.avoid : spec.avoid
        let keeper = m.map { $0.taste ?? .nan }
        let quality = Quality.combined(vision: m.map { $0.vision ?? .nan }, photos: m.map { $0.aesthetic ?? .nan })
        let w = weights(strength: keeper.contains(where: \.isFinite) ? Quality.libraryStrength(store) : 0, lens: !like.isEmpty)
        let zk = Stats.z(keeper), zq = Stats.z(quality)
        var score = (0..<ids.count).map { w.keeper * zk[$0] + w.quality * zq[$0] }
        if !like.isEmpty {
            let l = mat.dot(vectors.mean(like))
            let a = avoid.isEmpty ? nil : mat.dot(vectors.mean(avoid))
            let zl = Stats.z(l.indices.map { Double(l[$0] - (a?[$0] ?? 0)) })
            for i in score.indices { score[i] += w.lens * zl[i] }
        }

        // "Not this one" is for good: a photo rejected in any lens (or unticked in a hearts plan) is never suggested
        // again. Its look-alikes are pushed down only in the lens where you said it.
        let never = try store.negatives(["hearts"] + store.lensContexts())
        let here = try store.negatives(["hearts", "lens:\(lens)"])
        if !here.isEmpty {
            let nm = try store.loadVectors(Array(here))
            if nm.count >= 3 {
                let pt = nm.transposed()
                var closest = [Double](repeating: -.infinity, count: ids.count)
                for a in stride(from: 0, to: ids.count, by: 4096) {
                    let b = min(a + 4096, ids.count)
                    let s = mat.block(a, b, times: pt, pCount: nm.count)
                    for r in 0..<(b - a) { closest[a + r] = Double(s[r * nm.count..<(r + 1) * nm.count].max()!) }
                }
                let zc = Stats.z(closest)
                for i in score.indices { score[i] -= 0.6 * zc[i] }
            }
        }
        for i in score.indices where never.contains(ids[i]) { score[i] = -1e9 }

        // A near-identical shot of a photo you hearted in the same moment isn't offered (hearts don't use up the moment's slots)
        let covered = try nearFavorites(store, ids.indices.map { (ids[$0], m[$0].moment, m[$0].dup) })

        // best of each near-duplicate group, best per moment, then keep the top part of what is left
        var seen: [Int?: Int] = [:], dupSeen = Set<Int>(), picked: [Int] = []
        for i in Stats.descending(score) {
            if never.contains(ids[i]) || covered.contains(ids[i]) { continue }
            let mo = m[i].moment, d = m[i].dup
            if let d, dupSeen.contains(d) { continue }
            if seen[mo, default: 0] < perMoment {
                if let d { dupSeen.insert(d) }
                seen[mo, default: 0] += 1
                picked.append(i)
            }
        }
        let cut = keepFraction < 1 ? max(1, Int(Double(picked.count) * keepFraction)) : picked.count
        return Result(uuids: picked.prefix(min(cut, limit)).map { ids[$0] }, lens: lens, prompt: prompt)
    }

    public static func suggest(_ store: IndexStore, lens: String = "nature", prompt: String? = nil, useLabels: Bool = true,
                               embedder: some TextEmbedder) async throws -> Result {
        let v = try await TextVectors.fetch(textsNeeded(lens: lens, prompt: prompt), with: embedder)
        return try suggest(store, lens: lens, prompt: prompt, useLabels: useLabels, vectors: v)
    }

    /// Whether the index has Apple's scene labels at all (the Mac with Full Disk Access, or the phone after sync).
    public static func hasLabels(_ store: IndexStore) -> Bool {
        store.db.scalarInt("SELECT EXISTS(SELECT 1 FROM assets WHERE labels IS NOT NULL AND labels != '')") != 0
    }
}
