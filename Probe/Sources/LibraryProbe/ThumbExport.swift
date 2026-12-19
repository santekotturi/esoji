import Foundation
import Photos
import ImageIO
import UniformTypeIdentifiers

/// Writes small JPEG thumbnails for the given asset ids, from Photos' local cache only (no iCloud downloads).
struct ThumbExport {
    let outDir: URL

    func run(uuids: [String]) -> (written: Int, at512: Int, missing: [String]) {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let ids = uuids.map { "\($0)/L0/001" }
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: o)
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true; opts.isNetworkAccessAllowed = false
        opts.deliveryMode = .highQualityFormat; opts.resizeMode = .fast
        var written = 0, at512 = 0, found = Set<String>()
        assets.enumerateObjects { a, _, _ in
            let uuid = String(a.localIdentifier.split(separator: "/")[0])
            found.insert(uuid)
            var img: CGImage?
            for side in [512.0, 256.0] where img == nil {
                PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: opts) { image, _ in
                    img = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                }
                if img != nil && side == 512 { at512 += 1 }
            }
            guard let img else { return }
            let url = outDir.appendingPathComponent("\(uuid).jpg")
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            if CGImageDestinationFinalize(dest) { written += 1 }
        }
        return (written, at512, uuids.filter { !found.contains($0) })
    }
}
