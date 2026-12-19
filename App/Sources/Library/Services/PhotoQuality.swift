import CoreGraphics
import Foundation
import Vision

/// How well made a photo is, judged on this Mac by Apple Vision's aesthetics model: works for everyone, with or without
/// Full Disk Access (Photos' own score, `aesthetic`, needs it). Stored as assets.vision_aesthetic (-1 badly made ...
/// 1 sharp, well exposed, well composed) and assets.utility (1 for receipts, screenshots, documents and whiteboards,
/// which are never suggested as hearts or picked as best). taste/quality.py turns it into the quality term of the
/// suggestion score.
///
/// Size, measured Nov 15 on an M4 Max: at 512 px the score matches the full-size photo's (r 0.98 over 17 photos,
/// mean difference 0.03, at most 0.06); at 384 px and below it drifts (r 0.71 to 0.78, off by up to 0.7), and a
/// document page stopped being recognised as one. So only a 512 px image is scored, never the 256 px fallback the
/// embedder may use. About 4 to 5 ms a photo at 512 px, on top of fetching the thumbnail.
enum PhotoQuality {
    /// The thumbnail asked of Photos for scoring (long side, px).
    static let side: CGFloat = 512
    /// Smaller images aren't scored (PhotoKit may hand back a little under the size asked for).
    static let minSide = 448

    struct Score: Sendable { let overall: Double; let utility: Bool }

    /// nil when the image is too small to judge or Vision can't score it.
    static func score(_ img: CGImage) -> Score? {
        guard max(img.width, img.height) >= minSide else { return nil }
        let req = VNCalculateImageAestheticsScoresRequest()
        do { try VNImageRequestHandler(cgImage: img).perform([req]) } catch { return nil }
        guard let o = req.results?.first else { return nil }
        return Score(overall: Double(o.overallScore), utility: o.isUtility)
    }

    /// Scores waiting to be written: the embedder's thumbnail lanes add to it from several threads at once.
    final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(String, Score)] = []
        func add(_ uuid: String, _ s: Score) { lock.withLock { items.append((uuid, s)) } }
        var count: Int { lock.withLock { items.count } }
        func drain() -> [(String, Score)] { lock.withLock { defer { items.removeAll() }; return items } }
    }
}

extension IndexStore {
    /// Writes Vision's scores (PhotoQuality). Photos that left the index meanwhile are simply not updated.
    func saveQuality(_ rows: [(String, PhotoQuality.Score)]) throws {
        guard !rows.isEmpty else { return }
        try db.transaction {
            for (u, s) in rows {
                try db.run("UPDATE assets SET vision_aesthetic = ?, utility = ? WHERE uuid = ?", s.overall, s.utility, u)
            }
        }
    }
}
