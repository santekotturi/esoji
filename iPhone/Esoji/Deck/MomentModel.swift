import Foundation
import Observation
import Photos

/// Every photo of a deck card's moment (MomentScreen; docs/iphone-design.md, "The Moment screen"). Suggest offers at
/// most two photos of a moment on the Mac (the phone deals them all as cards); here they are together (what Suggest chose
/// among: photos, not screenshots or receipts) and the moment's favorites, in the order they were taken, with a heart
/// on each (the same grid, heart and favorite path as See All: GalleryContent, PhotoActions.setFavorite).
///
/// - Favorites given here tell the deck (SuggestedDeck.momentFavorites): they count as favorited today and leave the
///   queue. Favoriting one doesn't skip the rest.
/// - Skip This Moment (SuggestedDeck.skipMoment) stops esoji suggesting the photos here that aren't favorites, as a
///   "Not this one" row per photo; it never changes Photos, and the deck's Undo takes it back.
@MainActor @Observable
final class MomentModel {
    /// The card the screen was opened on.
    let photoID: String
    let gallery = GalleryModel(source: .results, items: [])
    private(set) var loaded = false
    /// Why there's nothing to show.
    private(set) var problem: String?
    /// The photos the deck suggested from this moment ("esoji's pick").
    private(set) var picks: Set<String> = []
    /// Already not suggested ("Not this one" before): Skip writes nothing for them, so its Undo restores exactly what
    /// it wrote.
    private var notSuggested: Set<String> = []
    private var favoritesAtOpen: Set<String> = []
    /// Favorited here since the screen opened (net of hearts taken back), as last told to the deck.
    private var given: Set<String> = []

    init(photoID: String) {
        self.photoID = photoID
        gallery.hearts = true
        gallery.badge = { [weak self] id in self?.picks.contains(id) == true ? "esoji's pick" : nil }
    }

    func load() async {
        guard let index = AppModel.shared.index else {
            problem = "The index isn't open."
            loaded = true
            return
        }
        do {
            if let m = try await index.momentPhotos(of: photoID) {
                let assets = PhotoSource.assets(m.ids)
                picks = SuggestedDeck.shared.picks(inMomentOf: photoID)
                notSuggested = m.notSuggested
                favoritesAtOpen = Set(assets.filter(\.isFavorite).map(\.localIdentifier))
                gallery.setItems(assets)
            } else {
                problem = "esoji hasn't grouped this photo into a moment yet."
            }
        } catch {
            problem = error.localizedDescription
        }
        loaded = true
    }

    // MARK: What the header says

    private var dates: [Date] { gallery.items.compactMap(\.creationDate) }

    /// The day ("Nov 17, 2026"), or the days a moment spans.
    var title: String {
        GalleryGridController.dates(dates.min(), dates.max()) ?? "This Moment"
    }

    /// The count, and the time it spans on one day ("39 Photos · 9:41 – 10:20 AM").
    var subtitle: String? {
        guard loaded, problem == nil else { return nil }
        let n = gallery.list.count
        var parts = [n == 1 ? "1 Photo" : "\(n.formatted()) Photos"]
        if let lo = dates.min(), let hi = dates.max(), Calendar.current.isDate(lo, inSameDayAs: hi) {
            parts.append(lo == hi ? lo.formatted(date: .omitted, time: .shortened)
                         : (lo..<hi).formatted(.interval.hour().minute()))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Favorites and Skip

    /// What Skip This Moment writes a row for: the photos here that aren't favorites and that esoji still suggests.
    var toSkip: [String] {
        gallery.items.filter { !$0.isFavorite && !notSuggested.contains($0.localIdentifier) }.map(\.localIdentifier)
    }

    /// The grid's photos changed (a heart here or in the viewer): the deck hears what was favorited here, net.
    func photosChanged() {
        let now = Set(gallery.items.filter(\.isFavorite).map(\.localIdentifier)).subtracting(favoritesAtOpen)
        guard now != given else { return }
        SuggestedDeck.shared.momentFavorites(added: now.subtracting(given), removed: given.subtracting(now))
        given = now
    }

    /// Skip This Moment, from the button's tap.
    func skip() {
        let ids = toSkip
        guard !ids.isEmpty else { return }
        SuggestedDeck.shared.skipMoment(from: photoID, written: ids)
    }
}
