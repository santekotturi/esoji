import Observation
import Photos
import UIKit

/// What a gallery shows. Library sources and albums are live `PHFetchResult`s; search results are a short ranked list.
enum GallerySource: Hashable {
    case all, favorites, videos
    case album(String)  // PHAssetCollection.localIdentifier
    case results  // ranked search results, best first

    /// Newest first. PhotoKit fetches lazily, so even 38,000 photos cost only the ids until a cell asks for one.
    func fetch() -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        switch self {
        case .all:
            return PHAsset.fetchAssets(with: options)
        case .results:
            return PHAsset.fetchAssets(withLocalIdentifiers: [], options: nil)
        case .favorites:
            options.predicate = NSPredicate(format: "favorite == YES")
            return PHAsset.fetchAssets(with: options)
        case .videos:
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            return PHAsset.fetchAssets(with: options)
        case .album(let id):
            guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
            else { return PHAsset.fetchAssets(withLocalIdentifiers: [], options: nil) }
            return PHAsset.fetchAssets(in: album, options: options)
        }
    }
}

/// The assets a grid and its viewer page through, by index. Never copies a library fetch into an array.
enum AssetList {
    case fetch(PHFetchResult<PHAsset>)
    case items([PHAsset])

    var count: Int {
        switch self {
        case .fetch(let r): r.count
        case .items(let a): a.count
        }
    }

    subscript(_ i: Int) -> PHAsset {
        switch self {
        case .fetch(let r): r.object(at: i)
        case .items(let a): a[i]
        }
    }

    func index(of id: String) -> Int? {
        switch self {
        case .fetch(let r):
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let i = r.index(of: a)
            return i == NSNotFound ? nil : i
        case .items(let a):
            return a.firstIndex { $0.localIdentifier == id }
        }
    }
}

/// Something a person can do with photos on a screen (select mode's bar, a photo's long-press menu, the viewer):
/// Not This One on Suggested Favorites, thumbs up and down on Find More Like These, Find More Like These everywhere.
/// `run` gets the photos it applies to, as localIdentifiers.
struct GalleryAction: Identifiable {
    let id: String
    let title: String
    let icon: String
    var destructive = false
    /// Shown in the viewer's bottom bar (else only in menus and select mode).
    var inViewer = true
    let run: @MainActor ([String]) -> Void
}

/// One gallery screen's state: the list, select mode and the open viewer. Follows library changes, so a favorite
/// toggled here (or in Photos) shows up without losing the scroll position.
@MainActor @Observable
final class GalleryModel {
    let source: GallerySource
    private(set) var list: AssetList
    /// Bumped on every list change; the viewer re-reads its asset then.
    private(set) var version = 0

    var selecting = false {
        didSet { if !selecting { selected = [] } }
    }
    var selected: Set<String> = []
    /// The viewer, open at this index.
    var viewerIndex: Int?

    /// The grid that shows this list; told about changes so it can animate them in place.
    @ObservationIgnored weak var grid: GalleryGridController?
    /// Called when the person starts looking (drags the grid, selects or opens a photo): search holds refined
    /// results back then, so nothing moves under a finger.
    @ObservationIgnored var onLooking: (() -> Void)?
    /// The dates of the photos on screen ("Nov 7 – 14, 2026"), for the title's subtitle: chronological grids only.
    var visibleRange: String?
    /// Photos are under the header (the grid is scrolled past its first row): the header darkens them, as Photos does.
    var underHeader = false
    /// Room at the top of the grid for a header over it (search's "Understood" line), in points.
    var topInset: CGFloat = 0
    /// Room at the bottom for a card floating there (the Moment screen's Skip This Moment), in points.
    var bottomInset: CGFloat = 0
    /// A small label on some thumbnails (the Moment screen's "esoji's pick"), by localIdentifier.
    @ObservationIgnored var badge: ((String) -> String?)?
    /// This screen's own actions for some photos (the screen's model sets it); Find More Like These is added to them.
    @ObservationIgnored var actions: (([String]) -> [GalleryAction])?
    /// Every action for some photos, the screen's and the shared ones (GalleryContent sets it for the grid's menu).
    @ObservationIgnored var allActions: (([String]) -> [GalleryAction])?
    /// Each thumbnail has a heart that favorites or unfavorites it with one tap (Suggested Favorites' See All), so no
    /// select mode is needed. The tap goes to `onHeart` (GalleryContent sets it: PhotoActions, like every heart).
    var hearts = false
    @ObservationIgnored var onHeart: ((PHAsset) -> Void)?
    /// Photos that should leave a ranked list when they change (a suggestion once it's a favorite). Applied when the
    /// viewer isn't open, so the photo on screen doesn't change under the person's tap.
    @ObservationIgnored var keep: ((PHAsset) -> Bool)?
    @ObservationIgnored private var observer: ChangeObserver?

    init(source: GallerySource, items: [PHAsset]? = nil) {
        self.source = source
        list = items.map { .items($0) } ?? .fetch(source.fetch())
        observer = ChangeObserver { [weak self] change in self?.libraryDidChange(change) }
    }

    /// New search results. `toTop`: show them from the first one (refined results the person asked for).
    func setItems(_ items: [PHAsset], toTop: Bool = false) {
        list = .items(items)
        version += 1
        selected = []
        if let i = viewerIndex { viewerIndex = items.isEmpty ? nil : min(i, items.count - 1) }
        grid?.reload()
        if toTop { grid?.scrollToTop() }
    }

    /// The photos in a ranked list, in order (empty for a library fetch).
    var items: [PHAsset] {
        if case .items(let a) = list { return a }
        return []
    }

    /// Takes these photos out of a ranked list in place (thumbs, Not This One): the rest keep their positions, and an
    /// open viewer moves on to the next photo.
    func remove(_ localIds: Set<String>) {
        guard case .items(let a) = list else { return }
        let openId = viewerIndex.flatMap { $0 < a.count ? a[$0].localIdentifier : nil }
        let before = viewerIndex.map { i in a.prefix(i).filter { localIds.contains($0.localIdentifier) }.count } ?? 0
        let rest = a.filter { !localIds.contains($0.localIdentifier) }
        guard rest.count != a.count else { return }
        list = .items(rest)
        version += 1
        selected.subtract(localIds)
        if let i = viewerIndex {
            if rest.isEmpty { viewerIndex = nil }
            else if let openId, !localIds.contains(openId) { viewerIndex = i - before }
            else { viewerIndex = min(i - before, rest.count - 1) }
        }
        grid?.reload()
    }

    /// The last item on screen, or the open viewer's, whichever is further down: everything up to it stays in place
    /// when a ranked list is refreshed.
    var lookedAt: Int {
        max(grid?.lastVisibleIndex ?? -1, viewerIndex ?? -1)
    }

    /// The viewer closed: photos that should leave the list (keep) leave now.
    func viewerClosed() {
        guard let keep, case .items(let a) = list else { return }
        let rest = a.filter(keep)
        if rest.count != a.count { list = .items(rest); version += 1; grid?.reload() }
    }

    private func libraryDidChange(_ change: PHChange) {
        // The open viewer stays on the same photo when others are added or removed around it.
        let openId = viewerIndex.flatMap { $0 < list.count ? list[$0].localIdentifier : nil }
        switch list {
        case .fetch(let result):
            guard let details = change.changeDetails(for: result) else { return }
            list = .fetch(details.fetchResultAfterChanges)
            version += 1
            grid?.apply(details)
        case .items(let items):
            var changed = false
            var updated: [PHAsset] = items.compactMap { a in
                guard let d = change.changeDetails(for: a) else { return a }
                changed = true
                return d.objectWasDeleted ? nil : d.objectAfterChanges
            }
            guard changed else { return }
            if let keep, viewerIndex == nil { updated = updated.filter(keep) }
            list = .items(updated)
            version += 1
            grid?.reload()
        }
        if !selected.isEmpty {
            // Drop selected photos that are gone.
            let still = PHAsset.fetchAssets(withLocalIdentifiers: Array(selected), options: nil)
            var keep: Set<String> = []
            still.enumerateObjects { a, _, _ in keep.insert(a.localIdentifier) }
            selected.formIntersection(keep)
        }
        if let i = viewerIndex {
            if list.count == 0 {
                viewerIndex = nil
            } else if let openId, let j = list.index(of: openId) {
                viewerIndex = j
            } else {
                viewerIndex = min(i, list.count - 1)
            }
        }
    }

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    var selectedAssets: [PHAsset] {
        PhotoSource.assets(Array(selected))
    }
}

/// PhotoKit's change callback, delivered on the main actor with the change itself.
final class ChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: @MainActor (PHChange) -> Void
    init(onChange: @escaping @MainActor (PHChange) -> Void) {
        self.onChange = onChange
        super.init()
        PHPhotoLibrary.shared().register(self)
    }
    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        nonisolated(unsafe) let change = changeInstance
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onChange(change) } }
    }
}
