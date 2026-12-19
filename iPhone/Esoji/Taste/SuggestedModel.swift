import EsojiCore
import Foundation
import Observation
import Photos

/// Suggested Favorites: your best recent photos that aren't favorites yet (EsojiCore's Suggest, as the Mac's), the best
/// one or two of each moment, under a lens or your own words; or, with Based on, ranked by how much each looks like a
/// saved set or an album (Sets.suggestLike). The lens, your words and Based on are shared by the deck (SuggestedDeck,
/// one photo at a time) and the grid of every suggestion (SuggestedScreen, "See All"), which loads only while it's on
/// screen. Favoriting is the normal favorite action. "Not this one" is remembered as the Mac remembers it (feedback,
/// context "lens:<lens>").
@MainActor @Observable
final class SuggestedModel {
    static let shared = SuggestedModel()

    /// The lenses that work on the phone. Pets filters on Apple's scene labels on the Mac; the phone has none until
    /// sync, so there it ranks by its descriptions alone (Suggest.suggest useLabels).
    static let lenses: [(id: String, title: String, icon: String)] = [
        ("nature", "Nature", "mountain.2"), ("people", "People", "person.2"), ("pets", "Pets", "pawprint"),
        ("adventure", "Adventure", "figure.hiking"), ("city", "City & Travel", "building.2"),
        ("everything", "Everything", "square.grid.2x2"),
    ]

    let gallery = GalleryModel(source: .results, items: [])
    var lens = UserDefaults.standard.string(forKey: "SuggestLens") ?? "everything" {
        didSet { UserDefaults.standard.set(lens, forKey: "SuggestLens") }
    }
    /// Your own words in place of a lens.
    private(set) var prompt: String?
    private(set) var loading = false
    private(set) var loaded = false
    /// Why there's nothing, or what went wrong.
    private(set) var note: String?
    /// New suggestions after a ranking pass, held back while the person is looking (as search's refined results).
    private(set) var pendingUpdate: [PHAsset]?
    /// The last "Not this one", for Undo.
    private(set) var lastRejected: (ids: [String], context: String)?
    /// "Your Words…" asked from the lens menu (the screen shows the prompt).
    var askingWords = false
    var wordsDraft = ""

    /// The grid (See All) is on screen; while it isn't, a change of lens only marks it stale.
    var onScreen = false
    /// The lens, your words or Based on changed (the deck builds itself again).
    @ObservationIgnored var onSettingsChanged: (() -> Void)?

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var looking = false
    @ObservationIgnored private var loadedRank = -1

    private init() {
        // A photo favorited from its heart in the grid stays, its heart filled, so a second tap can take it back; it
        // leaves on the next load (favorites are never suggested).
        gallery.hearts = true
        gallery.onLooking = { [weak self] in self?.looking = true }
        gallery.actions = { [weak self] ids in
            guard let self else { return [] }
            return [GalleryAction(id: "not-this", title: "Not This One", icon: "hand.thumbsdown") { ids in self.reject(ids) }]
        }
    }

    var lensTitle: String {
        if let prompt { return "“\(prompt)”" }
        return Self.lenses.first { $0.id == lens }?.title ?? "Nature"
    }

    /// The lens needs the image model to embed its words (Everything doesn't).
    var needsModel: Bool { TasteModel.shared.basis == "hearts" && (lens != "everything" || prompt != nil) }

    func setLens(_ id: String) {
        guard id != lens || prompt != nil else { return }
        lens = id
        prompt = nil
        settingsChanged()
    }

    func setPrompt(_ words: String) {
        let w = words.trimmingCharacters(in: .whitespacesAndNewlines)
        prompt = w.isEmpty ? nil : w
        settingsChanged()
    }

    func setBasedOn(_ b: String) {
        let taste = TasteModel.shared
        guard b != taste.basedOn else { return }
        taste.basedOn = b
        settingsChanged()
    }

    private func settingsChanged() {
        if onScreen { load() } else { loaded = false; loadedRank = -1 }
        onSettingsChanged?()
    }

    /// The current suggestions, best first, as localIdentifiers: under the lens or your words, or by Based on. The
    /// deck and the grid both rank through here.
    func rankedIDs() async throws -> [String] {
        let app = AppModel.shared
        guard let index = app.index, app.indexState == .ready else { return [] }
        let basis = TasteModel.shared.basis
        let (lens, prompt) = (self.lens, self.prompt)
        let embedder = app.embedder.map { QueryEmbedder(embedder: $0) }
        if basis == "hearts" {
            return try await index.suggest(lens: lens, prompt: prompt, embedder: embedder)
        } else if basis.hasPrefix("set:"), let id = Int(basis.dropFirst(4)) {
            return try await index.suggestLike(setID: id, albumLocalIds: [])
        } else {
            let album = String(basis.dropFirst(6))
            return try await index.suggestLike(setID: nil, albumLocalIds: Self.albumMembers(album))
        }
    }

    /// Ranks afresh and shows the result from the top.
    func load() {
        let app = AppModel.shared
        guard app.index != nil, app.indexState == .ready else { return }
        generation += 1
        let gen = generation
        loading = true
        note = nil
        pendingUpdate = nil
        looking = false
        let rank = app.rankGeneration
        Task {
            do {
                let ids = try await rankedIDs()
                guard gen == generation else { return }
                gallery.setItems(PhotoSource.assets(ids).filter { !$0.isFavorite }, toTop: true)
                loadedRank = rank
            } catch {
                guard gen == generation else { return }
                gallery.setItems([])
                note = error.localizedDescription
            }
            loading = false
            loaded = true
        }
    }

    /// The screen appeared: load the first time, or when a ranking pass has finished since.
    func appeared() {
        if !loaded || loadedRank != AppModel.shared.rankGeneration { load() }
    }

    /// A ranking pass finished while the screen is open: new suggestions, swapped in unless the person is looking.
    func rankChanged() {
        guard loaded, !loading, onScreen, loadedRank != AppModel.shared.rankGeneration else { return }
        let app = AppModel.shared
        guard let index = app.index, TasteModel.shared.basis == "hearts" else { return }
        let (lens, prompt) = (self.lens, self.prompt)
        let embedder = app.embedder.map { QueryEmbedder(embedder: $0) }
        let rank = app.rankGeneration
        let gen = generation
        Task {
            guard let ids = try? await index.suggest(lens: lens, prompt: prompt, embedder: embedder), gen == generation else { return }
            let assets = PhotoSource.assets(ids).filter { !$0.isFavorite }
            loadedRank = rank
            if assets.map(\.localIdentifier) == gallery.items.map(\.localIdentifier) { return }
            if looking || gallery.viewerIndex != nil || gallery.selecting {
                pendingUpdate = assets
            } else {
                gallery.setItems(assets, toTop: true)
            }
        }
    }

    func showPending() {
        guard let p = pendingUpdate else { return }
        pendingUpdate = nil
        looking = false
        gallery.setItems(p, toTop: true)
    }

    /// "Not this one": out of the list now, never suggested again, its look-alikes pushed down under this lens.
    func reject(_ ids: [String]) {
        guard let index = AppModel.shared.index, !ids.isEmpty else { return }
        let context = "lens:\(lens)"
        gallery.remove(Set(ids))
        lastRejected = (ids, context)
        Task { try? await index.reject(ids, context: context) }
    }

    func undoReject() {
        guard let r = lastRejected, let index = AppModel.shared.index else { return }
        lastRejected = nil
        Task {
            try? await index.undoReject(r.ids, context: r.context)
            load()
        }
    }

    func clearUndo() { lastRejected = nil }

    /// An album's photos, as localIdentifiers.
    static func albumMembers(_ id: String) -> [String] {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return [] }
        let r = PHAsset.fetchAssets(in: album, options: nil)
        var out: [String] = []
        out.reserveCapacity(r.count)
        r.enumerateObjects { a, _, _ in out.append(a.localIdentifier) }
        return out
    }
}
