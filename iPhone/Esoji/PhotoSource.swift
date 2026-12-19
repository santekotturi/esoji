import Photos
import UIKit

/// Read-only PhotoKit access for indexing. Nothing here changes, deletes, hides or uploads a photo. The only changes
/// the app makes are in `PhotoActions` (favorite, add to album), each from a person's tap.
enum PhotoSource {
    /// The newest `limit` photos (images only), newest first; `limit` 0 means the whole library.
    static func newest(_ limit: Int) -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        options.fetchLimit = limit
        let result = PHAsset.fetchAssets(with: options)
        var out: [PHAsset] = []
        out.reserveCapacity(result.count)
        result.enumerateObjects { a, _, _ in out.append(a) }
        // Hearted photos first (they teach esoji your taste), then the rest newest first. The fetch is already newest
        // first, so a stable partition keeps that order inside each group.
        return out.filter(\.isFavorite) + out.filter { !$0.isFavorite }
    }

    /// Assets in the order of `ids`.
    static func assets(_ ids: [String]) -> [PHAsset] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var byId: [String: PHAsset] = [:]
        result.enumerateObjects { a, _, _ in byId[a.localIdentifier] = a }
        return ids.compactMap { byId[$0] }
    }

    static func thumbnails(_ assets: [PHAsset]) async -> [CGImage?] {
        await withTaskGroup(of: (Int, CGImage?).self) { group in
            for (i, a) in assets.enumerated() {
                group.addTask { (i, await thumbnail(a)) }
            }
            var out = [CGImage?](repeating: nil, count: assets.count)
            for await (i, img) in group { out[i] = img }
            return out
        }
    }

    /// The embedder's input, as on the Mac (PhotoLibrary.embeddingThumbnail): 512 px aspect-fit, fast resize,
    /// fetched from iCloud if the phone only has a placeholder. Degraded first callbacks are skipped.
    static func thumbnail(_ asset: PHAsset) async -> CGImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isSynchronous = false
        let box = OnceBox()
        return await withCheckedContinuation { (c: CheckedContinuation<CGImage?, Never>) in
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFit, options: options
            ) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                guard box.claim() else { return }
                c.resume(returning: image.flatMap(upright))
            }
        }
    }

    /// A CGImage with the UIImage's orientation applied (the model reads pixels as stored).
    static func upright(_ image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cg = image.cgImage { return cg }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }.cgImage
    }
}

final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
