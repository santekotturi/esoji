import Foundation
import SwiftUI

/// A saved set in the sidebar: photos you chose, kept as a target for Find More Like These and Suggested Hearts
/// (taste/sets.py). Only its name is a row of its own; its photos are feedback rows "set:<id>".
struct SavedSet: Identifiable, Hashable {
    let id: Int
    var name: String
    let count: Int
}

/// Find More Like These: the photos you chose and the ones you turned down while looking (an unsaved set), the saved
/// sets, and what Suggested Hearts is based on. Nothing here changes Photos.
@MainActor
@Observable
final class LikeThese {
    /// The set being looked at: your photos (thumbs up adds), and the ones you turned down (thumbs down).
    var positives: [String] = []
    var negatives: [String] = []
    /// Where an unsaved set came from: "these 12 photos", or the album's name in quotes.
    var from = ""
    var saved: [SavedSet] = []
    /// Dialogs: Save as Set…, Rename…, Delete…
    var naming = false
    var nameDraft = ""
    var renaming: SavedSet?
    var deleting: SavedSet?
    /// Suggested Hearts' "Based on": "hearts" (your hearts, the default), "set:<id>" or "album:<Photos album id>".
    var basedOn = UserDefaults.standard.string(forKey: "SuggestBasedOn") ?? "hearts" {
        didSet { UserDefaults.standard.set(basedOn, forKey: "SuggestBasedOn") }
    }
    @ObservationIgnored var generation = 0
    /// The screen the grid's results were last ranked for (a rerank after teaching keeps them up meanwhile).
    @ObservationIgnored var rankedFor: Source?

    /// Hidden or deleted photos leave the set on screen too (the index forgets them everywhere: index.prune).
    func forget(_ gone: Set<String>) {
        positives.removeAll { gone.contains($0) }
        negatives.removeAll { gone.contains($0) }
    }

    func reset() { positives = []; negatives = []; from = ""; saved = [] }
}

extension AppState {
    /// What Find More Like These starts from: the selection, else the album (or living album) on screen.
    var likeTheseSeed: (uuids: [String], from: String)? {
        if !selection.isEmpty {
            let picked = shown.map(\.uuid).filter { selection.contains($0) }
            let us = picked.isEmpty ? Array(selection) : picked
            return (us, us.count == 1 ? "this photo" : "these \(us.count) photos")
        }
        switch source {
        case .photosAlbum where !assets.isEmpty: return (assets.map(\.uuid), albumTitle.map { "“\($0)”" } ?? "this album")
        case .rule(let id) where !assets.isEmpty: return (assets.map(\.uuid), rules.first { $0.id == id }.map { "“\($0.title)”" } ?? "this album")
        default: return nil
        }
    }

    var canFindMoreLikeThese: Bool { likeTheseSeed != nil && viewer == nil }

    /// Showing Find More Like These results (an unsaved set, or a saved one).
    var showingLikeThese: Bool {
        switch source { case .likeThese, .savedSet: true; default: false }
    }

    var openSavedSet: SavedSet? {
        if case .savedSet(let id) = source { return like.saved.first { $0.id == id } }
        return nil
    }

    /// Toolbar, right-click and ⌘L: photos like the selection (or the open album), ranked by the worker.
    func findMoreLikeThese() {
        guard let seed = likeTheseSeed else { return }
        findMoreLike(seed.uuids, from: seed.from)
    }

    func findMoreLike(_ uuids: [String], from: String) {
        guard !uuids.isEmpty else { return }
        like.positives = uuids
        like.negatives = []
        like.from = from
        like.rankedFor = nil            // a new set: never the last one's results
        viewer = nil
        select(.likeThese)
    }

    /// Ranks the library against the set on screen (reload() calls this for .likeThese and .savedSet).
    func runLikeThese() {
        let src = source
        like.generation += 1
        let g = like.generation
        if like.rankedFor != src { assets = []; strongCount = nil }    // not the last screen's photos under this header
        searching = assets.isEmpty
        searchNote = nil
        Task {
            let r: [String: Any]
            if case .savedSet(let id) = src {
                r = await search.sets("like_saved", ["set": id])
            } else {
                r = await search.sets("like", ["positives": like.positives, "negatives": like.negatives])
            }
            guard source == src, g == like.generation else { return }
            searching = false
            like.rankedFor = src
            if case .savedSet = src { like.positives = (r["members"] as? [String]) ?? [] }
            let us = (r["uuids"] as? [String]) ?? []
            withAnimation(.smooth(duration: 0.3)) { assets = store?.assets(uuids: us) ?? [] }
            strongCount = r["strong"] as? Int
            searchNote = r["error"] as? String
        }
    }

    /// Thumbs up (into the set) or down (photos like it go down) on results, then the rest are ranked again.
    /// On a saved set it's remembered as the set's feedback; on an unsaved one, until you save it or leave.
    func teach(_ uuids: [String], good: Bool) {
        guard showingLikeThese, !uuids.isEmpty else { return }
        let gone = Set(uuids)
        withAnimation(.smooth) { assets.removeAll { gone.contains($0.uuid) } }
        selection.subtract(gone)
        like.positives.removeAll { gone.contains($0) }
        like.negatives.removeAll { gone.contains($0) }
        if good { like.positives += uuids } else { like.negatives += uuids }
        let src = source
        Task {
            if case .savedSet(let id) = src {
                let r = await search.sets("teach", ["set": id, "uuids": uuids, "signal": good ? 1 : -1])
                if let e = r["error"] as? String { searchNote = e; return }
                refreshSidebar()
            }
            guard source == src else { return }
            runLikeThese()
        }
    }

    func saveSet(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !like.positives.isEmpty else { return }
        Task {
            let r = await search.sets("create", ["name": n, "positives": like.positives, "negatives": like.negatives])
            if let e = r["error"] as? String { searchNote = e; return }
            refreshSidebar()
            if let id = r["set"] as? Int { select(.savedSet(id)) }
        }
    }

    func renameSet(_ s: SavedSet, to name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != s.name else { return }
        Task {
            await search.sets("rename", ["set": s.id, "name": n])
            refreshSidebar()
        }
    }

    /// The set and what it learned go; your photos aren't touched.
    func deleteSet(_ s: SavedSet) {
        if source == .savedSet(s.id) { select(.all) }
        if like.basedOn == "set:\(s.id)" { like.basedOn = "hearts" }
        Task {
            await search.sets("delete", ["set": s.id])
            refreshSidebar()
            if source == .best { reload() }
        }
    }

    // MARK: Suggested Hearts, based on a set or an album

    /// What Suggested Hearts is ranked by, in words: nil for your hearts (or a set or album that's gone).
    var basedOnTitle: String? {
        let b = like.basedOn
        if b.hasPrefix("set:"), let id = Int(b.dropFirst(4)) { return like.saved.first { $0.id == id }.map { "“\($0.name)”" } }
        if b.hasPrefix("album:") { return PhotoLibrary.shared.albumTitle(String(b.dropFirst(6))).map { "“\($0)”" } }
        return nil
    }

    func setBasedOn(_ b: String) {
        guard b != like.basedOn else { return }
        like.basedOn = b
        if source == .best { reload() }
    }

    /// Suggestions ranked by how much each looks like the chosen set or album (taste/sets.py suggest_like).
    func suggestBasedOn() async -> (uuids: [String], error: String?) {
        let b = like.basedOn
        var args: [String: Any] = [:]
        if b.hasPrefix("set:"), let id = Int(b.dropFirst(4)) { args["set"] = id }
        else if b.hasPrefix("album:") { args["positives"] = PhotoLibrary.shared.albumUUIDs(String(b.dropFirst(6))) }
        let r = await search.sets("suggest", args)
        return ((r["uuids"] as? [String]) ?? [], r["error"] as? String)
    }

    /// Every album in Photos (folders opened up), for the Based on menu.
    var flatPhotosAlbums: [PhotosAlbum] {
        func flat(_ xs: [PhotosAlbum]) -> [PhotosAlbum] { xs.flatMap { $0.children.map(flat) ?? [$0] } }
        return flat(photosAlbums)
    }
}

extension IndexStore {
    /// Saved sets with how many photos are in each (the latest signal per photo counts), by name.
    func savedSets() -> [SavedSet] {
        let sql = """
        SELECT s.id, s.name, (SELECT COUNT(*) FROM (SELECT signal, MAX(id) FROM feedback
                              WHERE context = 'set:' || s.id GROUP BY uuid) WHERE signal > 0) AS n
        FROM sets s ORDER BY s.name COLLATE NOCASE
        """
        return ((try? db.query(sql)) ?? []).map { r in
            SavedSet(id: r.int("id") ?? 0, name: r.string("name") ?? "", count: r.int("n") ?? 0)
        }
    }
}
