import Observation
import Photos

/// One of Photos' media types (a smart album), with how many photos it has.
struct MediaType: Identifiable, Hashable, Sendable {
    /// The smart album's localIdentifier: it opens as an album (GallerySource.album).
    let id: String
    let title: String
    let icon: String
    let count: Int
}

/// Collections' Media Types, as Photos lists them: PhotoKit's smart albums, each with its count, only the non-empty
/// ones. Counted off the main thread once, then again a few seconds after the library changes (never on every
/// appearance: counting a 38,000-photo library's albums takes a moment). Read-only.
@MainActor @Observable
final class MediaTypesModel {
    static let shared = MediaTypesModel()

    private(set) var types: [MediaType] = []
    private(set) var loaded = false
    @ObservationIgnored private var observer: ChangeObserver?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var counting = false

    /// Photos' order (iOS 27's Collections › Media Types).
    nonisolated static let kinds: [(PHAssetCollectionSubtype, String, String)] = [
        (.smartAlbumVideos, "Videos", "video"),
        (.smartAlbumSelfPortraits, "Selfies", "person.crop.square"),
        (.smartAlbumLivePhotos, "Live Photos", "livephoto"),
        (.smartAlbumDepthEffect, "Portrait", "cube"),
        (.smartAlbumLongExposures, "Long Exposure", "plusminus.circle"),
        (.smartAlbumPanoramas, "Panoramas", "pano"),
        (.smartAlbumTimelapses, "Time-lapse", "timelapse"),
        (.smartAlbumSlomoVideos, "Slo-mo", "slowmo"),
        (.smartAlbumCinematic, "Cinematic", "film"),
        (.smartAlbumBursts, "Bursts", "square.stack.3d.down.right"),
        (.smartAlbumScreenshots, "Screenshots", "camera.viewfinder"),
        (.smartAlbumScreenRecordings, "Screen Recordings", "record.circle"),
        (.smartAlbumAnimated, "Animated", "square.stack.3d.forward.dottedline"),
        (.smartAlbumRAW, "RAW", "r.square"),
        (.smartAlbumSpatial, "Spatial", "visionpro"),
    ]

    /// Counts once (later calls do nothing until the library changes).
    func start() {
        guard !loaded, !counting else { return }
        if observer == nil {
            observer = ChangeObserver { [weak self] _ in self?.libraryChanged() }
        }
        Task { await count() }
    }

    func type(_ id: String) -> MediaType? { types.first { $0.id == id } }

    private func libraryChanged() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await count()
        }
    }

    private func count() async {
        guard !counting else { return }
        counting = true
        defer { counting = false }
        let found = await Task.detached(priority: .utility) { Self.read() }.value
        if found != types { types = found }
        loaded = true
    }

    nonisolated private static func read() -> [MediaType] {
        kinds.compactMap { subtype, title, icon in
            guard let album = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil).firstObject
            else { return nil }
            let n = PHAsset.fetchAssets(in: album, options: nil).count
            return n > 0 ? MediaType(id: album.localIdentifier, title: title, icon: icon, count: n) : nil
        }
    }
}
