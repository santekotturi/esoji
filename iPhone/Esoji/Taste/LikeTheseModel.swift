import EsojiCore
import Foundation
import Observation
import Photos

/// Find More Like These: the library ranked by how much each photo looks like a set (EsojiCore's Sets.moreLike), strong
/// matches first and the weaker ones folded away, as on the Mac. Thumbs up adds a result to the set; thumbs down sends
/// its look-alikes down. The results are ranked again a moment after the last thumb, without moving anything the
/// person has already scrolled to (only what's below it changes). An unsaved set lives for the session (the Mac loses
/// it when you leave); Save Set… keeps it in the index as a saved set. Nothing here changes Photos.
@MainActor @Observable
final class LikeTheseModel {
    static let shared = LikeTheseModel()

    /// The photos you chose and the ones you turned down (uuids, in the order added), and where they came from.
    struct SetState: Equatable {
        var positives: [String] = []
        var negatives: [String] = []
        var from = ""
    }

    let gallery = GalleryModel(source: .results, items: [])
    /// The unsaved set (kept while the app runs), and the saved set open now (nil: the unsaved one).
    private(set) var unsaved = SetState()
    private(set) var savedID: Int?
    private(set) var saved = SetState()
    private(set) var all: [PHAsset] = []
    private(set) var strong = 0
    var showWeaker = false { didSet { if showWeaker != oldValue { gallery.setItems(shown) } } }
    private(set) var loading = false
    private(set) var note: String?

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var rerank: Task<Void, Never>?
    @ObservationIgnored private var rankedFor: Int?? = .none

    private init() {
        gallery.actions = { [weak self] ids in
            guard let self else { return [] }
            return [
                GalleryAction(id: "up", title: ids.count == 1 ? "Add to the Set" : "Add These to the Set", icon: "hand.thumbsup") { self.teach($0, good: true) },
                GalleryAction(id: "down", title: ids.count == 1 ? "Not Like This" : "Not Like These", icon: "hand.thumbsdown") { self.teach($0, good: false) },
            ]
        }
    }

    var current: SetState { savedID == nil ? unsaved : saved }

    /// Strong matches, then (when asked, or when nothing clearly matches) the weaker ones.
    var shown: [PHAsset] { strong == 0 || showWeaker ? all : Array(all.prefix(strong)) }
    var weaker: Int { max(all.count - strong, 0) }

    /// A new unsaved set from these photos (localIdentifiers): "these 12 photos", "this photo", or an album's name.
    func start(localIds: [String], from: String) {
        unsaved = SetState(positives: localIds.map(AssetReader.uuid), negatives: [], from: from)
        savedID = nil
        rankedFor = .none
        load(toTop: true)
    }

    /// The screen for the unsaved set (route .likeThese) or a saved one (route .set) appeared.
    func show(savedID id: Int?) {
        if savedID != id || rankedFor != .some(id) {
            savedID = id
            if id != nil { saved = SetState() }
            showWeaker = false
            load(toTop: true)
        }
    }

    /// Ranks against the set on screen. toTop false: what the person has looked at stays where it is.
    func load(toTop: Bool) {
        let app = AppModel.shared
        guard let index = app.index, app.indexState == .ready else { return }
        rerank?.cancel()
        generation += 1
        let gen = generation
        let id = savedID
        let set = current
        if toTop { all = []; strong = 0; gallery.setItems([]) }
        loading = true
        note = nil
        Task {
            do {
                let r: LibraryIndex.Like
                if let id {
                    let got = try await index.moreLikeSaved(id)
                    guard gen == generation else { return }
                    saved = SetState(positives: got.positives, negatives: got.negatives, from: "")
                    r = got.like
                } else {
                    guard !set.positives.isEmpty else {
                        loading = false; rankedFor = .some(nil)
                        return
                    }
                    r = try await index.moreLike(positives: set.positives, negatives: set.negatives)
                }
                guard gen == generation else { return }
                apply(PhotoSource.assets(r.localIds), strong: r.strong, toTop: toTop)
                note = r.error
                rankedFor = .some(id)
            } catch {
                guard gen == generation else { return }
                note = error.localizedDescription
            }
            loading = false
        }
    }

    /// New results. When not from the top, everything up to the last photo on screen (or in the viewer) keeps its
    /// place and only what's below it is replaced, so nothing moves under a finger.
    private func apply(_ fresh: [PHAsset], strong newStrong: Int, toTop: Bool) {
        if toTop {
            all = fresh
            strong = newStrong
            gallery.setItems(shown, toTop: true)
            return
        }
        let head = Array(gallery.items.prefix(gallery.lookedAt + 1))
        let headIds = Set(head.map(\.localIdentifier))
        let set = Set(current.positives + current.negatives)
        let keptHead = head.filter { !set.contains(AssetReader.uuid($0.localIdentifier)) }
        let rest = fresh.filter { !headIds.contains($0.localIdentifier) }
        all = keptHead + rest
        // what's on screen stays shown, even if it's no longer among the strong matches
        strong = min(all.count, max(newStrong, showWeaker ? 0 : keptHead.count))
        let viewer = gallery.viewerIndex
        gallery.setItems(shown)
        if let viewer, viewer < gallery.list.count { gallery.viewerIndex = viewer }
    }

    /// Thumbs up (into the set) or down (turned down: look-alikes go down). The photos leave the results now; the rest
    /// are ranked again shortly after the last thumb. On a saved set it's stored right away as the set's feedback.
    func teach(_ localIds: [String], good: Bool) {
        guard !localIds.isEmpty else { return }
        let uuids = localIds.map(AssetReader.uuid)
        let gone = Set(uuids)
        func update(_ s: inout SetState) {
            s.positives.removeAll { gone.contains($0) }
            s.negatives.removeAll { gone.contains($0) }
            if good { s.positives += uuids } else { s.negatives += uuids }
        }
        if savedID == nil { update(&unsaved) } else { update(&saved) }
        all.removeAll { localIds.contains($0.localIdentifier) }
        if strong > 0 { strong = min(strong, all.count) }
        gallery.remove(Set(localIds))
        let id = savedID
        let index = AppModel.shared.index
        rerank?.cancel()
        rerank = Task {
            if let id, let index {
                do { try await index.teachSet(id, uuids: uuids, good: good) } catch { note = error.localizedDescription; return }
                await TasteModel.shared.refreshSets()
            }
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            load(toTop: false)
        }
    }

    /// Save Set…: the photos in the set and the ones turned down become a saved set, opened in its place.
    func save(name: String) async -> Int? {
        guard savedID == nil, !unsaved.positives.isEmpty else { return nil }
        guard let id = await TasteModel.shared.createSet(name: name, positives: unsaved.positives, negatives: unsaved.negatives)
        else { return nil }
        // The unsaved set is now this saved set: open it without ranking again.
        saved = SetState(positives: unsaved.positives, negatives: unsaved.negatives, from: "")
        savedID = id
        rankedFor = .some(id)
        unsaved = SetState()
        return id
    }
}
