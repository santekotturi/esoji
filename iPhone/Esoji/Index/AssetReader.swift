import EsojiCore
import Foundation
import Photos
import UniformTypeIdentifiers

/// Reads the library's photos and videos into `assets` rows, as the Mac's Indexer does from PhotoKit (layer 1):
/// created, kind, screenshot, favorite, size, duration, GPS, burst. Read-only: nothing here changes Photos.
/// Hidden photos are left out (as on the Mac), every burst frame is in.
enum AssetReader {
    /// The asset UUID the index is keyed by: a localIdentifier up to its first "/".
    static func uuid(_ localIdentifier: String) -> String { FlatIndex.uuid(localIdentifier) }

    struct Library: Sendable {
        var records: [AssetRecord]
        var localIds: [String: String]      // uuid -> localIdentifier, to fetch results back from PhotoKit
        /// The photos indexing embeds (PhotoSource.newest's fetch: images, one frame per burst), as localIdentifiers:
        /// Settings counts the ones still waiting from this list.
        var indexable: [String] = []
        var seconds: Double
    }

    /// Every photo and video. About a second per tens of thousands of assets; call it off the main thread.
    static func readAll() -> Library {
        let t0 = Date()
        let o = PHFetchOptions()
        o.includeHiddenAssets = false
        o.includeAllBurstAssets = true
        let result = PHAsset.fetchAssets(with: o)
        var records: [AssetRecord] = []
        var ids: [String: String] = [:]
        var indexable: [String] = []
        records.reserveCapacity(result.count)
        ids.reserveCapacity(result.count)
        result.enumerateObjects { a, _, _ in
            let r = record(a)
            records.append(r)
            ids[r.uuid] = a.localIdentifier
            // A fetch without includeAllBurstAssets (PhotoSource.newest) returns a burst's representative frame only.
            if a.mediaType == .image, a.burstIdentifier == nil || a.representsBurst { indexable.append(a.localIdentifier) }
        }
        return Library(records: records, localIds: ids, indexable: indexable, seconds: Date().timeIntervalSince(t0))
    }

    static func record(_ a: PHAsset) -> AssetRecord {
        let coord = a.location?.coordinate
        return AssetRecord(uuid: uuid(a.localIdentifier), created: a.creationDate?.timeIntervalSince1970 ?? 0,
                           kind: a.mediaType == .video ? 1 : 0, isScreenshot: a.mediaSubtypes.contains(.photoScreenshot),
                           favorite: a.isFavorite, width: a.pixelWidth, height: a.pixelHeight, duration: a.duration,
                           lat: coord?.latitude, lon: coord?.longitude, burst: a.burstIdentifier)
    }

    /// assets.file_type as the Mac fills it: "raw", or the original's type identifier. Asks PhotoKit for the asset's
    /// resources (a few ms), so it is read only for photos indexing or the quality backfill handles anyway.
    static func fileType(_ a: PHAsset) -> String? {
        let resources = PHAssetResource.assetResources(for: a)
        let original = resources.first { $0.type == .photo || $0.type == .video } ?? resources.first
        guard let t = original?.uniformTypeIdentifier else { return nil }
        return UTType(t)?.conforms(to: .rawImage) == true ? "raw" : t
    }
}
