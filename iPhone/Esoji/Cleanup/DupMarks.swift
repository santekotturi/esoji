import Foundation
import Observation

/// One group the person approved in the Duplicates deck (a right swipe): the photo to keep and the copies marked for
/// the tray. A mark is only a list for the tray to show. It never deletes anything by itself.
struct DupMark: Codable, Hashable, Identifiable {
    var id: String { "\(kind)|\(groupID)" }
    /// "duplicates" or "similar".
    let kind: String
    /// The group's id (its first photo's localIdentifier, as DupGroup).
    let groupID: String
    /// The photo the person keeps.
    let keep: String
    /// localIdentifiers marked to go, in the group's order.
    var marked: [String]
    let at: Date
}

/// The Duplicates deck's tray: the groups approved with a right swipe and the copies marked in each, kept in a small
/// file in Application Support so they survive leaving the deck and relaunching.
///
/// Stored marks are a list to show, never an instruction. Before esoji's confirmation is shown they are checked against
/// the groups as they are now (`validated`): a mark whose group is gone, whose kept photo left the group, or that would
/// leave its group with nothing kept is dropped from the plan, and the kept photo is always kept. Deleting then goes
/// the one way it always does: the tray's button → CleanupModel.askToMerge → ConfirmedDelete.plan (Photos as it is
/// now) → esoji's confirmation, whose Delete button alone makes the HumanDeleteConfirmation → ConfirmedDelete.perform
/// → iOS's prompt. Nothing here reads launch settings or runs on a timer, and nothing here can reach that path.
@MainActor @Observable
final class DupMarks {
    static let shared = DupMarks()

    /// In the order they were marked.
    private(set) var marks: [DupMark] = []

    private let file: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("dup-marks.json")

    private init() {
        if let file, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([DupMark].self, from: data) {
            marks = saved
        }
    }

    func marks(_ kind: String) -> [DupMark] { marks.filter { $0.kind == kind } }

    func isMarked(_ groupID: String, kind: String) -> Bool { marks.contains { $0.kind == kind && $0.groupID == groupID } }

    func mark(_ m: DupMark) {
        marks.removeAll { $0.id == m.id }
        if !m.marked.isEmpty { marks.append(m) }
        save()
    }

    /// Un-marks a whole group: it goes back to the deck.
    func unmark(_ groupID: String, kind: String) {
        marks.removeAll { $0.kind == kind && $0.groupID == groupID }
        save()
    }

    /// Un-marks one photo: it stays with its group's kept photo. The last one un-marks the group.
    func unmark(photo id: String, groupID: String, kind: String) {
        guard let i = marks.firstIndex(where: { $0.kind == kind && $0.groupID == groupID }) else { return }
        marks[i].marked.removeAll { $0 == id }
        if marks[i].marked.isEmpty { marks.remove(at: i) }
        save()
    }

    /// Photos Photos really deleted (after the person confirmed): they leave the marks they were in.
    func forget(deleted: Set<String>) {
        guard !deleted.isEmpty else { return }
        var changed = false
        for i in marks.indices.reversed() {
            let before = marks[i].marked.count
            marks[i].marked.removeAll { deleted.contains($0) }
            if marks[i].marked.count != before { changed = true }
            if marks[i].marked.isEmpty || deleted.contains(marks[i].keep) { marks.remove(at: i); changed = true }
        }
        if changed { save() }
    }

    /// The marks of `kind` checked against the groups as they are now. `groups`: each marked group with its kept photo
    /// and what stays set (keep = the mark's keeper, alsoKeep = every photo of the group not marked), so the group's
    /// `toDelete` is exactly its marked photos that are still in it, never the kept one, never a photo that joined the
    /// group since. `stale`: marks that can't be used (the group is gone, its kept photo left it, nothing marked is
    /// still in it); they are left out of any plan.
    func validated(_ kind: String, groups: [DupGroup]) -> (groups: [DupGroup], stale: [DupMark]) {
        let byID = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var ok: [DupGroup] = [], stale: [DupMark] = []
        for m in marks(kind) {
            guard var g = byID[m.groupID], g.ids.count >= 2, g.ids.contains(m.keep) else { stale.append(m); continue }
            let present = Set(g.ids)
            let marked = Set(m.marked.filter { present.contains($0) && $0 != m.keep })
            guard !marked.isEmpty else { stale.append(m); continue }
            g.keep = m.keep
            g.alsoKeep = present.subtracting(marked).subtracting([m.keep])
            // A group always keeps at least one photo: the kept one is never among those that go.
            guard !g.toDelete.contains(m.keep), g.toDelete.count < g.ids.count else { stale.append(m); continue }
            ok.append(g)
        }
        return (ok, stale)
    }

    /// Drops marks that can't be used any more (Clear in the tray).
    func drop(_ stale: [DupMark]) {
        let ids = Set(stale.map(\.id))
        marks.removeAll { ids.contains($0.id) }
        save()
    }

    private func save() {
        guard let file else { return }
        if let data = try? JSONEncoder().encode(marks) { try? data.write(to: file, options: .atomic) }
    }
}
