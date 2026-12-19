import Photos
import UIKit

/// Every change esoji makes to the photo library, each called only from a person's tap: favorite or unfavorite, add
/// to an album (an existing one or a new one), and Remove a Person's hide and unhide (Photos' Hidden album). Nothing
/// here deletes or edits a photo (deleting is ConfirmedDelete's alone), and no background task or automatic code path
/// calls it. scripts/check-safety.sh (section 11) holds hide to the Remove a Person review's Hide button, after its
/// confirmation, and unhide to its Undo and its Hidden by esoji list.
@MainActor
enum PhotoActions {
    static func setFavorite(_ assets: [PHAsset], _ on: Bool) async throws {
        let todo = assets.filter { $0.isFavorite != on }
        guard !todo.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            for a in todo { PHAssetChangeRequest(for: a).isFavorite = on }
        }
    }

    static func add(_ assets: [PHAsset], toAlbum id: String) async throws {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else { throw ActionError.albumGone }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: album)?.addAssets(assets as NSArray)
        }
    }

    /// A new top-level album holding `assets`.
    static func addToNewAlbum(_ assets: [PHAsset], title: String) async throws {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw ActionError.noTitle }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            request.addAssets(assets as NSArray)
        }
    }

    /// Remove a Person's Hide, after its confirmation: exactly these photos move to Photos' Hidden album (out of the
    /// library, Memories and widgets; undoable). esoji's confirmation shows the exact count; iOS then asks to allow it
    /// (its prompt, seen on iOS 27). Unhiding asks nothing.
    /// Returns how many Photos hid (photos already hidden or gone are left out).
    static func hide(_ assets: [PHAsset]) async throws -> Int {
        let todo = assets.filter { !$0.isHidden }
        guard !todo.isEmpty else { return 0 }
        try await PHPhotoLibrary.shared().performChanges {
            for a in todo { PHAssetChangeRequest(for: a).isHidden = true }
        }
        return todo.count
    }

    /// Remove a Person's Undo and Unhide: these photos (by localIdentifier) come back from Photos' Hidden album.
    /// `held`: the photos as the hide had them, for Undo right after. While Photos' Hidden album is locked (Use
    /// Passcode / Face ID, on by default) no app can fetch a hidden photo, not even with includeHiddenAssets (seen on
    /// iOS 27: the Hidden smart album fetches empty), so a later Unhide reaches only what a fetch returns. Returns the
    /// ones shown again; throws hiddenOutOfReach when it can reach none (the person shows them in Photos › Hidden).
    static func unhide(_ localIds: [String], held: [PHAsset] = []) async throws -> Set<String> {
        let o = PHFetchOptions()
        o.includeHiddenAssets = true
        var found: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: localIds, options: o).enumerateObjects { a, _, _ in found[a.localIdentifier] = a }
        let wanted = Set(localIds)
        for a in held where wanted.contains(a.localIdentifier) && found[a.localIdentifier] == nil { found[a.localIdentifier] = a }
        guard !found.isEmpty else { throw ActionError.hiddenOutOfReach }
        let todo = Array(found.values)
        try await PHPhotoLibrary.shared().performChanges {
            for a in todo { PHAssetChangeRequest(for: a).isHidden = false }
        }
        return Set(found.keys)
    }

    enum ActionError: LocalizedError {
        case albumGone, noTitle, hiddenOutOfReach
        var errorDescription: String? {
            switch self {
            case .albumGone: "That album no longer exists."
            case .noTitle: "The album needs a name."
            case .hiddenOutOfReach: "Photos keeps its Hidden album locked, so esoji can't reach these photos now. Show them again in Photos › Collections › Hidden: select them, then Unhide."
            }
        }
    }
}

/// Copies photos' original files into a temporary folder for the share sheet (iCloud downloads allowed). The person
/// picks where they go; nothing is sent anywhere until they do. The folder is emptied before every share.
enum ShareExport {
    static var folder: URL { FileManager.default.temporaryDirectory.appending(path: "share", directoryHint: .isDirectory) }

    static func clear() { try? FileManager.default.removeItem(at: folder) }

    static func files(for assets: [PHAsset]) async -> [URL] {
        clear()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (i, asset) in assets.enumerated() {
            let resources = PHAssetResource.assetResources(for: asset)
            let preferred: [PHAssetResourceType] = asset.mediaType == .video
                ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
            guard let resource = preferred.lazy.compactMap({ t in resources.first { $0.type == t } }).first
                    ?? resources.first else { continue }
            // A subfolder each, so two photos with the same file name don't collide.
            let dir = folder.appending(path: "\(i)", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appending(path: resource.originalFilename)
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let ok: Bool = await withCheckedContinuation { c in
                PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                    c.resume(returning: error == nil)
                }
            }
            if ok { urls.append(url) }
        }
        return urls
    }
}
