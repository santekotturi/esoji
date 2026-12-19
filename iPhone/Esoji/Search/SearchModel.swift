import EsojiCore
import Foundation
import Observation
import Photos
import SwiftUI

/// Search, as on the Mac: instant results from the words as typed (EsojiCore's quick understanding and engine), then,
/// with Apple Intelligence, the same search refined by its reading of the query (other phrasings, dates, exclusions,
/// favorites, videos, near a place). Strong matches come first; the weaker ones are folded away. Refined results
/// replace the quick ones only if the person hasn't started looking (scrolled, selected, opened a photo); otherwise
/// they wait behind "Show", so the grid never jumps under a finger.
///
/// Places: the phone filters a place by GPS only with Apple Maps' answer for it (Settings › Places, off by default;
/// PlaceResolver). With the setting off, a place search shows results that aren't filtered by place and a notice that
/// offers to turn it on; a lookup that fails or finds nothing says so, and nothing is ever guessed.
@MainActor @Observable
final class SearchModel {
    static let shared = SearchModel()

    let gallery = GalleryModel(source: .results, items: [])
    /// The words whose results are showing.
    private(set) var query: String?
    private(set) var searching = false
    private(set) var refining = false
    /// What was understood, in a line: "Understood: Jun 1 – Aug 31, 2026 · without cars".
    private(set) var understood: String?
    /// Why the search isn't refined, or what went wrong.
    private(set) var note: String?
    private(set) var all: [PHAsset] = []
    private(set) var strong = 0
    var showWeaker = false { didSet { if showWeaker != oldValue { gallery.setItems(shown) } } }
    /// Refined results that arrived while the person was looking at the quick ones.
    private(set) var pending: Pending?
    private(set) var refineSeconds: Double?
    /// The place the search names, and what became of it (PlaceStatus).
    private(set) var place: PlaceStatus?
    /// The shown results asked for a found place, but no photo with a location is near it, so nothing was filtered.
    private(set) var placeUnmatched = false
    /// A place name being looked up with Apple Maps right now.
    private(set) var lookingUp: String?
    /// "Not Now" on the place notice: hidden for this search only.
    var placeNoticeDismissed = false

    struct Pending { var assets: [PHAsset]; var strong: Int; var understood: String; var note: String?; var placeUnmatched: Bool }

    @ObservationIgnored private var looking = false
    @ObservationIgnored private var generation = 0

    private init() {
        gallery.onLooking = { [weak self] in
            guard let self, self.refining else { return }
            self.looking = true
        }
    }

    /// Strong matches, then (when asked, or when nothing clearly matches) the weaker ones.
    var shown: [PHAsset] {
        strong == 0 || showWeaker ? all : Array(all.prefix(strong))
    }

    var weaker: Int { max(all.count - strong, 0) }

    func clear() {
        generation += 1
        query = nil; searching = false; refining = false; understood = nil; note = nil; pending = nil
        place = nil; placeUnmatched = false; lookingUp = nil; placeNoticeDismissed = false
        all = []; strong = 0; showWeaker = false
        gallery.setItems([])
    }

    func showPending() {
        guard let p = pending else { return }
        pending = nil
        placeUnmatched = p.placeUnmatched
        apply(p.assets, strong: p.strong, understood: p.understood, note: p.note, toTop: true)
    }

    /// The place notice's Turn On: the setting on (the notice said what is sent), then the same search again.
    func turnOnPlaceLookup() {
        UserDefaults.standard.set(true, forKey: PlaceLookup.settingKey)
        if let q = query { run(q) }
    }

    /// Try Again after a failed lookup (nothing was remembered, so it asks Apple Maps again).
    func retry() { if let q = query { run(q) } }

    func run(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let app = AppModel.shared
        guard !q.isEmpty, let index = app.index, let model = app.embedder, app.indexState == .ready else { return }
        let embedder = QueryEmbedder(embedder: model)
        generation += 1
        let gen = generation
        query = q
        searching = true; refining = false; pending = nil; looking = false; note = nil; understood = nil
        refineSeconds = nil; place = nil; placeUnmatched = false; lookingUp = nil; placeNoticeDismissed = false
        Task {
            do {
                // A place written in the words ("photos from Paris"): looked up first (remembered, or asked once).
                let people = await index.personNames()
                if let name = SearchPipeline.placeName(q, planned: nil, people: people) {
                    place = await resolve(name, index: index, gen: gen)
                    guard gen == generation else { return }
                }
                let (quick, instant) = try await SearchPipeline.instant(q, index: index, embedder: embedder, place: place)
                let quickPlan = instant.plan, hits = instant.hits
                guard gen == generation else { return }
                app.queryEmbedMs = hits.embedMs
                app.queryRankMs = hits.rankMs
                app.stats.lastQueryMs = instant.seconds * 1000
                let found = Self.describe(quickPlan, quick: true, place: place, hits: hits)
                showWeaker = false
                placeUnmatched = hits.unmatchedNear
                apply(PhotoSource.assets(hits.localIds), hits: hits, understood: found, note: nil, toTop: true)
                searching = false

                // Refine: the understanding made earlier today for the same words, else Apple Intelligence's.
                let r0 = Date()
                var planned = await index.rememberedPlan(q)
                if planned == nil {
                    guard OnDeviceSearch.available else {
                        note = "Searched your words as typed. \(OnDeviceSearch.unavailableReason ?? "")"
                        return
                    }
                    refining = true
                    let o = await OnDeviceSearch.understand(q)
                    guard gen == generation else { return }
                    if let e = o.error { refining = false; note = "Couldn't refine: \(e)"; return }
                    planned = o.plan
                    if let p = o.plan { await index.remember(q, plan: p) }
                }
                guard let planned else { refining = false; return }
                refining = true
                // A place only the model read ("Tokyo" on its own, "photos from paris"): looked up now.
                if place == nil, let name = SearchPipeline.placeName(q, planned: planned, people: people) {
                    place = await resolve(name, index: index, gen: gen)
                    guard gen == generation else { return }
                }
                let step = try await SearchPipeline.refine(q, quick: quick, planned: planned, index: index, embedder: embedder, place: place)
                let plan = step.plan, refined = step.hits
                guard gen == generation else { return }
                refining = false
                let seconds = Date().timeIntervalSince(r0)
                refineSeconds = seconds
                let assets = PhotoSource.assets(refined.localIds)
                let line = Self.describe(plan, quick: false, place: place, hits: refined) ?? "Understood your search."
                // Quick enough, or the person hasn't started looking: swap in. Otherwise hold them behind Show.
                if looking && seconds >= 1.5 {
                    pending = Pending(assets: assets, strong: Self.strongCount(refined, assets), understood: line, note: nil,
                                      placeUnmatched: refined.unmatchedNear)
                } else {
                    placeUnmatched = refined.unmatchedNear
                    apply(assets, hits: refined, understood: line, note: nil, toTop: false)
                }
            } catch {
                guard gen == generation else { return }
                searching = false; refining = false; lookingUp = nil
                note = error.localizedDescription
            }
        }
    }

    /// Looks a place up (PlaceResolver), showing "Looking up …" while Apple Maps is asked.
    private func resolve(_ name: String, index: LibraryIndex, gen: Int) async -> PlaceStatus {
        if PlaceLookup.enabled { lookingUp = name }
        let s = await PlaceResolver.resolve(name, index: index)
        if gen == generation { lookingUp = nil }
        return s
    }

    private func apply(_ assets: [PHAsset], hits: LibraryIndex.Hits, understood: String?, note: String?, toTop: Bool) {
        apply(assets, strong: Self.strongCount(hits, assets), understood: understood, note: note, toTop: toTop)
    }

    private func apply(_ assets: [PHAsset], strong: Int, understood: String?, note: String?, toTop: Bool) {
        all = assets
        self.strong = strong
        self.understood = understood
        if let note { self.note = note }
        gallery.setItems(shown, toTop: toTop)
    }

    /// Strong matches among the photos PhotoKit could still fetch (a photo deleted since drops out of both).
    private static func strongCount(_ hits: LibraryIndex.Hits, _ assets: [PHAsset]) -> Int {
        let head = Set(hits.localIds.prefix(hits.strong))
        return assets.prefix { head.contains($0.localIdentifier) }.count
    }

    // MARK: What the place line says

    /// The place notice (setting off) shows instead of a line.
    var placeNeedsSetting: String? {
        if case .off(let n)? = place, !placeNoticeDismissed { return n }
        return nil
    }

    /// A plain line about the place, when it isn't filtering: why not, and what is shown instead.
    var placeLine: String? {
        switch place {
        case .failed(let n, let reason)?: return "Couldn’t look up “\(n)”: \(reason). These results aren’t filtered by place."
        case .notFound(let n)?: return "Apple Maps doesn’t know “\(n)”, so these results aren’t filtered by place."
        case .found(_, let a)? where placeUnmatched:
            return "No photos with a location near \(a.name), so photos from everywhere are shown. Photos without a location can’t match a place."
        default: return nil
        }
    }

    var placeFailed: Bool { if case .failed? = place { return true }; return false }

    // MARK: What was understood

    /// Only what narrows or orders the search: people, place, dates, kind, favorites, exclusions, best first. A place
    /// is named only when it filtered: "near Paris, France" for one Apple Maps found, "in …" for a name the library's
    /// own places matched; never one that was only read from the words.
    static func describe(_ p: Plan, quick: Bool, place: PlaceStatus?, hits: LibraryIndex.Hits) -> String? {
        var parts: [String] = []
        if !p.people.isEmpty { parts.append(p.people.joined(separator: ", ")) }
        if let a = place?.answer, p.near != nil, !hits.unmatchedNear { parts.append("near " + a.name) }
        let named = p.places.filter { !hits.unmatchedPlaces.contains($0) }
        if !named.isEmpty { parts.append("in " + named.joined(separator: ", ")) }
        if let d = dates(p.dateFrom, p.dateTo) { parts.append(d) }
        if p.kind == "video" { parts.append("videos") } else if p.kind == "screenshot" { parts.append("screenshots") }
        if p.favorite { parts.append("favorites") }
        if !p.avoids.isEmpty { parts.append("without " + p.avoids.joined(separator: ", ")) }
        if p.quality { parts.append("best first") }
        if quick { return parts.isEmpty ? nil : "Found: " + parts.joined(separator: " · ") }
        let alts = p.queries.isEmpty ? nil : "also as “\(p.queries.prefix(2).joined(separator: "”, “"))”"
        let all = parts + (alts.map { [$0] } ?? [])
        return all.isEmpty ? "Understood your search." : "Understood: " + all.joined(separator: " · ")
    }

    private static func dates(_ from: String?, _ to: String?) -> String? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let a = from.flatMap(f.date), b = to.flatMap(f.date)
        func day(_ d: Date, year: Bool) -> String { d.formatted(year ? .dateTime.month(.abbreviated).day().year() : .dateTime.month(.abbreviated).day()) }
        switch (a, b) {
        case let (a?, b?):
            if Calendar.current.isDate(a, inSameDayAs: b) { return day(a, year: true) }
            let sameYear = Calendar.current.component(.year, from: a) == Calendar.current.component(.year, from: b)
            return "\(day(a, year: !sameYear)) – \(day(b, year: true))"
        case let (a?, nil): return "since \(day(a, year: true))"
        case let (nil, b?): return "until \(day(b, year: true))"
        default: return nil
        }
    }
}
