import Foundation
import Observation
import Photos

/// What the Duplicates deck and its tray say about each photo, from what Photos records: dimensions, the file's size
/// (all of its files: original, edits, a Live Photo's video), whether it's edited or a favorite. Read off the main
/// thread and cached; read again when a card or the tray asks (a favorite or an edit may have changed). Reads only.
@MainActor @Observable
final class PhotoFacts {
    static let shared = PhotoFacts()

    struct Fact: Sendable, Equatable {
        let width: Int, height: Int
        /// nil when Photos doesn't say.
        let bytes: Int64?
        let edited: Bool
        let favorite: Bool
        let video: Bool
        let created: Date?
    }

    private(set) var facts: [String: Fact] = [:]

    subscript(_ id: String) -> Fact? { facts[id] }

    /// Reads these photos' facts (again).
    func load(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        let found = await Task.detached(priority: .userInitiated) { () -> [String: Fact] in
            var out: [String: Fact] = [:]
            for i in stride(from: 0, to: ids.count, by: 500) {
                PHAsset.fetchAssets(withLocalIdentifiers: Array(ids[i..<min(i + 500, ids.count)]), options: nil)
                    .enumerateObjects { a, _, _ in out[a.localIdentifier] = Self.fact(a) }
            }
            return out
        }.value
        for (k, v) in found where facts[k] != v { facts[k] = v }
    }

    /// The total size of these photos, when Photos gave a size for every one (else nil: honest or nothing).
    func bytes(_ ids: [String]) -> Int64? {
        var sum: Int64 = 0
        for id in ids {
            guard let b = facts[id]?.bytes else { return nil }
            sum += b
        }
        return sum
    }

    nonisolated static func resourceBytes(_ asset: PHAsset) -> Int64? {
        let resources = PHAssetResource.assetResources(for: asset)
        guard !resources.isEmpty else { return nil }
        var total: Int64 = 0
        for resource in resources {
            guard let size = resource.dataSize else { return nil }
            total += Int64(size)
        }
        return total
    }

    nonisolated private static func fact(_ a: PHAsset) -> Fact {
        return Fact(width: a.pixelWidth, height: a.pixelHeight, bytes: resourceBytes(a),
                    edited: a.hasAdjustments, favorite: a.isFavorite, video: a.mediaType == .video, created: a.creationDate)
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
