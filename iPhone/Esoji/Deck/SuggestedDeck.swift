import Foundation
import Observation
import Photos
import SwiftUI

/// One card of Suggested Favorites' deck.
struct DeckCard: Identifiable, Equatable {
    let id: String              // localIdentifier
    let asset: PHAsset
    /// "Looks like <set>" when the deck is based on a set or album, or nil.
    let context: String?
    /// Passed once already (this session or an earlier one): passing again is for good.
    let secondLook: Bool
    /// Why the card came back (a favorite Photos refused).
    let note: String?
    /// How many photos Suggest chose among in this photo's moment (1 when it has none).
    var momentSize = 1
    /// True when `context` is a moment line (never, since the card stopped showing one).
    var contextIsMoment = false
}

/// Suggested Favorites as a deck, one photo at a time (docs/iphone-design.md, "Suggested Favorites"). It runs through
/// every current suggestion (SuggestedModel.rankedIDs: the lens or your words, or Based on), best first; the order is
/// fixed when the deck is built, so nothing reshuffles under the person.
///
/// - Right (Favorite) favorites the photo in Photos through PhotoActions.setFavorite, the same call as every heart,
///   and only from that swipe or tap.
/// - Left (Not this one) is "not now" the first time: the photo goes to the back of the queue, and a pass row is kept
///   in the index (LibraryIndex.passContext, which nothing that ranks reads), so it survives relaunch. Passed again, it
///   becomes the "Not this one" the app has always written (feedback, context lens:<lens>, as the Mac) and isn't
///   suggested again. Passing never deletes, hides or changes a photo.
/// - Undo takes back the last decision, whatever it was (unfavorites through PhotoActions, or adds the +1 row that
///   cancels a pass or a "Not this one").
///
/// At the end of the queue the ranking pass runs (what was favorited and passed changes the keeper; AppModel.rankSoon)
/// and the deck is built again from the new ranking: new cards, or "All caught up".
@MainActor @Observable
final class SuggestedDeck {
    static let shared = SuggestedDeck()

    enum Phase: Equatable {
        /// Not built: the index isn't open or nothing is indexed yet (Home says why).
        case idle
        /// The lens needs the image model to read its words, and it's still loading.
        case waitingForModel
        case building
        case ready
        /// The queue is done: ranking again from today's choices, then building a fresh deck.
        case findingMore
        case caughtUp
        case failed(String)
    }

    struct Toast: Equatable {
        let id = UUID()
        let text: String
        let symbol: String
    }

    /// A photo of a skipped moment that was in the queue: where it was, and whether it counted in the round's total.
    struct Skipped: Equatable { let id: String; let index: Int; let counted: Bool }

    enum Decision: Equatable {
        case favorite, favoritedInViewer, pass, never(context: String)
        /// Skip This Moment (the Moment screen): `written` got a "Not this one" row; `skipped` left the queue.
        case skippedMoment(written: [String], skipped: [Skipped])
    }
    struct Entry { let id: String; let decision: Decision; let newlyDecided: Bool }

    private(set) var phase: Phase = .idle
    /// localIdentifiers, the top card first. A first pass moves a photo to the end.
    private(set) var queue: [String] = []
    /// Distinct photos in this round (the "of 412").
    private(set) var total = 0
    /// Photos decided at least once this round.
    private(set) var decided: Set<String> = []
    private(set) var cards: [DeckCard] = []
    private(set) var history: [Entry] = []
    var toast: Toast?
    /// The deck is on screen (a ranking pass doesn't rebuild it under the person then).
    var visible = false
    /// The photo open in the viewer from the deck.
    var viewing: String?
    /// The Moment screen is open over the deck (a ranking pass doesn't rebuild the deck under it either).
    var momentOpen = false

    private var passes: [String: Int] = [:]
    /// The photos counted in this round's total.
    private var roundIDs: Set<String> = []
    private var moments: [String: (moment: Int, size: Int)] = [:]
    private var momentRank: [String: Int] = [:]
    private var notes: [String: String] = [:]
    private var assets: [String: PHAsset] = [:]
    private var basedOnTitle: String?
    private var builtRank = -1
    private var generation = 0
    /// Photos esoji just changed itself, so the library observer doesn't mistake them for changes made elsewhere.
    private var ownChanges: [String: Date] = [:]
    @ObservationIgnored private var observer: ChangeObserver?
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    private init() {
        SuggestedModel.shared.onSettingsChanged = { [weak self] in self?.build() }
    }

    // MARK: Counting

    /// "8 of 412": the photo on top among this round's photos (nil past the first look).
    var position: Int? {
        guard let top = queue.first, !decided.contains(top) else { return nil }
        return min(decided.count + 1, total)
    }

    /// Done for good this round, 0…1 (a photo passed once is still waiting).
    var progress: Double { total == 0 ? 0 : Double(total - queue.count) / Double(total) }

    /// Past the first look: only photos passed once are left.
    var secondLook: Bool { queue.first.map(decided.contains) ?? false }

    var canUndo: Bool { !history.isEmpty }

    /// Photos favorited from the deck today (Undo takes one back).
    private(set) var favoritedToday: Int = {
        let d = UserDefaults.standard
        return d.string(forKey: "DeckFavoritesDay") == SuggestedDeck.today ? d.integer(forKey: "DeckFavoritesCount") : 0
    }()

    private static var today: String { Date().formatted(.iso8601.year().month().day()) }

    private func countFavorite(_ delta: Int) {
        let d = UserDefaults.standard
        if d.string(forKey: "DeckFavoritesDay") != Self.today { favoritedToday = 0 }
        favoritedToday = max(0, favoritedToday + delta)
        d.set(Self.today, forKey: "DeckFavoritesDay")
        d.set(favoritedToday, forKey: "DeckFavoritesCount")
    }

    // MARK: Building

    private var canBuild: Bool {
        let app = AppModel.shared
        return app.index != nil && app.indexState == .ready && app.counts.embedded > 0
    }

    /// Builds the deck the first time it can (at launch, off the main thread's way; never blocks Home).
    func prepare() {
        if observer == nil { observer = ChangeObserver { [weak self] _ in self?.libraryChanged() } }
        switch phase {
        case .idle, .waitingForModel, .failed: build()
        default: break
        }
    }

    /// A ranking pass finished: a deck nobody has started (and nobody is looking at) is built again from it.
    func rankChanged() {
        guard !visible, !momentOpen, history.isEmpty, AppModel.shared.rankGeneration != builtRank else { return }
        switch phase {
        case .ready, .caughtUp: build()
        default: break
        }
    }

    /// Ranks and builds the deck afresh: fresh photos first, best first, then the ones passed once before.
    func build() {
        guard canBuild else { phase = .idle; return }
        let app = AppModel.shared
        if SuggestedModel.shared.needsModel, app.phase != .ready { phase = .waitingForModel; return }
        generation += 1
        let gen = generation
        phase = .building
        Task { await assemble(gen) }
    }

    /// `keepHistory`: a fresh deck after the end of the queue, where Undo still takes back the last decision (its
    /// card joins the new deck on top).
    private func assemble(_ gen: Int, keepHistory: Bool = false) async {
        let app = AppModel.shared
        guard let index = app.index else { phase = .idle; return }
        let rank = app.rankGeneration
        do {
            let ids = try await SuggestedModel.shared.rankedIDs()
            guard gen == generation else { return }
            let found = PhotoSource.assets(ids).filter { !$0.isFavorite }
            let order = found.map(\.localIdentifier)
            let passed = (try? await index.passCounts(order)) ?? [:]
            let sizes = (try? await index.momentSizes(order)) ?? [:]
            guard gen == generation else { return }
            var seen: [Int: Int] = [:]
            var ranks: [String: Int] = [:]
            for id in order {
                guard let m = sizes[id]?.moment else { continue }
                ranks[id] = seen[m, default: 0]
                seen[m, default: 0] += 1
            }
            assets = Dictionary(found.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
            passes = passed
            moments = sizes
            momentRank = ranks
            basedOnTitle = TasteModel.shared.basedOnTitle
            queue = order.filter { passed[$0] == nil } + order.filter { passed[$0] != nil }
            total = queue.count
            decided = []
            if keepHistory {
                // A photo the person can still take back isn't also a new card.
                let undoable = Set(history.map(\.id))
                queue.removeAll { undoable.contains($0) }
                total = queue.count
            } else {
                history = []
            }
            roundIDs = Set(queue)
            notes = [:]
            builtRank = rank
            refreshCards()
            phase = queue.isEmpty ? .caughtUp : .ready
        } catch {
            guard gen == generation else { return }
            queue = []; total = 0; cards = []
            phase = .failed(error.localizedDescription)
        }
    }

    /// The end of the queue: rank again from what was chosen, then build a fresh deck (or say all caught up).
    private func roundEnded() {
        guard !history.isEmpty else { phase = .caughtUp; return }
        generation += 1
        let gen = generation
        phase = .findingMore
        Task {
            let app = AppModel.shared
            let before = app.rankGeneration
            if app.rankSoon() {
                // The pass takes seconds to a minute on a large library; a run already indexing ranks when it ends.
                let started = Date()
                while app.rankGeneration == before, Date().timeIntervalSince(started) < 90 {
                    if !app.runActive, Date().timeIntervalSince(started) > 3 { break }
                    try? await Task.sleep(for: .milliseconds(400))
                    if gen != generation { return }
                }
            }
            guard gen == generation else { return }
            await assemble(gen, keepHistory: true)
        }
    }

    // MARK: The cards on screen

    /// The top three cards (and the next two images' assets fetched ahead). Photos deleted elsewhere drop out quietly.
    private func refreshCards() {
        let ahead = Array(queue.prefix(5))
        let missing = ahead.filter { assets[$0] == nil }
        if !missing.isEmpty {
            for a in PhotoSource.assets(missing) { assets[a.localIdentifier] = a }
        }
        let gone = ahead.filter { assets[$0] == nil }
        if !gone.isEmpty { drop(Set(gone)) }
        cards = queue.prefix(3).compactMap { id in
            assets[id].map {
                DeckCard(id: id, asset: $0, context: context(id), secondLook: (passes[id] ?? 0) > 0, note: notes[id],
                         momentSize: moments[id]?.size ?? 1, contextIsMoment: basedOnTitle == nil && context(id) != nil)
            }
        }
    }

    /// Out of the deck without a decision (deleted, or favorited outside esoji).
    private func drop(_ ids: Set<String>) {
        let ids = ids.intersection(queue)          // only what's still waiting counts (callers may overlap)
        let before = queue.count
        queue.removeAll { ids.contains($0) }
        total -= ids.subtracting(decided).count
        total = max(total, 0)
        if queue.count != before, queue.isEmpty, phase == .ready { roundEnded() }
    }

    /// The card's line: only what the deck is based on, when it's based on a set or album. Nothing about the photo's
    /// moment: the card asks one question (do you like this photo?), and the moment's other photos come up as their
    /// own cards. See This Moment stays in the … menu.
    private func context(_ id: String) -> String? {
        basedOnTitle.map { "Looks like \($0)" }
    }

    // MARK: Deciding

    func decide(_ card: DeckCard, _ direction: SwipeDirection) {
        guard let i = queue.firstIndex(of: card.id) else { return }
        let id = card.id
        queue.remove(at: i)
        notes[id] = nil
        let newly = decided.insert(id).inserted
        switch direction {
        case .right:
            history.append(Entry(id: id, decision: .favorite, newlyDecided: newly))
            countFavorite(1)
            toast = Toast(text: "Favorited", symbol: "heart.fill")
            ownChanges[id] = Date()
            Task {
                do {
                    let fresh = PhotoSource.assets([id])
                    guard !fresh.isEmpty else { return }       // deleted meanwhile: nothing to favorite
                    try await PhotoActions.setFavorite(fresh, true)
                    ownChanges[id] = Date()
                } catch {
                    favoriteFailed(id, error)
                }
            }
        case .left:
            guard let index = AppModel.shared.index else { return }
            if (passes[id] ?? 0) > 0 {
                let context = "lens:\(SuggestedModel.shared.lens)"
                history.append(Entry(id: id, decision: .never(context: context), newlyDecided: newly))
                toast = Toast(text: "Won't be suggested again · still in your library", symbol: "xmark")
                Task { try? await index.reject([id], context: context) }
            } else {
                queue.append(id)
                passes[id] = 1
                history.append(Entry(id: id, decision: .pass, newlyDecided: newly))
                toast = Toast(text: "Passed · back of the queue · still in your library", symbol: "arrow.uturn.down")
                Task { try? await index.recordPass(id) }
            }
        }
        refreshCards()
        if queue.isEmpty { roundEnded() }
    }

    /// Photos refused the favorite: the card comes back on top, saying why.
    private func favoriteFailed(_ id: String, _ error: Error) {
        guard let e = history.lastIndex(where: { $0.id == id && $0.decision == .favorite }) else { return }
        let entry = history.remove(at: e)
        if entry.newlyDecided { decided.remove(id) }
        countFavorite(-1)
        queue.removeAll { $0 == id }
        queue.insert(id, at: 0)
        let limited = AppModel.shared.limitedLibrary
        notes[id] = limited
            ? "Not favorited: esoji can only change the photos you've shared with it (Settings › Apps › esoji › Photos)."
            : "Not favorited: Photos said “\(error.localizedDescription)”"
        toast = nil
        if phase != .ready { generation += 1; phase = .ready }
        refreshCards()
    }

    /// Takes back the last decision; returns the side the card left by.
    func undo() -> SwipeDirection? {
        guard let e = history.popLast() else { return nil }
        let id = e.id
        let wasEnding = phase == .findingMore || phase == .caughtUp
        if wasEnding { generation += 1 }            // cancel the rebuild that the end of the queue started
        if case .skippedMoment(let written, let skipped) = e.decision {
            undoSkip(written: written, skipped: skipped)
            return .left
        }
        queue.removeAll { $0 == id }
        queue.insert(id, at: 0)
        if e.newlyDecided { decided.remove(id) }
        // Decided in the round before this one: it joins this round's count.
        if roundIDs.insert(id).inserted { total += 1 }
        phase = .ready
        let index = AppModel.shared.index
        switch e.decision {
        case .favorite, .favoritedInViewer:
            countFavorite(-1)
            ownChanges[id] = Date()
            toast = Toast(text: "Undone · not a favorite", symbol: "arrow.uturn.backward")
            Task {
                do {
                    try await PhotoActions.setFavorite(PhotoSource.assets([id]), false)
                    ownChanges[id] = Date()
                    assets[id] = PhotoSource.assets([id]).first ?? assets[id]
                } catch {
                    notes[id] = "Still a favorite in Photos: “\(error.localizedDescription)”"
                    refreshCards()
                }
            }
        case .pass:
            passes[id] = nil
            toast = Toast(text: "Undone", symbol: "arrow.uturn.backward")
            Task { try? await index?.undoPass(id) }
        case .never(let context):
            toast = Toast(text: "Undone", symbol: "arrow.uturn.backward")
            Task { try? await index?.undoReject([id], context: context) }
        case .skippedMoment:
            break                                   // handled above (undoSkip)
        }
        refreshCards()
        return e.decision == .favorite || e.decision == .favoritedInViewer ? .right : .left
    }

    /// The viewer closed over the top card: a heart given there counts as the decision (Undo takes it back).
    func viewerClosed(_ id: String) {
        viewing = nil
        guard let fresh = PhotoSource.assets([id]).first else { drop([id]); refreshCards(); return }
        assets[id] = fresh
        guard fresh.isFavorite, queue.first == id else { refreshCards(); return }
        queue.removeFirst()
        let newly = decided.insert(id).inserted
        history.append(Entry(id: id, decision: .favoritedInViewer, newlyDecided: newly))
        countFavorite(1)
        toast = Toast(text: "Favorited", symbol: "heart.fill")
        refreshCards()
        if queue.isEmpty { roundEnded() }
    }

    // MARK: The Moment screen (every photo of the top card's moment)

    /// The photos this deck suggested from the moment of `id` (the "esoji's pick" badges).
    func picks(inMomentOf id: String) -> Set<String> {
        guard let m = moments[id]?.moment else { return [id] }
        return Set(moments.filter { $0.value.moment == m && momentRank[$0.key] != nil }.keys)
    }

    /// Favorites given (and taken back) in the Moment screen: they count as favorited today and leave the queue, now,
    /// while the deck is covered, so nothing jumps when the person comes back. The Moment screen's hearts are their
    /// own undo; the deck's Undo doesn't take them back, and a pass of a photo that is now a favorite can't be undone
    /// into a card again.
    func momentFavorites(added: Set<String>, removed: Set<String>) {
        guard !added.isEmpty || !removed.isEmpty else { return }
        countFavorite(added.count - removed.count)
        quietly {
            history.removeAll { e in
                guard added.contains(e.id) else { return false }
                if case .pass = e.decision { return true }
                if case .never = e.decision { return true }
                return false
            }
            drop(added)
            refreshCards()
        }
    }

    /// Skip This Moment: esoji stops suggesting the moment's photos that aren't favorites (`written`: a "Not this
    /// one" row each, LibraryIndex.skippedMomentContext; Photos is untouched) and they leave the queue. The deck's
    /// Undo takes it back, like a pass. `from`: the card the Moment screen was opened on.
    func skipMoment(from id: String, written: [String]) {
        guard let index = AppModel.shared.index else { return }
        let gone = Set(written)
        let skipped = queue.enumerated().filter { gone.contains($0.element) }
            .map { Skipped(id: $0.element, index: $0.offset, counted: !decided.contains($0.element)) }
        quietly {
            queue.removeAll { gone.contains($0) }
            total = max(0, total - skipped.filter(\.counted).count)
            history.append(Entry(id: id, decision: .skippedMoment(written: written, skipped: skipped), newlyDecided: false))
            toast = Toast(text: written.count == 1 ? "Skipped this moment · won't suggest it again · still in your library"
                          : "Skipped this moment · won't suggest these \(written.count) again · still in your library",
                          symbol: "forward")
            refreshCards()
        }
        Task { try? await index.reject(written, context: LibraryIndex.skippedMomentContext) }
        if queue.isEmpty { roundEnded() }
    }

    /// Undo of Skip This Moment: the +1 rows that cancel exactly the rows it wrote, and its photos back where they were
    /// in the queue (but not one that's a favorite now).
    private func undoSkip(written: [String], skipped: [Skipped]) {
        let favorites = Set(PhotoSource.assets(skipped.map(\.id)).filter(\.isFavorite).map(\.localIdentifier))
        for s in skipped.sorted(by: { $0.index < $1.index }) where !queue.contains(s.id) && !favorites.contains(s.id) {
            queue.insert(s.id, at: min(s.index, queue.count))
            // A new round since (insert succeeds), or this round's total it left.
            if roundIDs.insert(s.id).inserted || s.counted { total += 1 }
        }
        phase = queue.isEmpty ? .caughtUp : .ready
        toast = Toast(text: "Undone · esoji can suggest this moment again", symbol: "arrow.uturn.backward")
        let index = AppModel.shared.index
        Task { try? await index?.undoReject(written, context: LibraryIndex.skippedMomentContext) }
        refreshCards()
    }

    /// Changes made while the deck is covered, without the stack's animations.
    private func quietly(_ change: () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, change)
    }

    // MARK: Changes made elsewhere

    private func libraryChanged() {
        checkTask?.cancel()
        checkTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            check()
        }
    }

    /// Photos deleted (or favorited) outside the deck leave it quietly; the rest get their current state.
    private func check() {
        guard !queue.isEmpty else { return }
        let fresh = Dictionary(PhotoSource.assets(queue).map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Date()
        ownChanges = ownChanges.filter { now.timeIntervalSince($0.value) < 5 }
        var leaving = Set<String>()
        for id in queue {
            guard let a = fresh[id] else { leaving.insert(id); continue }
            if a.isFavorite, ownChanges[id] == nil, id != viewing { leaving.insert(id); continue }
            if assets[id] != nil { assets[id] = a }
        }
        if !leaving.isEmpty { drop(leaving) }
        refreshCards()
    }
}
