import Foundation
import Observation
import SwiftUI

/// Duplicates or Similar Shots as a deck, one group per card (docs/iphone-design.md, "The Duplicates deck"). The
/// groups are CleanupModel's (the same groups and keeper choices as See All's list); the deck only decides them.
///
/// - Right (Keep 1): the person approves the card's keeper; the other photos of the group are MARKED for the tray
///   (DupMarks). Nothing is deleted by a swipe: deleting happens only from the tray, after esoji's confirmation.
/// - Left (Keep All): these aren't duplicates to the person. Every photo stays and the group isn't offered again: the
///   rows Not Duplicates writes (feedback, dupes:not-duplicates, as the Mac), through CleanupModel.keepAll.
/// - Undo takes back the last decision, whatever it was: the mark is cleared, or Keep All's rows are taken back.
///
/// The order is fixed while the deck is open (the list's, newest first); a group undone comes back on top.
@MainActor @Observable
final class DupDeck {
    static let duplicates = DupDeck(kind: "duplicates")
    static let similar = DupDeck(kind: "similar")
    static func of(_ kind: String) -> DupDeck { kind == "duplicates" ? duplicates : similar }

    struct Toast: Equatable {
        let id = UUID()
        let text: String
        let symbol: String
    }

    enum Decision {
        case marked(DupMark)
        case keptAll(DupGroup)
    }

    let kind: String
    /// Group ids still waiting, the top card first.
    private(set) var order: [String] = []
    private(set) var history: [(groupID: String, decision: Decision)] = []
    /// Groups kept whole in this session (they've left the list, but count in "3 of 41").
    private(set) var keptAllCount = 0
    var toast: Toast?

    private init(kind: String) { self.kind = kind }

    private var cleanup: CleanupModel { .shared }
    private var marks: DupMarks { .shared }

    /// The top three cards.
    var cards: [DupGroup] { order.prefix(3).compactMap { cleanup.group(kind, $0) } }

    var canUndo: Bool { !history.isEmpty }

    /// Groups in this round: waiting, marked (in the tray) and kept whole this session.
    var total: Int { order.count + marks.marks(kind).count + keptAllCount }

    /// "3 of 41": the top card's place.
    var position: Int { min(total - order.count + 1, total) }

    var progress: Double { total == 0 ? 0 : Double(total - order.count) / Double(total) }

    /// Follows the groups as they are now: groups gone from the list (or marked) leave the order; new ones join at the
    /// end, in the list's order. What's already waiting keeps its place.
    func sync() {
        let available = cleanup.groups(kind).filter { !marks.isMarked($0.id, kind: kind) }.map(\.id)
        let set = Set(available)
        var next = order.filter(set.contains)
        let have = Set(next)
        next += available.filter { !have.contains($0) }
        if next != order { order = next }
    }

    // MARK: Deciding

    /// The card's keeper: the person's choice, else the suggested one (a group set to keep none in the list keeps the
    /// suggested one here: the deck always keeps one).
    static func keeper(_ g: DupGroup) -> String { g.keep ?? g.suggested }

    /// The photos a right swipe marks: every photo of the group the person isn't keeping.
    static func goes(_ g: DupGroup) -> [String] {
        g.keepsNone ? g.ids.filter { $0 != g.suggested } : g.toDelete
    }

    func decide(_ g: DupGroup, _ direction: SwipeDirection) {
        guard let i = order.firstIndex(of: g.id) else { return }
        order.remove(at: i)
        switch direction {
        case .right:
            let m = DupMark(kind: kind, groupID: g.id, keep: Self.keeper(g), marked: Self.goes(g), at: Date())
            marks.mark(m)
            history.append((g.id, .marked(m)))
            let n = m.marked.count
            toast = Toast(text: "Marked \(n) for the tray · nothing deleted yet", symbol: "tray.and.arrow.down")
        case .left:
            cleanup.keepAll(g)
            keptAllCount += 1
            history.append((g.id, .keptAll(g)))
            let noun = kind == "duplicates" ? "copies" : "shots"
            toast = Toast(text: "Kept all \(g.ids.count) · won't show these \(noun) again", symbol: "square.on.square")
        }
    }

    /// Takes back the last decision; returns the side the card left by.
    func undo() -> SwipeDirection? {
        guard let e = history.popLast() else { return nil }
        order.removeAll { $0 == e.groupID }
        switch e.decision {
        case .marked:
            marks.unmark(e.groupID, kind: kind)
            order.insert(e.groupID, at: 0)
            toast = Toast(text: "Undone · not marked", symbol: "arrow.uturn.backward")
            return .right
        case .keptAll(let g):
            cleanup.undoKeepAll(g)
            keptAllCount = max(0, keptAllCount - 1)
            order.insert(e.groupID, at: 0)
            toast = Toast(text: "Undone · esoji can show this group again", symbol: "arrow.uturn.backward")
            return .left
        }
    }

    /// A mark taken back in the tray: forget it in Undo's history too (its group is waiting again).
    func trayUnmarked(_ groupID: String) {
        history.removeAll { e in
            if case .marked = e.decision, e.groupID == groupID { return true }
            return false
        }
    }
}
