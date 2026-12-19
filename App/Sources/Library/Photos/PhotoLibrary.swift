import UniformTypeIdentifiers
import AppKit
import AVFoundation
import Photos

/// Everything that touches PhotoKit. Writes are limited to: create albums/folder, add to albums,
/// remove what we added, delete albums we created, and set/unset hearts. Never deletes, hides or edits a photo.
final class PhotoLibrary: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = PhotoLibrary()
    static let folderTitle = "esoji"

    let images = PHCachingImageManager()
    private var byUUID: [String: PHAsset] = [:]
    private let lock = NSLock()
    var onChange: (() -> Void)?

    func authorize() async -> PHAuthorizationStatus {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if s != .notDetermined { return s }
        return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    func startObserving() { PHPhotoLibrary.shared().register(self) }

    func photoLibraryDidChange(_ changeInstance: PHChange) { onChange?() }

    /// Every visible asset (Hidden excluded, burst frames included).
    func fetchAll() -> PHFetchResult<PHAsset> {
        let o = PHFetchOptions()
        o.includeHiddenAssets = false
        o.includeAllBurstAssets = true
        let r = PHAsset.fetchAssets(with: o)
        var map: [String: PHAsset] = [:]
        map.reserveCapacity(r.count)
        r.enumerateObjects { a, _, _ in map[Self.uuid(a)] = a }
        lock.withLock { byUUID = map }
        return r
    }

    static func uuid(_ a: PHAsset) -> String { String(a.localIdentifier.split(separator: "/").first ?? "") }

    func asset(_ uuid: String) -> PHAsset? {
        if let a = lock.withLock({ byUUID[uuid] }) { return a }
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        let a = PHAsset.fetchAssets(withLocalIdentifiers: ["\(uuid)/L0/001"], options: o).firstObject
        if let a { lock.withLock { byUUID[uuid] = a } }
        return a
    }

    /// The assets as Photos has them right now, in the order asked. Everything that writes uses this: a PHAsset is a
    /// snapshot, and a cached one doesn't know about a heart esoji set a moment ago or a photo that was just deleted.
    func current(_ uuids: [String]) -> [PHAsset] {
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        var found: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: uuids.map { "\($0)/L0/001" }, options: o).enumerateObjects { a, _, _ in
            found[Self.uuid(a)] = a
        }
        lock.withLock { for (u, a) in found { byUUID[u] = a } }
        return uuids.compactMap { found[$0] }
    }

    // MARK: Images

    /// Grid thumbnail as a stream: Photos' quick low-res preview first, then the sharp one. With "Optimize Mac
    /// Storage" the sharp thumbnail may not be on this Mac, so Photos fetches it from iCloud (a small
    /// thumbnail, never the original), exactly as the Photos app does when you scroll. Cancelling the
    /// consuming task (a tile scrolling away) cancels the request.
    func thumbnails(_ uuid: String, side: CGFloat) -> AsyncStream<(image: NSImage, final: Bool)> {
        AsyncStream { cont in
            guard let a = asset(uuid) else { cont.finish(); return }
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            o.isNetworkAccessAllowed = true
            o.resizeMode = .fast
            let id = images.requestImage(for: a, targetSize: CGSize(width: side, height: side), contentMode: .aspectFill, options: o) { img, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if let img { cont.yield((img, !degraded)) }
                let failed = info?[PHImageErrorKey] != nil || (info?[PHImageCancelledKey] as? Bool) == true
                if !degraded || failed { cont.finish() }
            }
            cont.onTermination = { [images] _ in images.cancelImageRequest(id) }
        }
    }

    /// The sharpest thumbnail the stream delivers.
    func thumbnail(_ uuid: String, side: CGFloat) async -> NSImage? {
        var best: NSImage?
        for await t in thumbnails(uuid, side: side) { best = t.image }
        return best
    }

    /// Large image for the viewer. Viewing one photo may download it from iCloud.
    func large(_ uuid: String, side: CGFloat = 2400) async -> NSImage? {
        guard let a = asset(uuid) else { return nil }
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            images.requestImage(for: a, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: o) { img, _ in
                cont.resume(returning: img)
            }
        }
    }

    func playerItem(_ uuid: String) async -> AVPlayerItem? {
        guard let a = asset(uuid), a.mediaType == .video else { return nil }
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true
        o.deliveryMode = .automatic
        return await withCheckedContinuation { cont in
            PHImageManager.default().requestPlayerItem(forVideo: a, options: o) { item, _ in cont.resume(returning: item) }
        }
    }

    /// Thumbnail for the embedder: 512 px if Photos has it locally, else its 256 px copy; if neither is on this
    /// Mac (Optimize Mac Storage), Photos fetches a 512 px thumbnail from iCloud. Synchronous; call off the main thread.
    func embeddingThumbnail(_ a: PHAsset) -> CGImage? {
        let o = PHImageRequestOptions()
        o.isSynchronous = true
        o.isNetworkAccessAllowed = false
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        var out: CGImage?
        for (side, network) in [(512.0, false), (256.0, false), (512.0, true)] where out == nil {
            o.isNetworkAccessAllowed = network
            images.requestImage(for: a, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: o) { img, _ in
                out = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
        }
        return out
    }

    /// Thumbnail for the quality score (PhotoQuality): 512 px from this Mac, else a 512 px thumbnail from iCloud
    /// (never the original). No 256 px fallback: the score isn't reliable that small. Synchronous; call off the main thread.
    func qualityThumbnail(_ a: PHAsset) -> CGImage? {
        let o = PHImageRequestOptions()
        o.isSynchronous = true
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        var out: CGImage?
        for network in [false, true] where out == nil {
            o.isNetworkAccessAllowed = network
            images.requestImage(for: a, targetSize: CGSize(width: PhotoQuality.side, height: PhotoQuality.side), contentMode: .aspectFit, options: o) { img, _ in
                out = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            if let img = out, max(img.width, img.height) < PhotoQuality.minSide { out = nil }   // only a smaller copy here
        }
        return out
    }

    // MARK: Show in Photos

    /// My Albums as Photos shows them: albums and folders, top level first, in Photos' order.
    func userAlbums() -> [PhotosAlbum] {
        func walk(_ result: PHFetchResult<PHCollection>) -> [PhotosAlbum] {
            var out: [PhotosAlbum] = []
            result.enumerateObjects { c, _, _ in
                if let list = c as? PHCollectionList {
                    out.append(PhotosAlbum(id: list.localIdentifier, title: (list.localizedTitle ?? "Folder").trimmingCharacters(in: .whitespaces), count: 0,
                                           children: walk(PHCollection.fetchCollections(in: list, options: nil))))
                } else if let album = c as? PHAssetCollection, album.assetCollectionSubtype == .albumRegular {
                    let n = album.estimatedAssetCount
                    out.append(PhotosAlbum(id: album.localIdentifier, title: (album.localizedTitle ?? "Album").trimmingCharacters(in: .whitespaces),
                                           count: n == NSNotFound ? PHAsset.fetchAssets(in: album, options: nil).count : n, children: nil))
                }
            }
            return out
        }
        return walk(PHCollectionList.fetchTopLevelUserCollections(with: nil))
    }

    /// One of the user's own albums that photos can be added to (not a shared, smart or system album), or nil.
    func editableAlbum(_ id: String) -> PHAssetCollection? {
        guard let a = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject,
              a.assetCollectionType == .album, a.assetCollectionSubtype == .albumRegular, a.canPerform(.addContent) else { return nil }
        return a
    }

    /// The album's name in Photos (not a name esoji or Claude gave it).
    func albumTitle(_ id: String) -> String? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject?.localizedTitle?
            .trimmingCharacters(in: .whitespaces)
    }

    /// The asset ids in an album, in the album's order.
    func albumUUIDs(_ id: String) -> [String] {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return [] }
        var out: [String] = []
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { a, _, _ in out.append(Self.uuid(a)) }
        return out
    }

    func showInPhotos(_ uuid: String) {
        // only a real asset id goes into the script (letters, digits and dashes), never arbitrary text
        guard UUID(uuidString: uuid) != nil else { return }
        let script = "tell application \"Photos\"\nactivate\nspotlight media item id \"\(uuid)/L0/001\"\nend tell"
        DispatchQueue.global().async {
            var err: NSDictionary?
            NSAppleScript(source: script)?.executeAndReturnError(&err)
        }
    }

    // MARK: Writes (only through an approved plan)

    private func libraryFolder(knownID: String?) async throws -> PHCollectionList {
        if let id = knownID, let f = PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [id], options: nil).firstObject { return f }
        var found: PHCollectionList?
        PHCollectionList.fetchTopLevelUserCollections(with: nil).enumerateObjects { c, _, stop in
            if let f = c as? PHCollectionList, f.localizedTitle == Self.folderTitle { found = f; stop.pointee = true }
        }
        if let found { return found }
        var placeholder: String?
        try await PHPhotoLibrary.shared().performChanges {
            placeholder = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: Self.folderTitle)
                .placeholderForCreatedCollectionList.localIdentifier
        }
        guard let placeholder, let f = PHCollectionList.fetchCollectionLists(withLocalIdentifiers: [placeholder], options: nil).firstObject else {
            throw SQLError(description: "could not create the esoji folder")
        }
        return f
    }

    /// Creates the album inside the Library folder and adds the assets. Returns what Undo needs.
    func applyAlbum(title: String, uuids: [String], folderID: String?, existingAlbumID: String? = nil) async throws -> IndexStore.JournalPayload {
        // A living album: add to the album it already made (only photos not in it yet). Undo removes just those.
        // Only ever one of the user's own regular albums: never a shared, smart or system album, whatever a plan says.
        if let existingAlbumID, PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [existingAlbumID], options: nil).firstObject != nil,
           editableAlbum(existingAlbumID) == nil {
            throw NSError(domain: "esoji", code: 2, userInfo: [NSLocalizedDescriptionKey: "esoji only adds photos to your own albums, and this isn't one."])
        }
        if let existingAlbumID, let album = editableAlbum(existingAlbumID) {
            var inside = Set<String>()
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { a, _, _ in inside.insert(Self.uuid(a)) }
            let assets = current(uuids.filter { !inside.contains($0) })
            if !assets.isEmpty {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets(assets as NSArray)
                }
            }
            return .init(albumLocalID: existingAlbumID, createdAlbum: false, folderLocalID: folderID,
                         added: assets.map(Self.uuid), heartsBefore: [:])
        }
        let folder = try await libraryFolder(knownID: folderID)
        let assets = current(uuids)
        var albumID: String?
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            req.addAssets(assets as NSArray)
            let ph = req.placeholderForCreatedAssetCollection
            albumID = ph.localIdentifier
            PHCollectionListChangeRequest(for: folder)?.addChildCollections([ph] as NSArray)
        }
        return .init(albumLocalID: albumID, createdAlbum: true, folderLocalID: folder.localIdentifier,
                     added: assets.map(Self.uuid), heartsBefore: [:])
    }

    /// Merge duplicates the way iOS does: the photo you keep gets the others' heart and albums, then the others are
    /// deleted. One change request, so macOS asks once and cancelling changes nothing. Deleted photos stay in
    /// Photos' Recently Deleted album for 30 days.
    func mergeAndDelete(_ merges: [(keep: String?, remove: [String])],
                        confirmation: HumanDeleteConfirmation) async throws -> (removed: [String], hearted: Int, albumAdds: Int) {
        // Only photos a person confirmed by clicking Delete, with a confirmation made in the last 10 minutes
        // (Merge All runs in batches, each one also confirmed by macOS). A group with no keeper (the person
        // un-ticked every copy) loses all its copies; the dialog they clicked said so.
        let asked = Set(merges.flatMap(\.remove))
        guard !merges.contains(where: { $0.keep.map(confirmation.uuids.contains) ?? false }), confirmation.redeem(asked) else {
            throw NSError(domain: "esoji", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not confirmed by you, so nothing was deleted."])
        }
        var plan: [(keep: PHAsset?, remove: [PHAsset], heart: Bool, albums: [PHAssetCollection])] = []
        // As Photos has them now: a keeper that is gone means nothing of its group is deleted, and hearts are today's.
        var now: [String: PHAsset] = [:]
        for a in current(merges.flatMap { ($0.keep.map { [$0] } ?? []) + $0.remove }) { now[Self.uuid(a)] = a }
        for m in merges {
            guard let keepID = m.keep else {
                let rm = m.remove.compactMap { now[$0] }
                if !rm.isEmpty { plan.append((nil, rm, false, [])) }
                continue
            }
            guard let k = now[keepID] else { continue }
            // Never delete a RAW because its JPEG is kept, or the other way round: ask Photos for each file's real
            // type here, so an out-of-date index can't get it wrong.
            let keepRaw = Self.isRaw(k)
            let rm = m.remove.filter { $0 != keepID }.compactMap { now[$0] }.filter { Self.isRaw($0) == keepRaw }
            guard !rm.isEmpty else { continue }
            var albums: [String: PHAssetCollection] = [:]
            for a in rm {
                PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
                    if c.assetCollectionSubtype == .albumRegular { albums[c.localIdentifier] = c }
                }
            }
            PHAssetCollection.fetchAssetCollectionsContaining(k, with: .album, options: nil).enumerateObjects { c, _, _ in
                albums.removeValue(forKey: c.localIdentifier)
            }
            plan.append((k, rm, !k.isFavorite && rm.contains { $0.isFavorite }, Array(albums.values)))
        }
        guard !plan.isEmpty else { return ([], 0, 0) }
        try await PHPhotoLibrary.shared().performChanges {
            for p in plan {
                guard let k = p.keep else { continue }
                if p.heart { PHAssetChangeRequest(for: k).isFavorite = true }
                for c in p.albums { PHAssetCollectionChangeRequest(for: c)?.addAssets([k] as NSArray) }
            }
            PHAssetChangeRequest.deleteAssets(plan.flatMap(\.remove) as NSArray)
        }
        return (plan.flatMap(\.remove).map(Self.uuid), plan.filter(\.heart).count, plan.reduce(0) { $0 + $1.albums.count })
    }

    /// Delete… (any grid, the viewer) and Remove a Person: deletes exactly the photos you confirmed with a click
    /// (they go to Recently Deleted for 30 days).
    func deletePhotos(_ uuids: [String], confirmation: HumanDeleteConfirmation) async throws -> Int {
        guard confirmation.redeem(Set(uuids)) else {
            throw NSError(domain: "esoji", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not confirmed by you, so nothing was deleted."])
        }
        let assets = current(uuids)
        guard !assets.isEmpty else { return 0 }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
        return assets.count
    }

    /// Hide or show photos (Photos' Hidden album). Hidden photos leave the library, Memories and widgets; reversible.
    func setHidden(_ uuids: [String], _ hidden: Bool) async throws -> Int {
        let o = PHFetchOptions(); o.includeHiddenAssets = true
        let found = PHAsset.fetchAssets(withLocalIdentifiers: uuids.map { "\($0)/L0/001" }, options: o)
        var list: [PHAsset] = []
        found.enumerateObjects { a, _, _ in if a.isHidden != hidden { list.append(a) } }
        guard !list.isEmpty else { return 0 }
        try await PHPhotoLibrary.shared().performChanges {
            for a in list { PHAssetChangeRequest(for: a).isHidden = hidden }
        }
        return list.count
    }

    /// The original is a RAW file (a RAW+JPEG pair stored as one photo counts as RAW too).
    static func isRaw(_ a: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: a).contains { r in
            (r.type == .photo || r.type == .alternatePhoto) && (UTType(r.uniformTypeIdentifier)?.conforms(to: .rawImage) == true)
        }
    }

    func applyHearts(uuids: [String]) async throws -> IndexStore.JournalPayload {
        let assets = current(uuids)
        var before: [String: Bool] = [:]
        for a in assets { before[Self.uuid(a)] = a.isFavorite }
        try await PHPhotoLibrary.shared().performChanges {
            for a in assets where !a.isFavorite { PHAssetChangeRequest(for: a).isFavorite = true }
        }
        return .init(albumLocalID: nil, createdAlbum: false, folderLocalID: nil, added: [], heartsBefore: before)
    }

    /// Restores the exact before-state recorded in the journal.
    func undo(_ p: IndexStore.JournalPayload) async throws {
        if let id = p.albumLocalID, let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            if p.createdAlbum {
                // Removes the album only. The photos stay in the library.
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest.deleteAssetCollections([album] as NSArray)
                }
            } else {
                let assets = current(p.added)
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetCollectionChangeRequest(for: album)?.removeAssets(assets as NSArray)
                }
            }
        }
        if !p.heartsBefore.isEmpty {
            // Fresh from Photos: the cached copy still says "not hearted" right after Apply, and Undo would skip it.
            let restore = current(Array(p.heartsBefore.keys)).compactMap { a in p.heartsBefore[Self.uuid(a)].map { (a, $0) } }
                .filter { $0.0.isFavorite != $0.1 }
            if !restore.isEmpty {
                try await PHPhotoLibrary.shared().performChanges {
                    for (a, was) in restore { PHAssetChangeRequest(for: a).isFavorite = was }
                }
            }
        }
    }

    func setHeart(_ uuid: String, _ on: Bool) async throws {
        guard let a = current([uuid]).first else { return }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).isFavorite = on }
    }
}
