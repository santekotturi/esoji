import Foundation
import Photos

/// Library changes since the last complete pass, from PhotoKit's persistent change token. The token is saved when a
/// whole-library run finishes with nothing left to do; after that only inserted photos need work and deleted ones
/// leave the index. Kept per embedder kind in Application Support; holds no photo ids.
@MainActor
enum LibraryChanges {
    struct Summary {
        var inserted = 0
        var deleted: Set<String> = []
        /// No token yet, or PhotoKit expired it: treat the whole library as unchecked.
        var unknown = false
    }

    private static func url(_ kind: EmbedderKind) -> URL {
        AppPaths.support.appendingPathComponent("\(kind.indexDirectory)/change-token.bin")
    }

    static var current: PHPersistentChangeToken { PHPhotoLibrary.shared().currentChangeToken }

    static func save(_ token: PHPersistentChangeToken, for kind: EmbedderKind) {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) else { return }
        try? data.write(to: url(kind), options: .atomic)
    }

    static func clear(for kind: EmbedderKind) { try? FileManager.default.removeItem(at: url(kind)) }

    static func since(for kind: EmbedderKind) -> Summary {
        guard let data = try? Data(contentsOf: url(kind)),
              let token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
        else { return Summary(unknown: true) }
        do {
            var s = Summary()
            for change in try PHPhotoLibrary.shared().fetchPersistentChanges(since: token) {
                let details = try change.changeDetails(for: .asset)
                s.inserted += details.insertedLocalIdentifiers.count
                s.deleted.formUnion(details.deletedLocalIdentifiers)
            }
            return s
        } catch {
            return Summary(unknown: true)
        }
    }
}
