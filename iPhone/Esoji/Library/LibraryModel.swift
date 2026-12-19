import Observation
import Photos
import SwiftUI

/// What the Library grid shows: the filter button at the top right, beside Select, as in Photos.
enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, favorites, videos
    var id: Self { self }

    var title: String {
        switch self {
        case .all: "All"
        case .favorites: "Favorites"
        case .videos: "Videos"
        }
    }

    /// In the filter menu (Photos' "All Items").
    var menuTitle: String { self == .all ? "All Photos" : title }

    var icon: String {
        switch self {
        case .all: "square.grid.3x3"
        case .favorites: "heart"
        case .videos: "video"
        }
    }

    var source: GallerySource {
        switch self {
        case .all: .all
        case .favorites: .favorites
        case .videos: .videos
        }
    }
}

/// A screen pushed from Home (docs/iphone-design.md: Home is the root; everything else is pushed).
enum Route: Hashable {
    /// Suggested Favorites' deck, and the grid of every suggestion ("See All").
    case suggested, suggestedAll
    /// Daily esoji's deck: today's picks worth a favorite.
    case daily
    /// What the tab bar used to hold, now reached from Home's Search button and its Browse menu.
    case library, collections, search
    case favorites, videos
    case album(String)
    /// Find More Like These on the photos you chose (an unsaved set), or a saved set (its id in the index).
    case likeThese
    case set(Int)
    /// Collections' sections in full: every set, every album, every media type, every utility.
    case sets, albums, mediaTypes, utilities
    /// A media type (a smart album, by its localIdentifier).
    case mediaType(String)
    /// Collections' Utilities. Duplicates and Similar Shots open their deck; `dupList` is the deck's See All (the list
    /// of every group) and `dupTray` its tray (what's marked, and the one Delete button), each for a kind.
    case duplicates, similar, receipts
    case dupList(String), dupTray(String)
    /// Every photo of a deck card's moment (the card's localIdentifier).
    case moment(String)
    /// Remove a Person: the people esoji tells apart by face, one person's review (Core's group id), and the batches
    /// its Hide put in Photos' Hidden album.
    case people, person(String), hiddenByEsoji

    var gallerySource: GallerySource? {
        switch self {
        case .favorites: .favorites
        case .videos: .videos
        case .album(let id), .mediaType(let id): .album(id)
        case .likeThese, .set, .sets, .albums, .mediaTypes, .utilities, .duplicates, .similar, .receipts, .dupList, .dupTray,
             .suggested, .suggestedAll, .daily, .library, .collections, .search, .moment, .people, .person, .hiddenByEsoji: nil
        }
    }
}

struct AlbumInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let count: Int
    /// A regular album the person made (not a shared or synced one), so photos can be added to it.
    let canAdd: Bool
}

/// The navigation state (Home's stack, Settings) and the person's albums.
@MainActor @Observable
final class LibraryModel {
    static let shared = LibraryModel()
    /// The screens pushed over Home.
    var path: [Route] = []
    var filter = LibraryFilter(rawValue: UserDefaults.standard.string(forKey: "LibraryFilter") ?? "") ?? .all {
        didSet { UserDefaults.standard.set(filter.rawValue, forKey: "LibraryFilter") }
    }
    /// Settings (the test app's Index and debug screen), as a sheet.
    var showingSettings = false
    private(set) var albums: [AlbumInfo] = []

    /// Pushes a screen (Find More Like These opens over the screen you started it from).
    func open(_ route: Route) {
        // Choose Photos pushes Library from the unsaved set. Return the selection to
        // that same grid so two controllers never compete for the shared results.
        if route == .likeThese, let index = path.lastIndex(of: route) {
            path = Array(path.prefix(through: index))
            return
        }
        path.append(route)
    }

    /// Swaps a screen for another in place (the unsaved set, once saved, becomes the saved set).
    func replace(_ old: Route, with new: Route) {
        path = path.map { $0 == old ? new : $0 }
    }

    /// Takes a screen out of the stack (a set that was deleted), with what was pushed over it.
    func close(_ route: Route) {
        if path.contains(route) { path = Array(path.prefix { $0 != route }) }
    }

    /// The Library grid ("Choose Photos"): pushed, or the one already open further back.
    func showLibrary() {
        if let i = path.lastIndex(of: .library) { path = Array(path.prefix(through: i)) } else { path.append(.library) }
    }
    @ObservationIgnored private var observer: ChangeObserver?

    func load() {
        refreshAlbums()
        if observer == nil {
            observer = ChangeObserver { [weak self] _ in self?.refreshAlbums() }
        }
    }

    /// User albums, folders flattened, in Photos' order.
    func refreshAlbums() {
        var out: [AlbumInfo] = []
        func walk(_ result: PHFetchResult<PHCollection>) {
            result.enumerateObjects { c, _, _ in
                if let list = c as? PHCollectionList {
                    walk(PHCollection.fetchCollections(in: list, options: nil))
                } else if let album = c as? PHAssetCollection {
                    let estimate = album.estimatedAssetCount
                    let count = estimate == NSNotFound ? PHAsset.fetchAssets(in: album, options: nil).count : estimate
                    out.append(AlbumInfo(id: album.localIdentifier, title: album.localizedTitle ?? "Untitled",
                                         count: count,
                                         canAdd: album.assetCollectionSubtype == .albumRegular && album.canPerform(.addContent)))
                }
            }
        }
        walk(PHCollectionList.fetchTopLevelUserCollections(with: nil))
        if out != albums { albums = out }
    }

    func title(of route: Route) -> String {
        switch route {
        case .suggested: "Suggested Favorites"
        case .suggestedAll: "All Suggestions"
        case .daily: "Daily esoji"
        case .library: "Library"
        case .collections: "Collections"
        case .search: "Search"
        case .favorites: "Favorites"
        case .videos: "Videos"
        case .album(let id): albums.first { $0.id == id }?.title ?? "Album"
        case .likeThese: "More Like These"
        case .set(let id): TasteModel.shared.saved.first { $0.id == id }?.name ?? "Set"
        case .sets: "Sets"
        case .albums: "Albums"
        case .mediaTypes: "Media Types"
        case .utilities: "Utilities"
        case .mediaType(let id): MediaTypesModel.shared.type(id)?.title ?? "Media Type"
        case .duplicates: "Duplicates"
        case .similar: "Similar Shots"
        case .dupList(let kind): kind == "duplicates" ? "Duplicates" : "Similar Shots"
        case .dupTray: "Tray"
        case .receipts: "Receipts & Documents"
        case .moment: "This Moment"
        case .people: "Remove a Person"
        case .person: "Their Photos"
        case .hiddenByEsoji: "Hidden by esoji"
        }
    }
}
