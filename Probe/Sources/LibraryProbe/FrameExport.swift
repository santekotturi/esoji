import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Writes N evenly spaced frames per video (<uuid>_<i>.jpg, short side ~448 px) for whole-clip embeddings.
/// Videos stored only in iCloud are downloaded to this Mac by Photos; nothing is uploaded anywhere.
struct FrameExport {
    let outDir: URL
    let frames: Int

    func run(uuids: [String]) async -> (videos: Int, written: Int, failed: [String]) {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: uuids.map { "\($0)/L0/001" }, options: o)
        var list: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in if a.mediaType == .video { list.append(a) } }
        var written = 0, failed: [String] = []
        for a in list {
            let uuid = String(a.localIdentifier.split(separator: "/")[0])
            if FileManager.default.fileExists(atPath: outDir.appendingPathComponent("\(uuid)_\(frames - 1).jpg").path) { written += 1; continue }
            guard let av = await avAsset(a) else { failed.append(uuid); continue }
            let gen = AVAssetImageGenerator(asset: av)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 800, height: 800)
            gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            let dur = max(a.duration, 0.1)
            var ok = 0
            for i in 0..<frames {
                let t = CMTime(seconds: dur * (Double(i) + 0.5) / Double(frames), preferredTimescale: 600)
                guard let (img, _) = try? await gen.image(at: t) else { continue }
                let url = outDir.appendingPathComponent("\(uuid)_\(i).jpg")
                if let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                    CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                    if CGImageDestinationFinalize(d) { ok += 1 }
                }
            }
            if ok == frames { written += 1 } else { failed.append(uuid) }
        }
        return (list.count, written, failed)
    }

    private func avAsset(_ a: PHAsset) async -> AVAsset? {
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true          // download from iCloud to this Mac if needed
        o.deliveryMode = .mediumQualityFormat
        return await withCheckedContinuation { c in
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in c.resume(returning: av) }
        }
    }
}
