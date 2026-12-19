import CoreGraphics
import EsojiCore
import Foundation
import Vision

/// How well made a photo is, judged on this iPhone by Apple Vision's aesthetics model (the Mac's PhotoQuality.swift):
/// assets.vision_aesthetic (-1 badly made ... 1 sharp, well exposed, well composed) and assets.utility (receipts,
/// screenshots, documents, whiteboards: never suggested as favorites or picked as best). EsojiCore's Quality turns it
/// into the quality term of the suggestion score.
///
/// Only a 512 px image is scored: at 384 px and below the score drifts and documents stop being recognised (measured
/// on the Mac). New photos are scored from the thumbnail the embedder gets anyway; photos indexed before this get a
/// thumbnail of their own in the backfill.
enum PhotoQuality {
    static let side: CGFloat = 512
    /// Smaller images aren't scored (PhotoKit may hand back a little under the size asked for).
    static let minSide = 448

    /// The last failure, as "domain code" (for stats.json; no image data).
    nonisolated(unsafe) static var lastError: String?

    /// nil when the image is too small to judge or Vision can't score it.
    static func score(_ img: CGImage) -> QualityScore? {
        guard max(img.width, img.height) >= minSide else { return nil }
        let req = VNCalculateImageAestheticsScoresRequest()
        do { try VNImageRequestHandler(cgImage: img).perform([req]) } catch {
            let e = error as NSError
            lastError = "\(e.domain) \(e.code)"
            return nil
        }
        guard let o = req.results?.first else { lastError = "no result"; return nil }
        return QualityScore(overall: Double(o.overallScore), utility: o.isUtility)
    }
}
