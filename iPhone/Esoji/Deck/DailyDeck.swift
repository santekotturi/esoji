import Foundation
import Observation
import Photos
import SwiftUI

/// Daily esoji (the Mac's Morning esoji, docs/digests.md): once a day, the best photos esoji first saw since the last
/// one, worth a favorite (EsojiCore's Digest, hearts only). Home shows it as a card; tapping it opens the picks in a
/// swipe deck (DailyDeckScreen, on CardStack, with Suggested Favorites' words).
///
/// Made on this iPhone when it can be, never with the image model: after a run (overnight or in the open app) and when
/// the app opens, once today's photos have their scores. While photos of today's window still wait to be indexed or
/// ranked and something can still do that (a run, Process Now, the overnight run), it waits, since a digest made now
/// would miss them for good (the next one starts where this one ends).
///
/// It only proposes. Right (Favorite) favorites the photo in Photos through PhotoActions.setFavorite, from the swipe or
/// tap, and adds a +1 in "hearts" (a kept item of the Mac's hearts plan review). Left (Not this one) adds a -1 in
/// "hearts" (an unticked item): esoji doesn't suggest the photo again, and it stays in the library. Undo takes back the
/// last decision (unfavorites through PhotoActions, or the +1 that cancels the pass). Nothing is deleted, hidden or
/// added to an album.
@MainActor @Observable
final class DailyDeck {
    static let shared = DailyDeck()

    enum Phase: Equatable {
        /// The index isn't open or nothing is indexed yet (the line says why).
        case notReady(String)
        /// Today's photos still need indexing or the ranking pass: how many.
        case waiting(Int)
        /// A digest to show (it may be empty, or all decided).
        case ready
    }

    struct Toast: Equatable {
        let id = UUID()
        let text: String
        let symbol: String
    }

    enum Decision: Equatable { case favorite, favoritedInViewer, pass }
    struct Entry { let id: String; let decision: Decision }

    private(set) var phase: Phase = .notReady("Getting ready…")
    private(set) var daily: LibraryIndex.Daily?
    /// The picks still to decide, the top card first (localIdentifiers).
    private(set) var queue: [String] = []
    private(set) var cards: [DeckCard] = []
    private(set) var history: [Entry] = []
    /// Favorited from this digest's deck (this session).
    private(set) var favorited = 0
    var toast: Toast?
    /// The deck is on screen: a refresh doesn't change the queue under the person then.
    var visible = false
    var viewing: String?

    private var assets: [String: PHAsset] = [:]
    private var notes: [String: String] = [:]
    private var refreshing = false
    private var again = false

    var canUndo: Bool { !history.isEmpty }
    var total: Int { daily?.picks.count ?? 0 }
    /// "3 of 6": the top card among the digest's picks.
    var position: Int? { queue.isEmpty ? nil : total - queue.count + 1 }
    var progress: Double { total == 0 ? 0 : Double(total - queue.count) / Double(total) }

    // MARK: Making and reading today's digest

    /// Reads today's digest, making it first when it's due and the window's photos are ready. Called when the index
    /// opens, after every run, when the app comes back and after library changes; cheap (a few queries).
    func refresh() async {
        if refreshing { again = true; return }
        refreshing = true
        defer {
            refreshing = false
            if again { again = false; Task { await refresh() } }
        }
        let app = AppModel.shared
        guard let index = app.index, app.indexState == .ready, app.countsRead else { phase = .notReady("Getting ready…"); return }
        guard app.counts.embedded > 0 else { phase = .notReady("Starts once your photos are indexed"); return }
        do {
            let pending = try await index.dailyPending()
            if let pending, pending > 0, app.canStillScore {
                phase = .waiting(pending)
                return
            }
            // Due (nil pending means today's is made, or it's before 2 am): make it, or read the one there is.
            apply(pending != nil ? try await index.prepareDaily() : try await index.daily())
        } catch {
            phase = .notReady("Couldn't be made: \(error.localizedDescription)")
        }
    }

    private func apply(_ d: LibraryIndex.Daily?) {
        let changed = d?.id != daily?.id
        guard !visible || changed || daily == nil else { daily = d; return }
        daily = d
        if changed { history = []; favorited = 0; notes = [:] }
        queue = d?.open ?? []
        let found = PhotoSource.assets(queue)
        assets = Dictionary(found.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        // Deleted, or favorited in Photos since: not a card.
        queue = queue.filter { assets[$0].map { !$0.isFavorite } ?? false }
        refreshCards()
        phase = .ready
    }

    /// The deck opened: the digest counts as opened (digests.opened, as the Mac notes it).
    func opened() {
        guard let d = daily, !d.opened, let index = AppModel.shared.index else { return }
        Task { try? await index.markDailyOpened(d.id) }
    }

    private func refreshCards() {
        cards = queue.prefix(3).compactMap { id in
            assets[id].map { DeckCard(id: id, asset: $0, context: nil, secondLook: false, note: notes[id]) }
        }
    }

    // MARK: Deciding

    func decide(_ card: DeckCard, _ direction: SwipeDirection) {
        guard let i = queue.firstIndex(of: card.id), let index = AppModel.shared.index else { return }
        let id = card.id
        queue.remove(at: i)
        notes[id] = nil
        switch direction {
        case .right:
            history.append(Entry(id: id, decision: .favorite))
            favorited += 1
            toast = Toast(text: "Favorited", symbol: "heart.fill")
            Task {
                do {
                    let fresh = PhotoSource.assets([id])
                    guard !fresh.isEmpty else { return }       // gone meanwhile: nothing to favorite
                    try await PhotoActions.setFavorite(fresh, true)
                    try? await index.keepDailyPick(id)
                } catch {
                    favoriteFailed(id, error)
                }
            }
        case .left:
            history.append(Entry(id: id, decision: .pass))
            toast = Toast(text: "Won't be suggested again · still in your library", symbol: "xmark")
            Task { try? await index.passDailyPick(id) }
        }
        refreshCards()
    }

    /// Photos refused the favorite: the card comes back on top, saying why.
    private func favoriteFailed(_ id: String, _ error: Error) {
        guard let e = history.lastIndex(where: { $0.id == id && $0.decision == .favorite }) else { return }
        history.remove(at: e)
        favorited -= 1
        queue.removeAll { $0 == id }
        queue.insert(id, at: 0)
        notes[id] = AppModel.shared.limitedLibrary
            ? "Not favorited: esoji can only change the photos you've shared with it (Settings › Apps › esoji › Photos)."
            : "Not favorited: Photos said “\(error.localizedDescription)”"
        toast = nil
        refreshCards()
    }

    /// Takes back the last decision; returns the side the card left by.
    func undo() -> SwipeDirection? {
        guard let e = history.popLast() else { return nil }
        let id = e.id
        queue.removeAll { $0 == id }
        queue.insert(id, at: 0)
        let index = AppModel.shared.index
        switch e.decision {
        case .favorite, .favoritedInViewer:
            favorited -= 1
            toast = Toast(text: "Undone · not a favorite", symbol: "arrow.uturn.backward")
            // The +1 in "hearts" stays: it only says the photo wasn't turned down.
            Task {
                do {
                    try await PhotoActions.setFavorite(PhotoSource.assets([id]), false)
                    assets[id] = PhotoSource.assets([id]).first ?? assets[id]
                } catch {
                    notes[id] = "Still a favorite in Photos: “\(error.localizedDescription)”"
                    refreshCards()
                }
            }
        case .pass:
            toast = Toast(text: "Undone", symbol: "arrow.uturn.backward")
            Task { try? await index?.undoDailyPass(id) }
        }
        refreshCards()
        return e.decision == .pass ? .left : .right
    }

    /// The viewer closed over the top card: a heart given there counts as the decision (Undo takes it back).
    func viewerClosed(_ id: String) {
        viewing = nil
        guard let fresh = PhotoSource.assets([id]).first else {
            queue.removeAll { $0 == id }
            refreshCards()
            return
        }
        assets[id] = fresh
        guard fresh.isFavorite, queue.first == id else { refreshCards(); return }
        queue.removeFirst()
        history.append(Entry(id: id, decision: .favoritedInViewer))
        favorited += 1
        toast = Toast(text: "Favorited", symbol: "heart.fill")
        if let index = AppModel.shared.index { Task { try? await index.keepDailyPick(id) } }
        refreshCards()
    }
}
