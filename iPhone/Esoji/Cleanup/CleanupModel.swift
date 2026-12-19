import Observation
import Photos
import SwiftUI

/// A group of copies (or similar shots) on screen, and what the person chose to keep (the Mac's DupGroup).
struct DupGroup: Identifiable, Hashable {
    /// The first photo's localIdentifier (as on the Mac): stable while the group is.
    let id: String
    /// localIdentifiers in the order shown: duplicates oldest first (the Mac's order), similar shots with the
    /// suggested keeper first.
    let ids: [String]
    /// The suggested keeper: favorites first, then the largest (copies) or the best shot (similar).
    let suggested: String
    /// The person's first pick: gets the others' favorite and albums. nil: keep none.
    var keep: String?
    /// More photos to keep.
    var alsoKeep: Set<String> = []
    let kind: String
    let created: Date?

    func kept(_ id: String) -> Bool { id == keep || alsoKeep.contains(id) }
    var toDelete: [String] { ids.filter { !kept($0) } }
    var keepsNone: Bool { keep == nil && alsoKeep.isEmpty }
    var choice: MergeChoice { MergeChoice(groupID: id, ids: ids, keep: keep, alsoKeep: ids.filter { alsoKeep.contains($0) }) }
}

/// Collections' Utilities: Duplicates and Similar Shots (their groups and the keepers you chose, kept for the session
/// along with your place in each list) and Receipts & Documents. Loaded from the index off the main thread, again only
/// when the index changed (a ranking pass, photos added or removed), never on every appearance. Deleting goes through
/// esoji's confirmation (DeleteConfirmationDialog) and ConfirmedDelete only; Remove a Person's Delete… goes the same
/// way (askToDeletePhotos, then merge), so there is one path to the delete.
@MainActor @Observable
final class CleanupModel {
    static let shared = CleanupModel()

    private(set) var duplicates: [DupGroup] = []
    private(set) var similar: [DupGroup] = []
    private(set) var utility: [String] = []
    private(set) var ranked = false
    private(set) var qualityChecked = false
    private(set) var loaded = false
    private(set) var loading = false
    /// A merge is running (iOS's prompt may be up).
    private(set) var busy = false
    /// Preparing esoji's confirmation (Merge All reads every photo's file type first).
    private(set) var preparing = false
    /// The last outcome, said once at the bottom of the screen.
    var message: String?
    /// The confirmation on screen.
    var pending: DeletePlan?
    /// The screen whose button asked for it ("list", "deck" or "tray"): only that screen shows the confirmation, so
    /// two screens on the navigation stack never both present it.
    private(set) var asker: String?
    /// The group each list was scrolled to, so leaving and coming back keeps your place.
    var anchor: [String: String] = [:]
    private var loadedKey: String?

    private var key: String { "\(AppModel.shared.rankGeneration)|\(AppModel.shared.indexGeneration)" }

    func groups(_ kind: String) -> [DupGroup] { kind == "duplicates" ? duplicates : similar }

    /// Loads when the index changed since the last load (or never loaded).
    func refreshIfNeeded() {
        guard AppModel.shared.index != nil, !loading, loadedKey != key else { return }
        Task { await load() }
    }

    func load() async {
        guard let index = AppModel.shared.index, !loading else { return }
        loading = true
        defer { loading = false }
        let k = key
        guard let c = try? await index.cleanup() else { return }
        ranked = c.ranked
        qualityChecked = c.qualityChecked
        utility = c.utility
        duplicates = merge(c.duplicates, kind: "duplicates", into: duplicates)
        similar = merge(c.similar, kind: "similar", into: similar)
        loaded = true
        loadedKey = k
    }

    /// New groups from the index, keeping the keepers the person already chose in groups that are unchanged.
    private func merge(_ found: [LibraryIndex.CleanupGroup], kind: String, into old: [DupGroup]) -> [DupGroup] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return found.compactMap { g in
            guard let first = g.ids.first else { return nil }
            let ids = kind == "similar" ? [g.keep] + g.ids.filter { $0 != g.keep } : g.ids
            var group = DupGroup(id: first, ids: ids, suggested: g.keep, keep: g.keep, kind: kind,
                                 created: g.created.map { Date(timeIntervalSince1970: $0) })
            if let o = before[first], Set(o.ids) == Set(ids) { group.keep = o.keep; group.alsoKeep = o.alsoKeep }
            return group
        }
    }

    // MARK: Choosing what to keep (the Mac's chooseKeeper / keepNone)

    /// `adding` false: keep just this one. true: keep this one too, or stop keeping it; stopping the last kept one
    /// keeps none (merging that group deletes every photo, and the confirmation says so).
    func choose(_ group: DupGroup, _ id: String, adding: Bool) {
        update(group) { g in
            if !adding {
                g.keep = id; g.alsoKeep = []
            } else if id == g.keep {
                g.keep = g.ids.first { g.alsoKeep.contains($0) }
                if let next = g.keep { g.alsoKeep.remove(next) }
            } else if g.alsoKeep.contains(id) {
                g.alsoKeep.remove(id)
            } else if g.keep == nil {
                g.keep = id
            } else {
                g.alsoKeep.insert(id)
            }
        }
    }

    func keepNone(_ group: DupGroup) { update(group) { $0.keep = nil; $0.alsoKeep = [] } }

    func resetKeeper(_ group: DupGroup) { update(group) { $0.keep = $0.suggested; $0.alsoKeep = [] } }

    private func update(_ group: DupGroup, _ change: (inout DupGroup) -> Void) {
        if let i = duplicates.firstIndex(where: { $0.id == group.id }), group.kind == "duplicates" { change(&duplicates[i]) }
        if let i = similar.firstIndex(where: { $0.id == group.id }), group.kind == "similar" { change(&similar[i]) }
    }

    func group(_ kind: String, _ id: String) -> DupGroup? { groups(kind).first { $0.id == id } }

    /// "Not Duplicates" / "Not Similar": the group leaves the list and isn't offered again (feedback rows, as the Mac).
    func dismiss(_ group: DupGroup) {
        withAnimation(.smooth) { remove([group.id], kind: group.kind) }
        Task { try? await AppModel.shared.index?.dismissGroup(group.ids) }
    }

    /// The Duplicates deck's Keep All: as Not Duplicates (the same feedback rows, so the Mac reads it too), but the
    /// rows written are remembered so the deck's Undo can take back exactly them. Index rows only; Photos is untouched.
    func keepAll(_ group: DupGroup) {
        let list = groups(group.kind)
        keptAllAt[group.id] = list.firstIndex { $0.id == group.id } ?? 0
        remove([group.id], kind: group.kind)
        let index = AppModel.shared.index
        keptAllRows[group.id] = Task { (try? await index?.dismissGroupUndoably(group.ids)) ?? [] }
    }

    /// Undo of Keep All: the group is back where it was, and the rows Keep All wrote are gone.
    func undoKeepAll(_ group: DupGroup) {
        let at = keptAllAt.removeValue(forKey: group.id) ?? 0
        if self.group(group.kind, group.id) == nil {
            if group.kind == "duplicates" { duplicates.insert(group, at: min(at, duplicates.count)) }
            else { similar.insert(group, at: min(at, similar.count)) }
        }
        let rows = keptAllRows.removeValue(forKey: group.id)
        let index = AppModel.shared.index
        Task { try? await index?.undoDismiss(await rows?.value ?? []) }
    }

    private var keptAllAt: [String: Int] = [:]
    private var keptAllRows: [String: Task<[Int64], Never>] = [:]

    private func remove(_ ids: Set<String>, kind: String) {
        if kind == "duplicates" { duplicates.removeAll { ids.contains($0.id) } } else { similar.removeAll { ids.contains($0.id) } }
    }

    /// Photos that can go if these groups are merged as chosen.
    func removable(_ groups: [DupGroup]) -> Int { groups.reduce(0) { $0 + $1.toDelete.count } }

    // MARK: Merging (a person's tap → esoji's confirmation → ConfirmedDelete → iOS's prompt)

    /// Works out what merging these groups would do and shows esoji's confirmation for it, on the screen whose button
    /// asked (`from`). Deletes nothing.
    func askToMerge(_ groups: [DupGroup], kind: String, from screen: String = "list") {
        let todo = groups.filter { !$0.toDelete.isEmpty }
        guard !todo.isEmpty, !busy, !preparing else { return }
        preparing = true
        asker = screen
        Task {
            let plan = await ConfirmedDelete.plan(todo.map(\.choice), kind: kind)
            preparing = false
            if plan.removeCount == 0 {
                message = plan.missing > 0 ? "Nothing to delete: these photos have changed in Photos since the list was made." : "Nothing to delete."
                await load()
            } else {
                pending = plan
            }
        }
    }

    /// Remove a Person's Delete…: the plan for exactly the photos ticked on its review screen (ConfirmedDelete.plan
    /// with no keeper logic), shown as esoji's confirmation on that screen (`from`: "person"). Deletes nothing.
    func askToDeletePhotos(_ ids: [String], from screen: String) {
        guard !ids.isEmpty, !busy, !preparing else { return }
        preparing = true
        asker = screen
        Task {
            let plan = await ConfirmedDelete.plan(photos: ids)
            preparing = false
            if plan.removeCount == 0 {
                message = "Nothing to delete: these photos are no longer in Photos."
            } else {
                pending = plan
            }
        }
    }

    /// The confirmation for one screen: the plan only while that screen asked for it. Closing it clears the plan.
    func confirmation(for screen: String) -> Binding<DeletePlan?> {
        Binding(get: { self.asker == screen ? self.pending : nil },
                set: { if $0 == nil { self.pending = nil } })
    }

    /// After the person tapped Delete in esoji's confirmation: iOS asks again; then the groups that lost a photo leave
    /// the list. The index follows through the library reconcile (Photos reports the deletions).
    func merge(_ plan: DeletePlan, confirmation: HumanDeleteConfirmation) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            let out = await ConfirmedDelete.perform(plan, confirmation: confirmation)
            let n = out.deleted.count
            var parts: [String] = []
            if n > 0 {
                let gone = Set(out.deleted)
                DupMarks.shared.forget(deleted: gone)
                withAnimation(.smooth) {
                    duplicates.removeAll { !gone.isDisjoint(with: $0.ids) }
                    similar.removeAll { !gone.isDisjoint(with: $0.ids) }
                }
                let noun = plan.kind == "duplicates" ? (n == 1 ? "copy" : "copies")
                    : plan.kind == "person" ? (n == 1 ? "photo" : "photos") : (n == 1 ? "shot" : "shots")
                parts.append("Deleted \(n.formatted()) \(noun)")
                if out.favoritesMoved > 0 { parts.append("moved \(out.favoritesMoved) \(out.favoritesMoved == 1 ? "favorite" : "favorites")") }
                if out.albumAdds > 0 { parts.append("kept \(out.albumAdds) album \(out.albumAdds == 1 ? "spot" : "spots")") }
            }
            let done = parts.joined(separator: " · ")
            if out.notConfirmed {
                message = "Not confirmed by you, so nothing was deleted."
            } else if out.cancelled {
                message = n == 0 ? "Cancelled. Nothing was deleted." : "\(done) (in Recently Deleted for 30 days). Cancelled: the rest were left alone."
            } else if out.changed {
                message = n == 0 ? "Nothing was deleted: these photos have changed in Photos since the list was made."
                                 : "\(done) (in Recently Deleted for 30 days). The rest changed in Photos and were left alone."
                await load()
            } else if let e = out.error {
                message = n == 0 ? "Photos didn't delete them: \(e)" : "\(done) (in Recently Deleted for 30 days). Photos stopped partway: \(e)"
            } else {
                message = "\(done). \(n == 1 ? "It's" : "They're") in Recently Deleted for 30 days."
            }
        }
    }

    /// Refused: the tap didn't count (the dialog was barely shown, or the app wasn't in front).
    func refused() { message = "Deleting needs a tap on Delete in the confirmation. Nothing was deleted." }
}
