import Foundation

/// Photo quality, and how the suggestion score mixes it with beauty and the keeper score (taste/quality.py; its
/// module doc has the measurements behind these weights).
///
/// Quality is Apple Vision's aesthetics score (assets.vision_aesthetic), else Photos' own (assets.aesthetic), each
/// standardised over the photos that have it. Utility photos (receipts, screenshots, documents) are never suggested.
public enum Quality {
    public static let minTeach = 5          // fewer keeper examples (and picks) than this: no keeper score at all
    public static let keeperFull = 100      // keeper examples (or 3 per pick) at which the keeper gets its full weight
    public static let keeperMax = 0.35
    public static let pairWeight = 3        // one this-or-that pick teaches like three hearted moments
    public static let sharpPct = 0.85, goodPct = 0.65, keeperPct = 0.75, beautyPct = 0.85

    /// What the keeper learns from: keeper examples (hearts, and photos approved in This or That) + 3 per pick.
    public static func teach(hearts: Int, pairs: Int) -> Int { hearts + pairWeight * pairs }

    /// 0..1: how much the keeper score can be trusted, from what it learns from.
    public static func strength(hearts: Int, pairs: Int = 0) -> Double {
        let t = teach(hearts: hearts, pairs: pairs)
        return t < minTeach ? 0 : min(1, Double(t) / Double(keeperFull))
    }

    public struct Weights: Sendable, Equatable, Codable { public var beauty, keeper, quality: Double }

    /// The suggestion score's mix: the keeper grows with what it learns from, beauty and quality share the rest.
    public static func weights(hearts: Int, pairs: Int = 0) -> Weights {
        let k = round6(keeperMax * strength(hearts: hearts, pairs: pairs))
        let b = round6((1 - k) / 2)
        return Weights(beauty: b, keeper: k, quality: round6(1 - k - b))
    }

    /// Python's round(x, 6) (round half to even on the decimal value).
    static func round6(_ x: Double) -> Double { (x * 1e6).rounded(.toNearestOrEven) / 1e6 }

    /// The photos the keeper learns to find (quality.keeper_examples): favorites, and photos approved as a pair in This
    /// or That ("Both are good"). Photos only, no screenshots.
    public static func keeperExamples(_ store: IndexStore) throws -> Set<String> {
        var out = Set<String>()
        try store.db.each("""
            SELECT uuid FROM assets WHERE kind = 0 AND is_screenshot = 0 AND
            (favorite = 1 OR uuid IN (SELECT uuid FROM feedback WHERE context = ? AND signal = 1))
            """, [ThisOrThat.pairApproval]) { c in if let u = c.string(0) { out.insert(u) } }
        return out
    }

    public static func libraryStrength(_ store: IndexStore) -> Double {
        let examples = (try? keeperExamples(store).count) ?? 0
        let pairs = store.db.scalarInt("SELECT COUNT(*) FROM pairs")
        return strength(hearts: examples, pairs: pairs)
    }

    /// Quality, standardised: Vision's score where there is one, else Photos' own; NaN where neither.
    public static func combined(vision: [Double], photos: [Double]) -> [Double] {
        let zv = Stats.zf(vision), zp = Stats.zf(photos)
        return zip(zv, zp).map { $0.isFinite ? $0 : $1 }
    }

    /// uuid -> (quality percentile, beauty percentile) among the library's photos; NaN where unknown.
    public static func libraryPercentiles(_ store: IndexStore) throws -> [String: (quality: Double, beauty: Double)] {
        var ids: [String] = [], vision: [Double] = [], photos: [Double] = [], beauty: [Double] = []
        try store.db.each("SELECT uuid, vision_aesthetic, aesthetic, beauty FROM assets "
                          + "WHERE kind = 0 AND is_screenshot = 0 AND COALESCE(utility, 0) = 0") { c in
            ids.append(c.string(0) ?? ""); vision.append(c.double(1) ?? .nan); photos.append(c.double(2) ?? .nan)
            beauty.append(c.double(3) ?? .nan)
        }
        let q = Stats.percentile(combined(vision: vision, photos: photos)), b = Stats.percentile(beauty)
        var out: [String: (Double, Double)] = [:]
        for (i, u) in ids.enumerated() { out[u] = (q[i], b[i]) }
        return out
    }

    /// A few words on why a photo was picked, for the assistant to quote.
    public static func reason(quality: Double?, keeper: Double?, beauty: Double?, keeperOn: Bool,
                              fallback: String = "one of the better shots") -> String {
        var bits: [String] = []
        if let q = quality, q.isFinite {
            if q >= sharpPct { bits.append("sharp, well composed") } else if q >= goodPct { bits.append("well made") }
        }
        if keeperOn, let k = keeper, k.isFinite, k >= keeperPct { bits.append("like your favorites") }
        if let b = beauty, b.isFinite, b >= beautyPct { bits.append("a beautiful scene") }
        let s = bits.prefix(2).joined(separator: "; ")
        return s.isEmpty ? fallback : s
    }

    public struct Scored: Sendable { public let uuid: String; public let moment: Int?; public let created: Double?; public let score: Double }

    /// These photos, best first by the suggestion score, utility photos left out. A photo not ranked yet goes by its
    /// quality alone, as a new library's score would.
    public static func bestFirst(_ store: IndexStore, _ uuids: [String]) throws -> [Scored] {
        struct R { let uuid: String; let moment: Int?; let created, suggest, vision, photos: Double? }
        var rows: [R] = []
        for i in stride(from: 0, to: uuids.count, by: 900) {
            let chunk = Array(uuids[i..<min(i + 900, uuids.count)])
            try store.db.each("SELECT uuid, moment, created, suggest, vision_aesthetic, aesthetic, utility FROM assets WHERE uuid IN ("
                              + chunk.map { _ in "?" }.joined(separator: ",") + ")", chunk) { c in
                if (c.int(6) ?? 0) != 0 { return }
                rows.append(R(uuid: c.string(0) ?? "", moment: c.int(1), created: c.double(2), suggest: c.double(3), vision: c.double(4), photos: c.double(5)))
            }
        }
        let q = combined(vision: rows.map { $0.vision ?? .nan }, photos: rows.map { $0.photos ?? .nan })
        let out = rows.enumerated().map { i, r in
            Scored(uuid: r.uuid, moment: r.moment, created: r.created, score: r.suggest ?? (q[i].isFinite ? 0.5 * q[i] : -1e9))
        }
        return Stats.descending(out.map(\.score)).map { out[$0] }
    }
}
