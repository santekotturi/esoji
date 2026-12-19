import AppKit
import Photos
import SwiftUI

/// Home, where the Mac app opens: the iPhone's action-first Home (iPhone/Esoji/Views/HomeView.swift,
/// docs/iphone-design.md) composed for a window instead of a phone.
/// - **Up next** is a hero: the first deck with something waiting, its photos large (a contact sheet, or a cleanup group
///   side by side) and on a solid panel its name in the serif, the count in one unit, and one coral capsule that invites
///   ("Start reviewing"). On a wide page **This or That** stands beside it (the example pair, the coral "or", the
///   learning meter); otherwise it follows the tiles. The lead is chosen once the digest and the suggestions are both
///   read, and then stays for the session while it still has something waiting.
/// - **More to decide**: the other decks as tiles with their photos in each deck's own shape (prints for copies,
///   prints side by side for similar shots, a stack for album ideas, a 2×2 for picks). A tile leads only with ordinary
///   photos (never a screenshot, scan or document), keeps its name and line while its photos load, and shows its shape
///   as empty frames when it has nothing to show. Where four don't fit in a row, compact cards, two by two.
/// - Every state keeps this layout: indexing, caught up, no access, couldn't check and errors put their message and
///   their one coral action in the hero (with photos already in the index, where there are any), This or That keeps
///   its place, and the tiles stand at their final size with a line saying when they'll fill.
/// One accent and warm paper, as on the phone. Nothing on Home favorites, hides or deletes: every card only opens an
/// existing screen. The only glass is the header's controls.
struct HomeView: View {
    @Environment(AppState.self) private var state
    @AppStorage(DigestSettings.dailyOnKey) private var dailyOn = false
    @AppStorage(DigestSettings.weeklyOnKey) private var weeklyOn = false
    @State private var data = HomeData.shared
    @FocusState private var focus: HomeFocus?

    var body: some View {
        GeometryReader { g in
            let gutter: CGFloat = g.size.width < 640 ? 20 : 32
            let width = min(g.size.width - 2 * gutter, Self.maxWidth)
            ScrollView {
                page(width: width)
                    .frame(width: width)
                    .padding(.top, 20)
                    .padding(.bottom, 48)
                    .frame(maxWidth: .infinity)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .defaultScrollAnchor(Self.startAtBottom ? .bottom : .top)
        }
        .background(Color.homePaper)
        .onAppear { data.refresh(state) }
        .onChange(of: state.stats.ranked) { data.refresh(state, force: true) }
        .onChange(of: state.stats.hearts) { data.refresh(state, force: true) }
        .onChange(of: state.showPairs) { _, open in if !open, let store = state.store { data.recheckPairs(store) } }
        .onChange(of: state.stats.pairs) { if let store = state.store { data.recheckPairs(store) } }
        // After the save, not only on close: a last answer can land after Done.
        .onChange(of: state.pairFeedbackSaved) { if let store = state.store { data.recheckPairs(store) } }
        .onChange(of: state.authorized) { data.refresh(state, force: true) }
        .onChange(of: state.phase == .finished) { data.refresh(state, force: true) }
        .onChange(of: candidateLead, initial: true) { _, new in
            guard let new else { return }
            if data.settledLead == nil || !decks.contains(where: { $0.kind == data.settledLead && $0.state.opens }) {
                data.settledLead = new
            }
        }
        // Back from System Settings with access turned on: start, instead of waiting for a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.recheckPhotosAccess()
        }
        #if DEBUG
        .task {
            // Design review only: `-HomeRefreshAt 40,85` runs Home's real refresh at those seconds after launch (the second
            // is what Try again does), so a real worker failure in between can be watched and screenshotted.
            let times = (UserDefaults.standard.string(forKey: "HomeRefreshAt") ?? "").split(separator: ",").compactMap { Double($0) }
            var elapsed = 0.0
            for t in times {
                try? await Task.sleep(for: .seconds(max(0, t - elapsed)))
                elapsed = t
                data.refresh(state, force: true)
            }
        }
        .task {
            // Design review only: `-HomeFocusHero YES` puts keyboard focus on the hero, to check its focus ring.
            guard UserDefaults.standard.bool(forKey: "HomeFocusHero") else { return }
            try? await Task.sleep(for: .seconds(4))
            focus = .hero
        }
        #endif
    }

    static let maxWidth: CGFloat = 1280
    /// This or That stands beside Up next from this content width.
    static let besideWidth: CGFloat = 1060
    static let tasteWidth: CGFloat = 340

    @ViewBuilder private func page(width: CGFloat) -> some View {
        let layout = self.layout
        // This or That is a card while it can be played; in a state page it's one quiet row instead.
        let showsTaste = layout.tasteCaption == nil
        let beside = width >= Self.besideWidth && showsTaste
        // Caught up: This or That is the one thing left to do, so it gets more of the row.
        let tasteWidth = layout.tasteProminent ? min(560, (width - 16) * 0.44) : Self.tasteWidth
        VStack(alignment: .leading, spacing: 0) {
            ForEach(layout.notices, id: \.title) { notice in
                NoticeLine(status: notice, act: perform).padding(.bottom, 14)
            }
            Group {
                if beside {
                    HStack(alignment: .top, spacing: 16) {
                        hero(layout, width: width - 16 - tasteWidth, pageWidth: width)
                        taste(layout, style: .column)
                            .frame(width: tasteWidth)
                            .frame(maxHeight: .infinity)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    hero(layout, width: width, pageWidth: width)
                }
            }
            .id(layout.leadKey)
            .transition(.opacity)

            if !layout.tiles.isEmpty {
                SectionTitle(text: layout.tilesTitle).padding(.top, 28)
                TileGrid(decks: layout.tiles, width: width, open: open)
            }
            if !beside && showsTaste {
                taste(layout, style: width >= 600 ? .row : .column).padding(.top, layout.tasteProminent ? 16 : 28)
            }
            if !layout.quiet.isEmpty || layout.quietTaste != nil {
                SectionTitle(text: "Nothing to decide yet").padding(.top, 32)
                QuietRows(decks: layout.quiet, columns: width >= 760 ? 2 : 1, tasteLine: layout.quietTaste)
            }
            SectionTitle(text: "Also in esoji").padding(.top, 32)
            ToolRows(width: width, digestsOn: dailyOn || weeklyOn, hasMorningDeck: layout.morningShown)
                .disabled(!layout.toolsEnabled)
                .opacity(layout.toolsEnabled ? 1 : 0.55)
        }
        .animation(.smooth(duration: 0.3), value: layout.leadKey)
    }

    @ViewBuilder private func hero(_ layout: HomeLayout, width: CGFloat, pageWidth: CGFloat) -> some View {
        switch layout.lead {
        case .deck(let d):
            UpNextHero(deck: d, width: width, pageWidth: pageWidth, focus: $focus) { open(d.kind) }
        case .state(let s):
            StateHero(status: s, photos: s.showsPhotos ? statePhotos(layout) : [], width: width, pageWidth: pageWidth,
                      focus: $focus, act: perform)
        }
    }

    private func taste(_ layout: HomeLayout, style: TasteCard.Style) -> some View {
        // Caught up: the hero's coral button is the one "Play This or That"; the card keeps its pair and meter.
        TasteCard(pair: layout.tasteCaption == nil ? data.tastePair(excluding: layout.shownPhotos) : [],
                  examples: teachExamples, style: style, caption: layout.tasteCaption, showsAction: !heroPlaysTaste(layout))
    }

    private func heroPlaysTaste(_ layout: HomeLayout) -> Bool {
        if case .state(let s) = layout.lead { return s.action == .playTaste }
        return false
    }

    /// Each photo once per page: a state hero's favorites leave out what the tiles and This or That show.
    private func statePhotos(_ layout: HomeLayout) -> [String] {
        // This or That's example pair is left out only when its card is on the page.
        let used = layout.tasteCaption == nil ? layout.shownPhotos.union(data.tastePair(excluding: layout.shownPhotos)) : layout.shownPhotos
        return Array(data.recent.filter { !used.contains($0) }.prefix(3))
    }

    // MARK: Layout

    /// Without two shots of one moment to compare, This or That is a quiet row, not a card offering a game it can't play.
    private var layout: HomeLayout {
        var l = baseLayout
        // Unknown (the first frame, before Home's refresh has looked) counts as not playable: Play is offered only once
        // a pair is known to remain.
        if canPlayTaste != true, l.tasteCaption == nil {
            l.tasteCaption = Self.noPairsLine
            l.quietTaste = Self.noPairsLine
            l.tasteProminent = false
        }
        return l
    }

    private static let noPairsLine = "Needs two shots of the same moment"

    private var canPlayTaste: Bool? {
        #if DEBUG
        if Self.preview == "nopairs" { return false }
        #endif
        return data.canPlayTaste
    }

    private var baseLayout: HomeLayout {
        if let page = pageStatus {
            let decks = Self.tileKinds.map { HomeDeck.inactive($0, caption: page.caption, loading: false) }
            if page.status.icon == .progress && page.status.progress == nil {
                // Getting ready (seconds): the tiles hold their places, pulsing.
                let tiles = Self.tileKinds.map { HomeDeck.inactive($0, caption: page.caption, loading: true) }
                return HomeLayout(lead: .state(page.status), tiles: tiles, tilesTitle: "More to decide", quiet: [], notices: [],
                                  tasteCaption: page.caption, toolsEnabled: page.toolsEnabled, morningShown: false)
            }
            // A settled state: no blank tiles, the decks and This or That as quiet rows saying when they'll fill.
            return HomeLayout(lead: .state(page.status), tiles: [], tilesTitle: "", quiet: decks, notices: [],
                              tasteCaption: page.caption, toolsEnabled: page.toolsEnabled, morningShown: false,
                              quietTaste: page.caption)
        }
        let all = decks
        let partial = [partialFailure].compactMap { $0 }
        // Until the suggestions are read (the digest is read before them), the hero holds its place as a skeleton
        // rather than leading with a later deck for a moment.
        guard data.suggestionsLoaded else {
            let tiles = Self.tileKinds.filter { $0 != .suggested }.map { HomeDeck.inactive($0, caption: $0.loadingLine, loading: true) }
            return HomeLayout(lead: .deck(.placeholder(.suggested)), tiles: tiles, tilesTitle: "More to decide", quiet: [],
                              notices: partial, tasteCaption: nil, toolsEnabled: true, morningShown: false)
        }
        let settled = data.settledLead.flatMap { k in all.first { $0.kind == k && $0.state.opens } }
        switch settled.map(Ready.deck) ?? Self.firstReady(all) {
        case .deck(let lead):
            let rest = all.filter { $0.kind != lead.kind }
            // A tile opens, or is still finding its count (then it holds its place with its name showing).
            let heroPhotos = Set(lead.peek)
            let tiles = rest.filter { $0.state.opens || ($0.state.isLoading && $0.kind != .morning && $0.kind != .albums) }
                .map { d -> HomeDeck in var t = d; t.peek = t.peek.filter { !heroPhotos.contains($0) }; return t }
            let tileKinds = Set(tiles.map(\.kind))
            let quiet = rest.filter { d in !d.state.opens && !tileKinds.contains(d.kind) && d.kind != .morning }
            let morningShown = all.contains { $0.kind == .morning && ($0.state.opens || $0.state.isLoading) }
            return HomeLayout(lead: .deck(lead), tiles: tiles, tilesTitle: "More to decide", quiet: quiet,
                              notices: partial + [cleanupNotice(all)].compactMap { $0 },
                              tasteCaption: nil, toolsEnabled: true, morningShown: morningShown)
        case .checking:
            // A deck ahead of the first that opens is still counting: say what's being checked, offer the first deck
            // that's already ready, and settle the lead once the counts are in.
            let tiles = all.filter { $0.kind != .morning }.map { d -> HomeDeck in
                var t = d
                if !t.state.opens && !t.state.isLoading { t.inactive = true; t.peek = []; t.detail = d.kind.what }
                return t
            }
            return HomeLayout(lead: .state(Self.checking(all)), tiles: tiles, tilesTitle: "More to decide", quiet: [],
                              notices: partial, tasteCaption: nil, toolsEnabled: true, morningShown: false)
        case .none:
            // Nothing opens: the hero says why (couldn't check, not yet, all caught up), each deck is a quiet row with
            // its reason, and This or That, the one thing left to do, gets the room.
            let quiet = all.filter { $0.kind != .morning }
            return HomeLayout(lead: .state(nothingOpensStatus), tiles: [], tilesTitle: "", quiet: quiet,
                              notices: partial, tasteCaption: nil, toolsEnabled: true, morningShown: false,
                              tasteProminent: true)
        }
    }

    private enum Ready { case deck(HomeDeck), checking, none }

    /// The first deck that opens, unless a deck ahead of it is still counting (then: checking).
    private static func firstReady(_ decks: [HomeDeck]) -> Ready {
        for d in decks {
            if d.state.opens { return .deck(d) }
            if d.state.isLoading { return .checking }
        }
        return .none
    }

    /// A count check or a ranking is running: Try again isn't offered then.
    private var retryRunning: Bool { data.countsPending || data.suggestPending }

    /// The latest count check finished without a count (or the design preview says so).
    private var refreshFailed: Bool {
        #if DEBUG
        if Self.preview == "stale" { return true }
        #endif
        return data.refreshFailed
    }

    static let tileKinds: [HomeDeck.Kind] = [.suggested, .duplicates, .similar, .albums]

    /// The deck that would lead now: only once the suggestions are read and no deck ahead of it is still counting.
    private var candidateLead: HomeDeck.Kind? {
        guard pageStatus == nil, data.suggestionsLoaded, case .deck(let d) = Self.firstReady(decks) else { return nil }
        return d.kind
    }

    /// Favorites and This or That picks the keeper score learns from: each favorite once, each pick three times (the
    /// numbers of EsojiCore's Quality.teach, which the iPhone's meter shows: full say at 100).
    private var teachExamples: Int { state.stats.hearts + 3 * state.stats.pairs }

    /// The decks, in the order Home offers them; the first that opens is Up next.
    private var decks: [HomeDeck] {
        let all = [morningDeck, suggestedDeck, duplicatesDeck, similarDeck, albumsDeck]
        #if DEBUG
        switch Self.preview {
        case "caughtup":
            return all.map { var d = $0; d.state = .caughtUp(d.kind.caughtUpLine); d.peek = []; return d }
        case "loading":
            return all.map { var d = $0; if d.isCleanup { d.state = .loading(d.kind.loadingLine); d.peek = [] }; return d }
        case "unavailable":
            return all.map { var d = $0; if d.isCleanup { d.state = .unavailable(d.kind.unavailableLine); d.peek = [] }; return d }
        case "couldntcheck":
            return all.map { d in
                var d = d
                d.peek = []
                d.state = d.isCleanup ? .unavailable(d.kind.unavailableLine) : .caughtUp(d.kind.caughtUpLine)
                return d
            }
        case "checking":
            return all.map { d in
                var d = d
                d.peek = d.isCleanup ? [] : d.peek
                d.state = d.isCleanup ? .loading(d.kind.loadingLine) : (d.kind == .albums ? d.state : .caughtUp(d.kind.caughtUpLine))
                return d
            }
        case "similarfailed":
            return all.map { var d = $0; if d.kind == .similar { d.state = .unavailable(d.kind.unavailableLine); d.peek = [] }; return d }
        case "noart":
            return all.map { var d = $0; if d.isCleanup { d.peek = []; d.badge = nil }; return d }
        default: break
        }
        #endif
        return all
    }

    private var freshDigest: Digest? {
        state.digests.filter { !$0.isEmpty }.first { d in
            let days: Double = d.kind == "daily" ? 2 : 7
            return d.date > Date().addingTimeInterval(-days * 86_400)
        }
    }

    private var morningDeck: HomeDeck {
        var deck = HomeDeck(kind: .morning, state: .caughtUp(HomeDeck.Kind.morning.caughtUpLine))
        guard dailyOn || weeklyOn else { deck.state = .waiting("Off · turn it on in Settings"); return deck }
        guard let d = freshDigest else { return deck }
        deck.date = d.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
        deck.title = d.title
        deck.weekly = d.kind == "weekly"
        if !d.hearts.isEmpty, d.acted["hearts"] == nil {
            deck.state = .count(d.hearts.count, d.hearts.count == 1 ? "new photo worth a favorite" : "new photos worth a favorite")
            deck.peek = Array(d.hearts.prefix(5))
            deck.detail = "New since \(d.since.formatted(.dateTime.weekday(.wide)))"
        } else if d.opened == nil {
            let n = d.albums.count + d.memories.count + (d.duplicates.isEmpty ? 0 : 1)
            deck.state = .count(n, n == 1 ? "suggestion from last night" : "suggestions from last night")
            let firstSet: [String] = d.albums.first?.uuids ?? d.memories.first?.uuids ?? []
            deck.peek = Array(firstSet.prefix(5))
        }
        return deck
    }

    private var suggestedDeck: HomeDeck {
        var deck = HomeDeck(kind: .suggested, state: .loading(HomeDeck.Kind.suggested.loadingLine))
        guard data.suggestionsLoaded else { return deck }
        // The number only once it's the grid's own count for its current lens and basis; until then it opens without
        // one (never a number the grid contradicts). A library without keeper scores still opens: its suggestions go
        // by photo quality.
        // A count kept from an earlier ranking after a failed one is marked as the last count, as the cleanup tiles do;
        // a kept zero is never "caught up".
        let stale = data.suggestStale
        let hearts = state.basedOnTitle == nil
        if let n = data.suggestionCount(for: state), !(stale && n == 0) {
            deck.state = n == 0 ? .caughtUp(HomeDeck.Kind.suggested.caughtUpLine)
                : .count(n, n == 1 ? "photo worth a favorite" : "photos worth a favorite")
        } else if data.suggestPending {
            deck.state = hearts && data.suggestionCount > 0 ? .available("Photos worth a favorite") : .loading(HomeDeck.Kind.suggested.loadingLine)
        } else {
            deck.state = hearts && data.suggestionCount > 0 ? .available("Photos worth a favorite")
                : (data.suggestFailed || stale ? .unavailable("Couldn't rank suggestions just now") : .loading(HomeDeck.Kind.suggested.loadingLine))
        }
        deck.peek = Array(data.suggestions.prefix(5))
        if case .count = deck.state { deck.lastCount = stale }
        deck.detail = stale && data.suggestionCount(for: state) != nil
            ? (data.suggestPending ? "Last count" : "Couldn't refresh · last count") : "From the last six months"
        return deck
    }

    /// One unit per feature, as the sidebar counts it: Duplicates in copies that could go (its badge), Similar Shots in
    /// groups (its tab), Suggested Albums in album ideas (its badge).
    private var duplicatesDeck: HomeDeck {
        var deck = HomeDeck(kind: .duplicates, state: .loading(HomeDeck.Kind.duplicates.loadingLine))
        guard let counts = data.counts ?? (state.dupCounts["duplicate_extras"] == nil ? nil : state.dupCounts) else {
            // No count known: couldn't check, or checking again while a retry runs (Try again isn't offered then).
            if refreshFailed && !data.countsPending { deck.state = .unavailable(HomeDeck.Kind.duplicates.unavailableLine) }
            return deck
        }
        // A count from an earlier check, and this refresh couldn't make one: keep it, and say so.
        let stale = refreshFailed
        let n = counts["duplicate_extras"] ?? 0
        if n == 0 {
            // A cached zero after a failed check is never "caught up": checking again, or couldn't check.
            deck.state = !stale ? .caughtUp(HomeDeck.Kind.duplicates.caughtUpLine)
                : (data.countsPending ? .loading(HomeDeck.Kind.duplicates.loadingLine) : .unavailable(HomeDeck.Kind.duplicates.unavailableLine))
            return deck
        }
        deck.state = .count(n, n == 1 ? "copy could go" : "copies could go")
        deck.lastCount = stale
        deck.detail = stale ? (data.countsPending ? "Last count" : "Couldn't refresh · last count") : "Review before removing"
        if let first = data.duplicatePeek {
            deck.peek = Array(first.prefix(3))
            deck.badge = "\(first.count) copies"
        } else if !data.cleanupLoaded {
            deck.previewPending = true
        }
        return deck
    }

    private var similarDeck: HomeDeck {
        var deck = HomeDeck(kind: .similar, state: .loading(HomeDeck.Kind.similar.loadingLine))
        guard let counts = data.counts ?? (state.dupCounts["similar"] == nil ? nil : state.dupCounts) else {
            // No count known: couldn't check, or checking again while a retry runs (Try again isn't offered then).
            if refreshFailed && !data.countsPending { deck.state = .unavailable(HomeDeck.Kind.similar.unavailableLine) }
            return deck
        }
        // A count from an earlier check, and this refresh couldn't make one: keep it, and say so.
        let stale = refreshFailed
        let n = counts["similar"] ?? 0
        if n == 0 {
            // A cached zero after a failed check is never "caught up": checking again, or couldn't check.
            deck.state = !stale ? .caughtUp(HomeDeck.Kind.similar.caughtUpLine)
                : (data.countsPending ? .loading(HomeDeck.Kind.similar.loadingLine) : .unavailable(HomeDeck.Kind.similar.unavailableLine))
            return deck
        }
        deck.state = .count(n, n == 1 ? "group of near-identical shots" : "groups of near-identical shots")
        deck.lastCount = stale
        deck.detail = stale ? (data.countsPending ? "Last count" : "Couldn't refresh · last count") : "Start with any one"
        if let first = data.similarPeek {
            deck.peek = Array(first.prefix(2))
            deck.badge = "\(first.count) shots"
        } else if !data.similarLoaded {
            deck.previewPending = true
        }
        return deck
    }

    private var albumsDeck: HomeDeck {
        var deck = HomeDeck(kind: .albums, state: .caughtUp(HomeDeck.Kind.albums.caughtUpLine))
        let ideas = state.plans.filter { $0.kind == .album && $0.status == .proposed }
        guard let first = ideas.first else {
            if state.suggestingAlbums { deck.state = .loading(HomeDeck.Kind.albums.loadingLine) }
            return deck
        }
        deck.state = .count(ideas.count, ideas.count == 1 ? "album idea" : "album ideas")
        deck.peek = Array(first.items.prefix(3).map(\.uuid))
        let title = state.planTitle(first)
        deck.detail = ideas.count > 1 ? "Starting with “\(title)”" : "“\(title)”"
        return deck
    }

    // MARK: Status

    /// The whole page waits on something: Photos access, the index, setting up, nothing to look at, or indexing. The
    /// hero says what (and the one thing to do), the tiles say when they'll fill.
    private var pageStatus: PageStatus? {
        #if DEBUG
        if let s = Self.previewStatus { return s }
        #endif
        if !state.authorized {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if status == .notDetermined || status == .authorized { return Self.gettingReady("Opening your library on this Mac.") }
            return Self.noAccess
        }
        guard state.store != nil else {
            if let note = state.indexNote {
                return PageStatus(status: LeadStatus(icon: .problem, kicker: "Needs attention", title: "esoji's index didn't open",
                                                     line: note, action: .showLog, showsPhotos: false),
                                  caption: "Waiting on the index")
            }
            return Self.gettingReady("Opening esoji's index.")
        }
        let s = state.stats
        let early: Bool = switch state.phase {
        case .idle, .setup, .downloading, .reading, .extras, .embedding: true
        default: false
        }
        switch state.phase {
        case .failed(let m) where s.embedded == 0:
            return Self.stopped(m)
        case .downloading(let engine, let b, let x) where s.embedded == 0:
            return PageStatus(status: LeadStatus(icon: .download, kicker: "Setting up", title: "Setting up esoji",
                                                 line: SetupCard.detail(engine: engine, bytes: b, expected: x),
                                                 progress: x > 0 ? SetupCard.fraction(b, x) : 0, showsPhotos: false),
                              caption: "After setup")
        default: break
        }
        if s.assets == 0 {
            if early { return Self.gettingReady("Reading your Photos library.") }
            return Self.nothingToSee(title: "No photos yet",
                                     line: "Add photos to Photos on this Mac and esoji will have something to show you here.")
        }
        // Nothing esoji can look at (a library of screenshots only): a finished state, not "indexing" forever.
        if s.embeddable == 0, !early {
            return Self.nothingToSee(title: "Only screenshots",
                                     line: "esoji looks at photos and videos, not screenshots. Add a few photos and they'll show up here.")
        }
        if s.embedded == 0, !early {
            return Self.stopped("Indexing finished without understanding any photos. Try again starts it over; the log says what happened.")
        }
        if s.embedded == 0 || (IndexingBanner.showing(state) && IndexingBanner.fraction(state) < 0.02) {
            let (done, total) = IndexingBanner.understood(state)
            var line = "\(done.formatted()) of \(total.formatted()) photos"
            if let d = state.indexedBackTo { line += " · searchable back to \(d.formatted(.dateTime.month(.wide).year()))" }
            return Self.indexing(progress: IndexingBanner.fraction(state), line: line)
        }
        return nil
    }

    /// Indexing stopped partway: the decks still work, so a slim line above the hero keeps Try again in reach.
    private var partialFailure: LeadStatus? {
        #if DEBUG
        if Self.preview == "partial" {
            return LeadStatus(icon: .problem, kicker: "", title: "Indexing stopped partway",
                              line: "The search worker quit unexpectedly.", action: .reindex)
        }
        #endif
        guard case .failed(let m) = state.phase, state.stats.embedded > 0 else { return nil }
        return LeadStatus(icon: .problem, kicker: "", title: "Indexing stopped partway", line: m, action: .reindex)
    }

    private static let noAccess = PageStatus(
        status: LeadStatus(icon: .lock, kicker: "Photos access", title: "Allow access to Photos",
                           line: "Choose Full Access so esoji can look at your whole library, here on this Mac. It changes a photo only when you click to.",
                           action: .privacy, showsPhotos: false),
        caption: "After you allow access", toolsEnabled: false)

    private static func gettingReady(_ line: String) -> PageStatus {
        PageStatus(status: LeadStatus(icon: .progress, kicker: "Starting", title: "Getting ready", line: line, showsPhotos: false),
                   caption: "Getting ready…")
    }

    private static func stopped(_ reason: String) -> PageStatus {
        PageStatus(status: LeadStatus(icon: .problem, kicker: "Needs attention", title: "Indexing stopped", line: reason, action: .reindex),
                   caption: "Waiting on the index")
    }

    private static func nothingToSee(title: String, line: String) -> PageStatus {
        PageStatus(status: LeadStatus(icon: .photo, kicker: "Your library", title: title, line: line, showsPhotos: false),
                   caption: "Once there are photos")
    }

    private static func indexing(progress: Double, line: String) -> PageStatus {
        PageStatus(status: LeadStatus(icon: .indexing, kicker: "Indexing", title: "Getting to know your photos",
                                      line: "Newest first, on this Mac. Suggestions, copies and search fill in as it goes; you can use esoji meanwhile.",
                                      progress: progress, progressLine: line),
                   caption: "After indexing")
    }

    /// Some decks are still counting and none ahead of them opens yet: name what's being checked, and offer the first
    /// deck that's already ready.
    private static func checking(_ decks: [HomeDeck]) -> LeadStatus {
        let pending = decks.filter(\.state.isLoading).map { $0.kind.checkingNoun }
        let what = pending.count <= 1 ? (pending.first ?? "your library")
            : pending.dropLast().joined(separator: ", ") + " and " + pending.last!
        let ready = decks.first { $0.state.opens }
        return LeadStatus(icon: .progress, kicker: "Checking", title: "Checking your library",
                          line: "Looking for \(what). " + (ready == nil ? "The first check after launch takes a moment." : "Meanwhile, \(ready!.title) is ready."),
                          action: ready.map { .open($0.kind) })
    }

    /// The decks whose check failed, by name.
    private static func failed(_ decks: [HomeDeck]) -> [HomeDeck] {
        decks.filter { if case .unavailable = $0.state { true } else { false } }
    }

    private static func couldntCheckTitle(_ failed: [HomeDeck]) -> String {
        failed.count == 1 ? "Couldn't check \(failed[0].title)" : "Couldn't check your library"
    }

    /// A deck leads, but a check failed: one slim line with Try again, so the failure isn't silent.
    private func cleanupNotice(_ all: [HomeDeck]) -> LeadStatus? {
        let failed = Self.failed(all)
        if failed.isEmpty, refreshFailed, all.contains(where: { $0.isCleanup && $0.state.opens }) {
            if data.countsPending {
                return LeadStatus(icon: .problem, kicker: "", title: "Checking Duplicates and Similar Shots again",
                                  line: "Showing the last counts until it answers.")
            }
            return LeadStatus(icon: .problem, kicker: "", title: "Couldn't refresh Duplicates and Similar Shots",
                              line: "Showing the last counts. esoji's search worker didn't answer; nothing in your library changed.",
                              action: .retryCleanup)
        }
        guard !failed.isEmpty else { return nil }
        // A check is running (counts or ranking): no second Try again, which would cancel it.
        if retryRunning {
            return LeadStatus(icon: .problem, kicker: "", title: "Checking your library again",
                              line: "Showing what's known until it answers.")
        }
        return LeadStatus(icon: .problem, kicker: "", title: Self.couldntCheckTitle(failed),
                          line: "esoji's search worker didn't answer. Nothing in your library changed.", action: .retryCleanup)
    }

    /// No deck opens. "Couldn't check" first (never shown as caught up), then a deck waiting on something, then caught up.
    private var nothingOpensStatus: LeadStatus {
        let all = decks
        let failed = Self.failed(all)
        if !failed.isEmpty, retryRunning { return Self.checking(all) }
        if !failed.isEmpty {
            let what = failed.count == 1 ? failed[0].title : "Duplicates and Similar Shots"
            return LeadStatus(icon: .problem, kicker: "Needs attention", title: Self.couldntCheckTitle(failed),
                              line: "esoji's search worker didn't answer, so \(what) can't be counted yet. Nothing in your library changed.",
                              action: .retryCleanup)
        }
        if let w = all.first(where: { if case .waiting = $0.state, $0.kind != .morning { true } else { false } }) {
            return LeadStatus(icon: .wait, kicker: "Not yet", title: "Nothing to decide yet",
                              line: "\(w.title): \(w.state.line.lowercasedFirst).")
        }
        if canPlayTaste != true {
            return LeadStatus(icon: .done, kicker: "Up to date", title: "All caught up",
                              line: "Nothing is waiting on a decision. New photos show up here once esoji has looked at them.",
                              action: .favorites)
        }
        return LeadStatus(icon: .done, kicker: "Up to date", title: "All caught up",
                          line: "Nothing is waiting on a decision. Meanwhile, a few rounds of This or That teach esoji your eye.",
                          action: .playTaste)
    }

    private func perform(_ action: LeadStatus.Action) {
        switch action {
        case .privacy:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
        case .reindex: state.reindex()
        case .showLog: NSWorkspace.shared.activateFileViewerSelecting([AppLog.url])
        case .retryCleanup: data.refresh(state, force: true)
        case .favorites: state.select(.favorites)
        case .playTaste: state.startThisOrThat()
        case .open(let kind): open(kind)
        }
    }

    /// Photos access is off (or the design preview says so): the header leaves out Search and the assistant.
    static func accessOff(_ state: AppState) -> Bool {
        #if DEBUG
        if preview == "noaccess" { return true }
        #endif
        return !state.authorized
    }

    #if DEBUG
    /// Design review only, compiled out of Release: `-HomePreview` holds Home in one state so each can be checked in
    /// both appearances without revoking access or re-indexing: noaccess, indexing, setup, error, empty, screenshots
    /// (the hero and the header together), and caughtup, couldntcheck, loading, unavailable, noart (the real page with
    /// the decks in that state). Nothing is written anywhere.
    fileprivate static var preview: String? { UserDefaults.standard.string(forKey: "HomePreview") }

    private static var previewStatus: PageStatus? {
        switch preview {
        case "noaccess": noAccess
        case "indexing": indexing(progress: 0.31, line: "12,040 of 38,871 photos · searchable back to March 2025")
        case "setup": PageStatus(status: LeadStatus(icon: .download, kicker: "Setting up", title: "Setting up esoji",
                                                     line: "Downloading the image model, one time: 1.2 GB of about 2.9 GB.",
                                                     progress: 0.42, showsPhotos: false), caption: "After setup")
        case "error": stopped("The search worker quit unexpectedly. Try again picks up where it left off.")
        case "empty": nothingToSee(title: "No photos yet", line: "Add photos to Photos on this Mac and esoji will have something to show you here.")
        case "screenshots": nothingToSee(title: "Only screenshots",
                                         line: "esoji looks at photos and videos, not screenshots. Add a few photos and they'll show up here.")
        default: nil
        }
    }

    private static var startAtBottom: Bool { UserDefaults.standard.bool(forKey: "HomeScrollBottom") }
    #else
    private static let startAtBottom = false
    #endif

    // MARK: Navigation (Home only opens existing screens)

    private func open(_ kind: HomeDeck.Kind) {
        switch kind {
        case .morning: state.select(.digests)
        case .suggested: state.select(.best)
        case .duplicates, .similar:
            state.dupFilter = nil
            state.dupKind = kind == .duplicates ? "duplicates" : "similar"
            state.dupGroups = []
            state.select(.duplicates)
        case .albums:
            state.albumFilter = "review"
            state.select(.albums)
        }
    }

    /// The header's subtitle on Home: indexing's progress while it runs, else the library in two numbers.
    static func subtitle(_ state: AppState) -> String {
        #if DEBUG
        switch preview {
        case "noaccess", "setup", "error", "empty", "screenshots": return ""
        case "indexing": return "Understanding your photos · 12,040 of 38,871"
        default: break
        }
        #endif
        guard state.authorized, state.stats.assets > 0 else { return "" }
        if IndexingBanner.showing(state) {
            let (done, total) = IndexingBanner.understood(state)
            return "Understanding your photos · \(done.formatted()) of \(total.formatted())"
        }
        let s = state.stats
        return "\(s.assets.formatted()) photos and videos · \(s.hearts.formatted()) favorites"
    }
}

enum HomeFocus: Hashable { case hero }

// MARK: - Data

/// What Home shows that AppState doesn't keep, all reads: the suggestions' count and first photos (the stored scores,
/// the query Suggested Favorites falls back to), favorites for the state heroes, and the counts and a first group of
/// copies and of similar shots (the Duplicates screen's own requests, one per kind, so Similar Shots has its own
/// preview from a cold launch). Preview groups are made only of ordinary photos. Read when Home appears (at most every
/// 30 s) and when the ranking changes; a failed request keeps the last good counts.
@MainActor @Observable
final class HomeData {
    static let shared = HomeData()
    private(set) var suggestions: [String] = []
    private(set) var suggestionCount = 0
    private(set) var suggestionsLoaded = false
    private(set) var recent: [String] = []
    private(set) var duplicatePeek: [String]?
    private(set) var similarPeek: [String]?
    /// Every similar group of ordinary photos, best first (the tile shows the first; This or That another).
    private(set) var similarGroups: [[String]] = []
    /// The deck that led when Home first settled this launch: it keeps the hero while it has something waiting, so a
    /// digest arriving later doesn't swap the hero under the pointer (kept here, so leaving Home doesn't reset it).
    var settledLead: HomeDeck.Kind?
    private(set) var counts: [String: Int]?
    private(set) var cleanupLoaded = false
    private(set) var similarLoaded = false
    /// The latest refresh's count checks: still running, or finished without any count (both requests failed). The
    /// cached counts stay on screen either way; these say whether they're current.
    private(set) var countsPending = false
    private(set) var refreshFailed = false
    /// The Suggested Favorites grid's own count (its ranking request, as the grid makes it); nil until it answers.
    private(set) var liveSuggestionCount: Int?
    @ObservationIgnored private var suggestionKey: String?
    /// The latest ranking request failed and no result for the current choice is known.
    private(set) var suggestFailed = false
    /// The latest ranking request failed but an earlier result for the same choice is on screen: its last count.
    private(set) var suggestStale = false
    /// A ranking request is running.
    private(set) var suggestPending = false
    /// This or That has an unreviewed pair left (nil until Home's refresh has looked).
    private(set) var canPlayTaste: Bool?
    @ObservationIgnored private var suggestTask: Task<Void, Never>?
    @ObservationIgnored private var loadedAt: Date?
    @ObservationIgnored private var task: Task<Void, Never>?

    func refresh(_ state: AppState, force: Bool = false) {
        guard state.authorized, let store = state.store else { return }
        if !force, let t = loadedAt, Date().timeIntervalSince(t) < 30 {
            // Within the 30 s, only the Favorites count is redone, and only if the grid's lens or basis changed.
            if suggestionKey != Self.suggestionKey(state) { refreshSuggestions(state, store) }
            return
        }
        loadedAt = Date()
        task?.cancel()
        // A local read, first: a slow worker can't leave a stale Play on screen.
        recheckPairs(store)
        // A previous failure stays marked until a check succeeds: cached counts stay "last count" during a retry.
        countsPending = true
        refreshSuggestions(state, store)
        task = Task {
            await Task.yield()          // the page draws first
            // The state heroes: favorites first (Photos says which before esoji has looked at anything), else newest.
            let favorites = store.assets(.favorites, limit: 40).map(\.uuid)
            let ordinary = store.ordinaryPhotos(favorites)
            let picks = favorites.filter(ordinary.contains)
            recent = picks.count >= 3 ? Array(picks.prefix(12)) : store.assets(.all, limit: 24).filter { !$0.isVideo }.prefix(12).map(\.uuid)

            let all = store.suggestedHearts()
            suggestionCount = all.count
            // The stored scores fill the tile only until the worker's ranking for the current choice has answered.
            if suggestionKey != Self.suggestionKey(state) { suggestions = state.basedOnTitle == nil ? all.prefix(12).map(\.uuid) : [] }
            suggestionsLoaded = true

            // Each request returns both kinds' counts: the refresh is current once either answers with them.
            var fresh = false
            let d = await state.search.duplicates("find", ["kind": "duplicates", "limit": 40])
            guard !Task.isCancelled else { return }
            // A failed request keeps what's on screen: counts and photos change only when a request answers.
            if let c = d["counts"] as? [String: Int] {
                // countsPending stays set until Similar Shots answers too: until then a retry is still running, and
                // Try again (which would cancel it) isn't offered.
                counts = c; fresh = true; refreshFailed = false
                duplicatePeek = Self.ordinaryGroups(d, store).first
            }
            cleanupLoaded = true

            let s = await state.search.duplicates("find", ["kind": "similar", "limit": 40])
            guard !Task.isCancelled else { return }
            if let c = s["counts"] as? [String: Int] {
                counts = c; fresh = true; refreshFailed = false
                let similar = Self.ordinaryGroups(s, store)
                similarPeek = similar.first
                similarGroups = similar
            }
            similarLoaded = true
            countsPending = false
            refreshFailed = !fresh
        }
    }

    /// The Suggested Favorites count, made exactly as its grid makes it (AppState.runSuggest): the worker's ranking for
    /// the current lens, or the chosen set or album, falling back to the stored scores when the worker can't answer.
    /// So the number on Home is the number the grid shows when it opens.
    /// The count is kept (no blink on revisit) and shown only while its lens, prompt and basis are the grid's current
    /// ones. A worker that can't answer keeps a count made for the same choice.
    private func refreshSuggestions(_ state: AppState, _ store: IndexStore) {
        suggestTask?.cancel()
        let key = Self.suggestionKey(state)
        // A new ranking clears "couldn't rank"; while it runs, a kept count reads as the last count.
        suggestFailed = false
        suggestPending = true
        suggestTask = Task {
            defer { if !Task.isCancelled { suggestPending = false } }
            let basis = state.basedOnTitle == nil ? "hearts" : "set"
            let prompt = state.lensPrompt.trimmingCharacters(in: .whitespaces)
            let r = basis == "hearts" ? await state.search.suggest(lens: state.lens, prompt: prompt.isEmpty ? nil : prompt)
                                      : await state.suggestBasedOn()
            guard !Task.isCancelled else { return }
            // A failure is never a count (and never zero): a result made earlier for the same choice stays, photos and
            // count together; without one, the tile opens without a number.
            if r.error != nil {
                if suggestionKey == key, liveSuggestionCount != nil {
                    suggestStale = true
                } else {
                    // Nothing known for this choice: no number, and no photos from another choice (stored-score photos
                    // only stand in for a favorites basis, as the grid's own fallback does).
                    liveSuggestionCount = nil; suggestionKey = nil; suggestFailed = true; suggestStale = false
                    suggestions = basis == "hearts" ? store.suggestedHearts().prefix(12).map(\.uuid) : []
                }
                return
            }
            let ids = store.assets(uuids: r.uuids).map(\.uuid)
            liveSuggestionCount = ids.count
            suggestionKey = key
            suggestFailed = false
            suggestStale = false
            suggestions = Array(ids.prefix(12))
        }
    }

    /// Whether This or That still has an unreviewed pair (after a round of the game, too).
    func recheckPairs(_ store: IndexStore) { canPlayTaste = store.hasPairCandidates() }

    /// What the grid's ranking depends on: the lens, the words, and what it's based on.
    static func suggestionKey(_ state: AppState) -> String {
        "\(state.basedOnTitle == nil ? "hearts" : state.like.basedOn)|\(state.lens)|\(state.lensPrompt.trimmingCharacters(in: .whitespaces))"
    }

    /// The grid's count for its current lens and basis, or nil (then Home shows no number).
    func suggestionCount(for state: AppState) -> Int? {
        suggestionKey == Self.suggestionKey(state) ? liveSuggestionCount : nil
    }

    /// The groups made only of ordinary photos (no screenshot, scan or document), best-looking first: by the highest
    /// taste score in each, so a new person's first look at a cleanup deck is a real moment of theirs.
    private static func ordinaryGroups(_ r: [String: Any], _ store: IndexStore) -> [[String]] {
        let groups = ((r["groups"] as? [[String: Any]]) ?? []).compactMap { $0["uuids"] as? [String] }
        let ordinary = store.ordinaryPhotos(groups.flatMap { $0 })
        let clean = groups.filter { $0.count >= 2 && $0.allSatisfy(ordinary.contains) }
        var taste: [String: Double] = [:]
        for a in store.assets(uuids: clean.flatMap { $0 }) { taste[a.uuid] = a.tastePct ?? 0 }
        func best(_ g: [String]) -> Double { g.map { taste[$0] ?? 0 }.max() ?? 0 }
        return clean.sorted { best($0) > best($1) }
    }

    /// Two near-identical shots for This or That's card, none of them already on the page: a similar group other than
    /// the tile's, else two suggestions not on screen.
    func tastePair(excluding shown: Set<String>) -> [String] {
        for g in similarGroups.dropFirst() where g.count >= 2 && shown.isDisjoint(with: g.prefix(2)) { return Array(g.prefix(2)) }
        let free = suggestions.filter { !shown.contains($0) }
        return free.count >= 2 ? Array(free.suffix(2)) : []
    }
}

// MARK: - Model

/// A deck's state on Home (the iPhone's HomeState), plus unavailable: the request failed and no count is known.
enum DeckState: Equatable {
    /// available: it opens, but its number isn't known yet (Suggested Favorites before its grid's own count).
    case loading(String), waiting(String), count(Int, String), available(String), caughtUp(String), unavailable(String)

    var opens: Bool {
        switch self {
        case .count, .available: true
        default: false
        }
    }
    var isLoading: Bool { if case .loading = self { true } else { false } }
    var line: String {
        switch self {
        case .loading(let s), .waiting(let s), .caughtUp(let s), .unavailable(let s), .available(let s): s
        case .count(let n, let s): "\(n.formatted()) \(s)"
        }
    }
}

struct HomeDeck: Identifiable {
    enum Kind: String { case morning, suggested, duplicates, similar, albums }
    let kind: Kind
    var state: DeckState
    var title: String
    var peek: [String] = []
    var detail: String?
    /// The count on screen is from an earlier check that a refresh couldn't redo. Every layout says so, including the
    /// compact ones that drop `detail`.
    var lastCount = false
    var date: String?
    var badge: String?
    var weekly = false
    /// The count is known and the first group's photos are on their way: the art holds its place.
    var previewPending = false
    var placeholder = false
    /// A tile in a state page (indexing, no access, caught up…): its shape as empty frames, its line saying when.
    var inactive = false
    var pulsing = false

    init(kind: Kind, state: DeckState) {
        self.kind = kind
        self.state = state
        self.title = kind.title
    }

    var id: Kind { kind }
    var isCleanup: Bool { kind == .duplicates || kind == .similar }

    /// The hero's skeleton while its deck is still deciding: its usual size, typical text.
    static func placeholder(_ kind: Kind) -> HomeDeck {
        var d = HomeDeck(kind: kind, state: .count(40, "photos worth a favorite"))
        d.detail = "From the last six months"
        d.placeholder = true
        return d
    }

    /// A tile at its final size that can't open yet.
    static func inactive(_ kind: Kind, caption: String, loading: Bool) -> HomeDeck {
        var d = HomeDeck(kind: kind, state: loading ? .loading(caption) : .waiting(caption))
        d.detail = kind.what
        d.inactive = true
        d.pulsing = loading
        return d
    }

    var symbol: String { kind.symbol }

    var blurb: String {
        switch kind {
        case .morning: weekly ? "This week's best photos, picked while you weren't looking." : "Last night esoji looked at your new photos and picked the ones worth keeping close."
        case .suggested: "Photos esoji thinks you'll want to keep close. Favorite the ones you love; the rest stay as they are."
        case .duplicates: "Exact copies of the same photo. Keep one of each; nothing goes until you confirm."
        case .similar: "Near-identical shots of one moment. Keep the best; nothing goes until you confirm."
        case .albums: "Trips and moments esoji found in your library, ready to become albums in Photos."
        }
    }

    /// The invitation on the hero's capsule: the work, not the size of the pile.
    var action: String {
        switch kind {
        case .morning: weekly ? "See this week's picks" : "See this morning's picks"
        case .suggested: "Start reviewing"
        case .duplicates: "Review copies"
        case .similar: "Compare shots"
        case .albums: "Look at album ideas"
        }
    }
}

extension HomeDeck.Kind {
    var title: String {
        switch self {
        case .morning: "Morning esoji"
        case .suggested: "Suggested Favorites"
        case .duplicates: "Duplicates"
        case .similar: "Similar Shots"
        case .albums: "Suggested Albums"
        }
    }

    var symbol: String {
        switch self {
        case .morning: "sun.horizon"
        case .suggested: "heart"
        case .duplicates: "square.on.square"
        case .similar: "square.on.square.dashed"
        case .albums: "rectangle.stack.badge.plus"
        }
    }

    /// The action that opens the deck, when another state leads ("Checking your library", with this deck ready).
    var openTitle: String {
        switch self {
        case .morning: "See this morning's picks"
        case .suggested: "Review suggested favorites"
        case .duplicates: "Review copies"
        case .similar: "Compare shots"
        case .albums: "Look at album ideas"
        }
    }

    /// What's being checked, for "Looking for …".
    var checkingNoun: String {
        switch self {
        case .morning: "this morning's picks"
        case .suggested: "photos worth a favorite"
        case .duplicates: "copies"
        case .similar: "similar shots"
        case .albums: "album ideas"
        }
    }

    /// The mini card's unit.
    var shortUnit: String {
        switch self {
        case .morning: "picks"
        case .suggested: "photos"
        case .duplicates: "copies"
        case .similar: "groups"
        case .albums: "ideas"
        }
    }

    /// What the deck is, in a few words: the tile's second line while it can't open yet.
    var what: String {
        switch self {
        case .morning: "The best of your new photos"
        case .suggested: "Photos worth keeping close"
        case .duplicates: "Copies of the same photo"
        case .similar: "Near-identical shots of a moment"
        case .albums: "Trips and moments as albums"
        }
    }

    var loadingLine: String {
        switch self {
        case .morning: "Reading this morning's picks…"
        case .suggested: "Finding your best photos…"
        case .duplicates: "Looking for copies…"
        case .similar: "Looking for similar shots…"
        case .albums: "Thinking of albums…"
        }
    }

    var caughtUpLine: String {
        switch self {
        case .morning: "Nothing new since the last one"
        case .suggested: "No suggestions waiting"
        case .duplicates: "No copies waiting"
        case .similar: "No similar shots waiting"
        case .albums: "No album ideas waiting"
        }
    }

    var unavailableLine: String {
        switch self {
        case .duplicates: "Couldn't check for copies just now"
        case .similar: "Couldn't check for similar shots just now"
        default: "Not available just now"
        }
    }
}

struct LeadStatus: Equatable {
    enum Icon { case progress, indexing, wait, done, lock, photo, problem, download }
    enum Action: Equatable { case privacy, reindex, showLog, retryCleanup, favorites, playTaste, open(HomeDeck.Kind) }
    let icon: Icon
    let kicker: String
    let title: String
    let line: String
    var action: Action?
    var progress: Double?
    var progressLine: String?
    /// The hero shows the person's favorites from the index (when there are any).
    var showsPhotos = true

    var symbol: String {
        switch icon {
        case .progress, .indexing: "sparkle.magnifyingglass"
        case .wait: "hourglass"
        case .done: "checkmark.circle"
        case .lock: "lock"
        case .photo: "photo.on.rectangle"
        case .problem: "exclamationmark.triangle"
        case .download: "arrow.down.circle"
        }
    }

    var actionTitle: String? {
        switch action {
        case .privacy: "Open Photos Settings"
        case .reindex: "Try again"
        case .showLog: "Show details"
        case .retryCleanup: "Try again"
        case .favorites: "See your favorites"
        case .playTaste: "Play This or That"
        case .open(let kind): kind.openTitle
        case nil: nil
        }
    }
}

/// A whole-page state: the hero's status, the tiles' line, and whether the tools can open.
struct PageStatus {
    let status: LeadStatus
    let caption: String
    var toolsEnabled = true
}

struct HomeLayout {
    enum Lead { case deck(HomeDeck), state(LeadStatus) }
    let lead: Lead
    let tiles: [HomeDeck]
    let tilesTitle: String
    let quiet: [HomeDeck]
    let notices: [LeadStatus]
    /// This or That can't be played: its line says why (the card gives way to a quiet row).
    var tasteCaption: String?
    let toolsEnabled: Bool
    let morningShown: Bool
    /// This or That is the one thing left to do (nothing opens): it gets more of the row.
    var tasteProminent = false
    /// This or That as a quiet row in a state page, with this line.
    var quietTaste: String?

    var leadKey: String {
        switch lead {
        case .deck(let d): "\(d.kind)\(d.placeholder ? "-placeholder" : "")"
        case .state(let s): "state-\(s.title)"
        }
    }

    /// The photos the hero and the tiles show (This or That and a state hero's favorites stay clear of them).
    var shownPhotos: Set<String> {
        var ids = Set(tiles.flatMap(\.peek))
        if case .deck(let d) = lead { ids.formUnion(d.peek) }
        return ids
    }
}

// MARK: - Tokens

extension Color {
    /// The coral of the app icon's sun: Home's one accent (the action capsule, the "or" disc, the meters).
    static let homeAccent = home(0xC8341F, 0xF0603E, 0xA32A17, 0xFF8466)
    /// Text and symbols on the accent.
    static let homeAccentInk = home(0xFFFFFF, 0x1A0B06, 0xFFFFFF, 0x000000)
    /// The page: warm paper (light), warm near-black (dark).
    static let homePaper = home(0xF5F1EA, 0x0D0C0B, 0xF5F1EA, 0x000000)
    /// Every container on Home.
    static let homeCard = home(0xFFFDFA, 0x1D1B19, 0xFFFFFF, 0x262321)
    /// Secondary text, at least 4.5:1 on paper and card in both appearances.
    static let homeInk2 = home(0x6A645E, 0xA9A39D, 0x47423D, 0xCFC9C3)

    /// The iPhone's asset-catalog values (iPhone/Esoji/Assets.xcassets/Home*.colorset): light, dark, and their
    /// Increase Contrast variants.
    private static func home(_ light: UInt32, _ dark: UInt32, _ lightHigh: UInt32, _ darkHigh: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            let hex: UInt32 = switch match {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: lightHigh
            case .accessibilityHighContrastDarkAqua: darkHigh
            default: light
            }
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension View {
    /// Home's one container: the card surface, continuous corners, a hairline edge.
    fileprivate func homeContainer(radius: CGFloat = 22) -> some View {
        background(Color.homeCard)
            .clipShape(.rect(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .contentShape(.rect(cornerRadius: radius, style: .continuous))
    }

    /// A card that opens something: a plain Button, so Tab reaches it once (with keyboard navigation on), Space activates
    /// it, and the system's focus ring follows the card's rounded shape.
    fileprivate func homeCardButton(radius: CGFloat) -> some View {
        buttonStyle(CardButtonStyle(radius: radius))
    }
}

// MARK: - Interaction

private struct HoveringKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// The card under the pointer (or with keyboard focus): its photos lean in and its arrow moves.
    fileprivate var homeHovering: Bool {
        get { self[HoveringKey.self] }
        set { self[HoveringKey.self] = newValue }
    }
}

/// A card that opens something: it lifts under the pointer, gives a little when pressed, and shows the link pointer.
private struct CardButtonStyle: ButtonStyle {
    var radius: CGFloat = 22

    func makeBody(configuration: Configuration) -> some View {
        CardBody(configuration: configuration, radius: radius)
    }

    private struct CardBody: View {
        let configuration: Configuration
        let radius: CGFloat
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .environment(\.homeHovering, hovering && enabled)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .shadow(color: .black.opacity(hovering && enabled ? 0.12 : 0), radius: 22, y: 10)
                .onHover { hovering = $0 }
                .pointerStyle(enabled ? .link : nil)
                .animation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.22), value: hovering)
                .animation(.spring(duration: 0.22, bounce: 0.3), value: configuration.isPressed)
        }
    }
}

// MARK: - Hero

/// Hero geometry shared by every hero: photos and panel side by side from 560 pt, else stacked with the photos capped
/// low enough that the tiles' titles are in the first view of a small window. A single photo gets a shorter hero.
private struct HeroMetrics {
    let width: CGFloat
    let pageWidth: CGFloat
    var photoCount = 3
    /// A state hero: a wider text panel (its headline is the content), shorter when it has no photos to show.
    var state = false
    var sideBySide: Bool { width >= 560 }
    var height: CGFloat {
        let h = min(460, max(300, pageWidth * 0.34))
        if state && photoCount == 0 { return min(h, 320) }
        return photoCount == 1 ? min(h, 360) : h
    }
    var panelWidth: CGFloat {
        if state && photoCount == 0 { return width - min(280, width * 0.3) }
        if state { return min(460, max(360, width * 0.44)) }
        return min(photoCount == 1 ? 480 : 420, max(300, width * (photoCount == 1 ? 0.44 : 0.36)))
    }
    /// A short hero has no room for the blurb: the name, the count, the detail and the action.
    var roomy: Bool { !sideBySide || height >= 420 }
    /// A narrow page (an open assistant on a small window): the tightest hero, so the deck names fit below it.
    var tight: Bool { !sideBySide && width < 460 }
    var stackedArt: CGFloat {
        if state && photoCount == 0 { return tight ? 88 : 120 }
        return tight ? 110 : min(160, width * 0.4)
    }
}

/// The first deck with something waiting: its photos large, then on a solid panel its name, what it is, and the action.
private struct UpNextHero: View {
    let deck: HomeDeck
    let width: CGFloat
    let pageWidth: CGFloat
    var focus: FocusState<HomeFocus?>.Binding
    let open: () -> Void

    private var m: HeroMetrics {
        HeroMetrics(width: width, pageWidth: pageWidth,
                    photoCount: deck.isCleanup || deck.placeholder ? 3 : max(1, min(3, deck.peek.count)))
    }

    var body: some View {
        Button(action: open) { card }
            .homeCardButton(radius: 28)
            .focused(focus, equals: .hero)
            .disabled(deck.placeholder)
            .skeleton(deck.placeholder)
            .accessibilityLabel("Up next: \(deck.title). \(deck.action)")
            .accessibilityValue([deck.state.line, deck.detail].compactMap { $0 }.joined(separator: ", "))
    }

    private var card: some View {
        HeroFrame(m: m) { art } panel: { panel }
    }

    @ViewBuilder private var art: some View {
        if deck.placeholder {
            ContactSheet(ids: HomePhoto.placeholders("hero", 3))
        } else if deck.isCleanup {
            if deck.peek.count >= 2 {
                CompareSheet(ids: Array(deck.peek.prefix(2)), badge: deck.badge)
            } else {
                DeckSketch(kind: deck.kind)
            }
        } else if deck.peek.isEmpty {
            DeckSketch(kind: deck.kind)
        } else {
            ContactSheet(ids: Array(deck.peek.prefix(m.sideBySide && width - m.panelWidth > 640 ? 5 : 3)))
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Kicker(symbol: deck.symbol, text: "Up next", date: m.tight ? nil : deck.date)
            if m.sideBySide { Spacer(minLength: 14) }
            Text(deck.title)
                .font(.system(size: m.tight ? 26 : (m.roomy && m.sideBySide ? 38 : 31), weight: .semibold, design: .serif))
                .foregroundStyle(.primary)
                .padding(.top, m.sideBySide ? 0 : 8)
            if case .count(let n, let line) = deck.state {
                Text("\(Text(n.formatted()).foregroundStyle(.primary).fontWeight(.semibold)) \(line)")
                    .font(m.tight ? .callout : .title3)
                    .foregroundStyle(Color.homeInk2)
                    .monospacedDigit()
                    .padding(.top, 6)
            } else if case .available(let line) = deck.state {
                Text(line).font(m.tight ? .callout : .title3).foregroundStyle(Color.homeInk2).padding(.top, 6)
            }
            if m.roomy && !m.tight {
                Text(deck.blurb)
                    .font(.body)
                    .foregroundStyle(Color.homeInk2)
                    .lineSpacing(2)
                    .padding(.top, 10)
            }
            if let detail = deck.detail, !m.tight || deck.lastCount {
                Text(detail).font(.callout.weight(.semibold)).foregroundStyle(.primary).padding(.top, m.roomy ? 10 : 6)
            }
            ActionCapsule(text: deck.action).padding(.top, m.tight ? 12 : (m.roomy ? 22 : 16))
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(m.tight ? 18 : (m.roomy ? 30 : 24))
        .frame(maxWidth: .infinity, maxHeight: m.sideBySide ? .infinity : nil, alignment: .leading)
    }
}

/// A state in the hero's place and shape: photos already in the index (or the hero's frames with the state's symbol on
/// a disc, as the tiles have), and on a wider panel what's happening in at most two lines, its progress, and the one
/// coral action when there is one. Without photos the hero is shorter.
private struct StateHero: View {
    let status: LeadStatus
    let photos: [String]
    let width: CGFloat
    let pageWidth: CGFloat
    var focus: FocusState<HomeFocus?>.Binding
    let act: (LeadStatus.Action) -> Void

    private var m: HeroMetrics {
        HeroMetrics(width: width, pageWidth: pageWidth, photoCount: min(3, photos.count), state: true)
    }
    private var loading: Bool { status.icon == .progress && status.progress == nil }

    var body: some View {
        if let action = status.action {
            Button { act(action) } label: { card }
                .homeCardButton(radius: 28)
                .focused(focus, equals: .hero)
                .accessibilityLabel(status.actionTitle ?? status.title)
                .accessibilityValue("\(status.title). \(status.line)")
        } else {
            card.accessibilityElement(children: .combine)
        }
    }

    private var card: some View {
        HeroFrame(m: m) { art } panel: { panel }
    }

    @ViewBuilder private var art: some View {
        if !photos.isEmpty {
            // As many as there are, up to three: one photo fills the frame, two sit side by side.
            ContactSheet(ids: Array(photos.prefix(3)))
                .saturation(status.icon == .indexing ? 0.6 : 1)
                .overlay(alignment: .bottomLeading) {
                    if status.icon == .indexing { Badge(text: "From your library").padding(14) }
                }
        } else {
            // No photos to show: one calm panel with the state's symbol, kept narrow so the words and action lead.
            ZStack {
                Rectangle().fill(Color.primary.opacity(0.05)).pulse(loading)
                Group {
                    if loading {
                        ProgressView().controlSize(.regular)
                    } else {
                        Image(systemName: status.symbol)
                            .font(.system(size: m.tight ? 22 : 30, weight: .regular))
                            .foregroundStyle(status.icon == .problem ? Color.homeAccent : Color.homeInk2)
                    }
                }
                .frame(width: m.tight ? 52 : 72, height: m.tight ? 52 : 72)
                .background(Color.homeCard, in: .circle)
                .overlay { Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5) }
            }
            .accessibilityHidden(true)
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if status.icon == .indexing || status.icon == .progress {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: status.symbol)
                        .foregroundStyle(status.icon == .problem ? Color.homeAccent : Color.homeInk2)
                }
                Text(status.kicker)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.homeInk2)
            if m.sideBySide { Spacer(minLength: 14) }
            Text(status.title)
                .font(.system(size: m.tight ? 26 : (m.sideBySide ? 34 : 30), weight: .semibold, design: .serif))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .padding(.top, m.sideBySide ? 0 : 8)
            Text(status.line)
                .font(m.roomy && !m.tight ? .body : .callout)
                .foregroundStyle(Color.homeInk2)
                .lineSpacing(2)
                .padding(.top, 8)
            if let p = status.progress {
                Meter(fraction: p, height: 8).padding(.top, 16)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(Int(p * 100))%").font(.title3.weight(.semibold)).monospacedDigit()
                    if let line = status.progressLine {
                        Text(line).font(.callout).monospacedDigit().foregroundStyle(Color.homeInk2)
                    }
                }
                .padding(.top, 8)
            }
            if let title = status.actionTitle {
                ActionCapsule(text: title).padding(.top, m.tight ? 12 : 20)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: 560, alignment: .leading)
        .padding(m.tight ? 18 : 28)
        .frame(maxWidth: .infinity, maxHeight: m.sideBySide ? .infinity : nil, alignment: .leading)
    }
}

/// The hero's one shape: art and panel side by side at the hero's height, or stacked with low art.
private struct HeroFrame<Art: View, Panel: View>: View {
    let m: HeroMetrics
    @ViewBuilder var art: Art
    @ViewBuilder var panel: Panel

    var body: some View {
        Group {
            if m.sideBySide {
                HStack(spacing: 0) {
                    art.frame(maxWidth: .infinity, maxHeight: .infinity)
                    panel.frame(width: m.panelWidth)
                }
                .frame(height: m.height)
            } else {
                VStack(spacing: 0) {
                    art.frame(height: m.stackedArt)
                    panel
                }
            }
        }
        .homeContainer(radius: 28)
    }
}

/// Indexing stopped partway while the decks still work: one slim line above the hero, with Try again.
private struct NoticeLine: View {
    let status: LeadStatus
    let act: (LeadStatus.Action) -> Void

    var body: some View {
        HStack(spacing: 12) {
            if status.action == nil {
                ProgressView().controlSize(.small)       // checking again: nothing to do but wait
            } else {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.homeAccent)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(status.title).font(.callout.weight(.semibold))
                Text(status.line).font(.footnote).foregroundStyle(Color.homeInk2).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let action = status.action, let title = status.actionTitle {
                Button { act(action) } label: {
                    HStack(spacing: 4) { Text(title); Image(systemName: "arrow.clockwise") }
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.homeAccent)
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .homeContainer(radius: 16)
    }
}

/// The phone's line above a deck's name: its symbol, what the card is, and a date when it has one.
private struct Kicker: View {
    let symbol: String
    let text: String
    var date: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(text)
            if let date { Text("·"); Text(date) }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Color.homeInk2)
    }
}

/// The action that names the work, in the accent. Its arrow steps forward under the pointer or with focus.
private struct ActionCapsule: View {
    @Environment(\.homeHovering) private var hovering
    @Environment(\.redactionReasons) private var redaction
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
            Image(systemName: "arrow.right").offset(x: hovering ? 3 : 0)
        }
        .font(.headline)
        .foregroundStyle(Color.homeAccentInk)
        .padding(.horizontal, 20)
        .frame(height: 44)
        .background(redaction.contains(.placeholder) ? Color.primary.opacity(0.08) : Color.homeAccent, in: .capsule)
    }
}

/// One large photo and the next ones beside it: the queue as it is (two stacked, or four as a 2×2 on a wide hero).
private struct ContactSheet: View {
    let ids: [String]
    private let gutter: CGFloat = 3

    var body: some View {
        GeometryReader { g in
            let side = ids.dropFirst()
            HStack(spacing: gutter) {
                if let first = ids.first {
                    HomePhoto(id: first)
                        .frame(width: side.isEmpty ? g.size.width : (g.size.width - gutter) * (side.count > 2 ? 0.58 : 0.64))
                }
                if side.count > 2 {
                    let rest = Array(side.prefix(4))
                    VStack(spacing: gutter) {
                        HStack(spacing: gutter) { ForEach(rest.prefix(2), id: \.self) { HomePhoto(id: $0) } }
                        HStack(spacing: gutter) { ForEach(rest.dropFirst(2), id: \.self) { HomePhoto(id: $0) } }
                    }
                } else if !side.isEmpty {
                    VStack(spacing: gutter) { ForEach(Array(side), id: \.self) { HomePhoto(id: $0) } }
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// A cleanup group's photos side by side at the same size, so the difference (or the sameness) shows.
private struct CompareSheet: View {
    let ids: [String]
    let badge: String?

    var body: some View {
        HStack(spacing: 3) { ForEach(ids, id: \.self) { HomePhoto(id: $0) } }
            .overlay(alignment: .topLeading) { if let badge { Badge(text: badge).padding(14) } }
            .accessibilityHidden(true)
    }
}

private struct Badge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.62), in: .capsule)
    }
}

/// A deck's shape with nothing in it: the same frames its photos would fill (prints for copies, a pair for similar
/// shots, a stack for albums, a 2×2 for picks), with the deck's symbol. The deliberate look of a deck with no picture
/// to show, never a scan or a blank.
private struct DeckSketch: View {
    let kind: HomeDeck.Kind
    var symbolSize: CGFloat = 48

    var body: some View {
        ZStack {
            Group {
                switch kind {
                case .duplicates: PrintArt(ids: HomePhoto.placeholders("sketch-dup", 2), badge: nil)
                case .similar: CompareSheet(ids: HomePhoto.placeholders("sketch-sim", 2), badge: nil)
                case .albums: StackArt(ids: HomePhoto.placeholders("sketch-alb", 3))
                case .morning, .suggested: GridArt(ids: HomePhoto.placeholders("sketch-\(kind)", 4))
                }
            }
            Image(systemName: kind.symbol)
                .font(.system(size: symbolSize * 0.45, weight: .regular))
                .foregroundStyle(Color.homeInk2.opacity(0.85))
                .frame(width: symbolSize, height: symbolSize)
                .background(Color.homeCard.opacity(0.92), in: .circle)
        }
        .accessibilityHidden(true)
    }
}

/// A thin capsule meter in the accent (drawn, so it keeps its colour in an inactive window).
private struct Meter: View {
    let fraction: Double
    var height: CGFloat = 6

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(Color.homeAccent).frame(width: max(height, g.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - More to decide

private struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text).font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 4)
            .padding(.bottom, 12)
    }
}

/// The decks as photo tiles in one row when they all fit across at 210 pt or more each (by Home's own width, not the
/// window's); otherwise compact cards two by two, and on a page under 460 pt (an open assistant on a small window)
/// small cards with a thumbnail, the name and a short count, so every deck's name is in the first view.
private struct TileGrid: View {
    let decks: [HomeDeck]
    let width: CGFloat
    let open: (HomeDeck.Kind) -> Void
    private let spacing: CGFloat = 16

    private var fit: Int { max(1, Int((width + spacing) / (210 + spacing))) }
    private var compact: Bool { decks.count > fit }
    private var mini: Bool { compact && width < 460 }

    private var columns: Int {
        if compact { return 2 }
        return max(1, decks.count)
    }

    var body: some View {
        let cols = columns
        let tileWidth = (width - CGFloat(cols - 1) * spacing) / CGFloat(cols)
        let rows = stride(from: 0, to: decks.count, by: cols).map { Array(decks[$0..<min($0 + cols, decks.count)]) }
        VStack(alignment: .leading, spacing: mini ? 10 : (compact ? 12 : spacing)) {
            ForEach(rows, id: \.first!.kind) { row in
                HStack(alignment: .top, spacing: mini ? 10 : (compact ? 12 : spacing)) {
                    ForEach(row) { d in
                        FeatureTile(deck: d, width: tileWidth, compact: compact, mini: mini) { open(d.kind) }
                            .frame(width: tileWidth)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A deck's tile: its photos in the deck's own shape, its name, the count in one unit, and one detail line. While its
/// count or photos load, the name and a line stay and the art's frames pulse; with nothing to show, the frames are still.
private struct FeatureTile: View {
    let deck: HomeDeck
    let width: CGFloat
    var compact = false
    var mini = false
    let open: () -> Void

    private var waiting: Bool { deck.state.isLoading || deck.previewPending }
    private var closed: Bool { deck.inactive || deck.state.isLoading }

    var body: some View {
        Button(action: open) {
            Group {
                if mini {
                    HStack(spacing: 10) {
                        art.frame(width: 40, height: 40).clipShape(.rect(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(deck.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            // A last count may wrap rather than truncate: the number must never show without it.
                            Text(shortLine).font(.caption).foregroundStyle(Color.homeInk2)
                                .lineLimit(deck.lastCount ? 2 : 1).fixedSize(horizontal: false, vertical: deck.lastCount)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(9)
                } else if compact {
                    HStack(spacing: 12) {
                        art.frame(width: 64, height: 64).clipShape(.rect(cornerRadius: 12, style: .continuous))
                        words
                    }
                    .padding(10)
                    .padding(.trailing, 6)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        art.frame(height: min(220, width * 0.62)).clipped()
                        words.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 15)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .homeContainer(radius: mini ? 14 : (compact ? 18 : 22))
        }
        .homeCardButton(radius: mini ? 14 : (compact ? 18 : 22))
        .disabled(closed)
        .accessibilityLabel(deck.title)
        .accessibilityValue([deck.state.line, deck.detail].compactMap { $0 }.joined(separator: ", "))
    }

    private var symbolSize: CGFloat { mini ? 22 : (compact ? 28 : 48) }

    @ViewBuilder private var art: some View {
        if waiting || deck.pulsing {
            DeckSketch(kind: deck.kind, symbolSize: symbolSize).pulse()
        } else if !deck.inactive, deck.peek.count >= 2 || (deck.kind == .albums && !deck.peek.isEmpty) {
            if compact { HomePhoto(id: deck.peek[0]) } else { TileArt(deck: deck) }
        } else {
            DeckSketch(kind: deck.kind, symbolSize: symbolSize)
        }
    }

    /// The mini card's one line: the count in its unit, or a word for the state.
    private var shortLine: String {
        switch deck.state {
        case .count(let n, _): deck.lastCount ? "\(n.formatted()) · last count" : "\(n.formatted()) \(deck.kind.shortUnit)"
        case .available: "Ready"
        case .loading: deck.inactive ? deck.state.line : "Checking…"
        case .waiting(let s): s
        case .caughtUp: "Nothing waiting"
        case .unavailable: "Couldn't check"
        }
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(deck.title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 4)
                if waiting || deck.pulsing {
                    ProgressView().controlSize(.mini)
                } else if !closed {
                    Image(systemName: "arrow.right").font(.footnote.weight(.semibold)).foregroundStyle(Color.homeInk2)
                        .modifier(ArrowNudge())
                } else if let symbol = trailingSymbol {
                    Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(Color.homeInk2)
                }
            }
            if case .count(let n, let line) = deck.state {
                // Compact tiles drop the detail line, so a last count says so in the count line itself.
                let shown = compact && deck.lastCount ? "\(deck.kind.shortUnit) · last count" : line
                Text("\(Text(n.formatted()).fontWeight(.semibold).foregroundStyle(.primary)) \(shown)")
                    .font(.subheadline).foregroundStyle(Color.homeInk2).monospacedDigit().lineLimit(compact ? 1 : 2)
            } else {
                Text(deck.state.line).font(.subheadline).foregroundStyle(Color.homeInk2).lineLimit(compact ? 1 : 2)
            }
            if !compact {
                Text(deck.detail ?? " ").font(.footnote).foregroundStyle(Color.homeInk2).lineLimit(1)
            }
        }
    }

    private var trailingSymbol: String? {
        switch deck.state {
        case .caughtUp: "checkmark"
        case .unavailable: "exclamationmark.circle"
        default: nil
        }
    }
}

private struct ArrowNudge: ViewModifier {
    @Environment(\.homeHovering) private var hovering
    func body(content: Content) -> some View { content.offset(x: hovering ? 3 : 0) }
}

/// Each deck in its own shape: copies as prints on the first photo, similar shots side by side, album ideas as a
/// stack, picks as a 2×2.
private struct TileArt: View {
    let deck: HomeDeck

    var body: some View {
        Group {
            switch deck.kind {
            case .duplicates: PrintArt(ids: deck.peek, badge: deck.badge)
            case .similar: CompareSheet(ids: Array(deck.peek.prefix(2)), badge: deck.badge)
            case .albums: StackArt(ids: deck.peek)
            case .morning, .suggested: GridArt(ids: Array(deck.peek.prefix(4)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The first photo fills the tile; the other copies sit on its trailing edge as prints with a card-coloured border.
private struct PrintArt: View {
    let ids: [String]
    let badge: String?

    var body: some View {
        GeometryReader { g in
            let side = min(g.size.width, g.size.height)
            let r = max(6, side * 0.06)
            let edge: CGFloat = 3
            ZStack {
                if let first = ids.first { HomePhoto(id: first) }
                if ids.count > 1 {
                    let w = side * (ids.count == 2 ? 0.46 : 0.38)
                    VStack(spacing: edge) {
                        ForEach(ids.dropFirst().prefix(2), id: \.self) { id in
                            HomePhoto(id: id)
                                .frame(width: w, height: w * 0.78)
                                .clipShape(.rect(cornerRadius: r, style: .continuous))
                                .padding(edge)
                                .background(Color.homeCard, in: .rect(cornerRadius: r + edge, style: .continuous))
                                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
                if let badge {
                    Badge(text: badge).padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
    }
}

/// An album idea: its cover with the next two photos peeking out behind it, like a stack of prints on paper.
private struct StackArt: View {
    let ids: [String]

    var body: some View {
        GeometryReader { g in
            let w = g.size.width * 0.62, h = g.size.height * 0.74
            ZStack {
                Color.primary.opacity(0.035)
                ForEach(Array(ids.prefix(3).enumerated().reversed()), id: \.element) { i, id in
                    HomePhoto(id: id)
                        .frame(width: w, height: h)
                        .clipShape(.rect(cornerRadius: 10, style: .continuous))
                        .padding(3)
                        .background(Color.homeCard, in: .rect(cornerRadius: 13, style: .continuous))
                        .shadow(color: .black.opacity(i == 0 ? 0.2 : 0.1), radius: i == 0 ? 10 : 4, y: 3)
                        .rotationEffect(.degrees([0, 5, -6][i]))
                        .offset(x: [0, w * 0.12, -w * 0.12][i], y: [h * 0.04, -h * 0.04, -h * 0.02][i])
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
    }
}

private struct GridArt: View {
    let ids: [String]
    private let gap: CGFloat = 2

    var body: some View {
        if ids.count >= 4 {
            VStack(spacing: gap) {
                HStack(spacing: gap) { HomePhoto(id: ids[0]); HomePhoto(id: ids[1]) }
                HStack(spacing: gap) { HomePhoto(id: ids[2]); HomePhoto(id: ids[3]) }
            }
        } else {
            HStack(spacing: gap) { ForEach(ids, id: \.self) { HomePhoto(id: $0) } }
        }
    }
}

// MARK: - This or That

/// This or That: an example pair of the person's near-identical shots with the coral "or", the meter of what the
/// keeper score has learned from (favorites once, picks three times, full say at 100), and "Play This or That".
/// A column beside Up next on a wide page (the pair grows to fill it, the meter sits right under it); a row (pair left,
/// words right) when it has the page's width. In a state page its pair is empty frames and its line says when.
private struct TasteCard: View {
    enum Style { case column, row }
    @Environment(AppState.self) private var state
    let pair: [String]
    let examples: Int
    let style: Style
    var caption: String?
    var showsAction = true
    static let full = 100

    private var shownPair: [String] { pair.count == 2 ? pair : HomePhoto.placeholders("taste", 2) }

    var body: some View {
        Button { state.startThisOrThat() } label: {
            Group {
                switch style {
                case .column:
                    VStack(alignment: .leading, spacing: 0) {
                        heading
                        pairView.frame(minHeight: 150, maxHeight: .infinity).padding(.top, 14)
                        footer.padding(.top, 14)
                    }
                    .padding(18)
                case .row:
                    HStack(alignment: .center, spacing: 22) {
                        pairView.aspectRatio(2.1, contentMode: .fit).frame(maxWidth: 420)
                        VStack(alignment: .leading, spacing: 0) {
                            heading
                            footer.padding(.top, 16)
                        }
                    }
                    .padding(18)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .homeContainer()
        }
        .homeCardButton(radius: 22)
        .disabled(caption != nil)
        .accessibilityLabel("This or That. Pick the shot you'd keep")
        .accessibilityValue(caption ?? progress)
    }

    private var progress: String {
        examples >= Self.full ? "Learning goal reached" : "Learning from \(examples.formatted()) of \(Self.full) examples"
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("This or That").font(.title3.weight(.bold)).foregroundStyle(.primary)
            Text(caption.map { "Pick the keeper of two shots · \($0.lowercasedFirst)" }
                 ?? (pair.count == 2 ? "Example pair · Which shot would you keep?" : "Pick the better of two shots to teach esoji your eye."))
                .font(.subheadline).foregroundStyle(Color.homeInk2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var pairView: some View {
        HStack(spacing: 6) {
            ForEach(shownPair, id: \.self) { id in
                HomePhoto(id: id)
                    .clipShape(.rect(cornerRadius: 14, style: .continuous))
            }
        }
        .overlay {
            Text("or")
                .font(.headline)
                .foregroundStyle(caption == nil ? Color.homeAccentInk : Color.homeInk2)
                .frame(width: 44, height: 44)
                .background(caption == nil ? Color.homeAccent : Color.homeCard, in: .circle)
                .overlay {
                    Circle().strokeBorder(caption == nil ? Color.homeCard : Color.primary.opacity(0.12), lineWidth: caption == nil ? 3 : 1)
                }
        }
        .accessibilityHidden(true)
    }

    /// The meter while it fills, a quiet line once it's full, and the card's action in words.
    @ViewBuilder private var footer: some View {
        if caption == nil {
            VStack(alignment: .leading, spacing: 0) {
                if examples >= Self.full {
                    Label("Learning goal reached · each pick still sharpens it", systemImage: "checkmark")
                        .font(.footnote).foregroundStyle(Color.homeInk2)
                } else {
                    Meter(fraction: Double(examples) / Double(Self.full))
                    Text(progress).font(.footnote.weight(.semibold)).foregroundStyle(.primary).padding(.top, 8)
                    Text("Each favorite counts once, each pick three times.")
                        .font(.footnote).foregroundStyle(Color.homeInk2).padding(.top, 2)
                }
                if showsAction {
                    HStack(spacing: 6) {
                        Text("Play This or That")
                        Image(systemName: "arrow.right").modifier(ArrowNudge())
                    }
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.top, 10)
                }
            }
        }
    }
}

// MARK: - Quiet rows and tools

/// Decks that can't open, each with its reason. Not buttons: a disabled link would grey out the reason.
private struct QuietRows: View {
    let decks: [HomeDeck]
    let columns: Int
    /// This or That as one more row (a state page, where it can't be played yet).
    var tasteLine: String?

    private struct Item { let id: String; let symbol: String; let title: String; let line: String; let trailing: RowLabel.Trailing }

    private var items: [Item] {
        decks.map { Item(id: $0.kind.rawValue, symbol: $0.symbol, title: $0.title, line: $0.state.line, trailing: trailing($0)) }
            + (tasteLine.map { [Item(id: "taste", symbol: "rectangle.on.rectangle.angled", title: "This or That", line: $0, trailing: .hourglass)] } ?? [])
    }

    var body: some View {
        let items = self.items
        let perColumn = Int((Double(items.count) / Double(columns)).rounded(.up))
        let split = stride(from: 0, to: items.count, by: max(1, perColumn)).map { Array(items[$0..<min($0 + perColumn, items.count)]) }
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(split.enumerated()), id: \.offset) { c, column in
                if c > 0 { Divider() }
                VStack(spacing: 0) {
                    ForEach(Array(column.enumerated()), id: \.element.id) { i, d in
                        if i > 0 { RowDivider() }
                        RowLabel(symbol: d.symbol, title: d.title, line: d.line, trailing: d.trailing)
                            .accessibilityElement(children: .combine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .homeContainer()
    }

    private func trailing(_ d: HomeDeck) -> RowLabel.Trailing {
        switch d.state {
        case .loading: .progress
        case .waiting: .hourglass
        case .unavailable: .problem
        case .caughtUp, .count, .available: .check
        }
    }
}

/// The occasional tools: Remove a Person (no faces on Home: it opens every day, and the person someone wants gone
/// shouldn't greet them), Morning esoji when it isn't a deck above, and Best Videos.
private struct ToolRows: View {
    @Environment(AppState.self) private var state
    let width: CGFloat
    let digestsOn: Bool
    let hasMorningDeck: Bool

    var body: some View {
        let items = hasMorningDeck ? 2 : 3
        let cols = min(items, width >= 900 ? 3 : (width >= 560 ? 2 : 1))
        let grid = Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: cols)
        LazyVGrid(columns: grid, alignment: .leading, spacing: 16) {
            tool("Remove a Person", symbol: "person.crop.circle.badge.minus",
                 line: "Find every photo of someone, then hide or delete them after you confirm.") { state.select(.removePerson) }
            if !hasMorningDeck {
                if digestsOn {
                    tool("Morning esoji", symbol: "sun.horizon", line: "Each morning, the best of your new photos.") { state.select(.digests) }
                } else {
                    SettingsLink {
                        RowLabel(symbol: "sun.horizon", title: "Morning esoji",
                                 line: "The best of your new photos, each morning. Off · Turn On in Settings", trailing: .chevron)
                            .frame(maxHeight: .infinity)
                            .homeContainer(radius: 18)
                    }
                    .homeCardButton(radius: 18)
                }
            }
            tool("Best Videos", symbol: "video.badge.checkmark",
                 line: "Your best clips, each starting at its best moment.") { state.select(.bestVideos) }
        }
    }

    private func tool(_ title: String, symbol: String, line: String, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            RowLabel(symbol: symbol, title: title, line: line, trailing: .chevron)
                .frame(maxHeight: .infinity)
                .homeContainer(radius: 18)
        }
        .homeCardButton(radius: 18)
        .accessibilityLabel(title)
        .accessibilityValue(line)
    }
}

/// Every row on Home: the icon in one column, the title, one line, and what's on the right.
private struct RowLabel: View {
    enum Trailing { case none, chevron, progress, hourglass, check, problem }
    let symbol: String
    let title: String
    var line: String?
    var trailing: Trailing = .none

    static let textInset: CGFloat = 16 + 26 + 12

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title3.weight(.regular))
                .foregroundStyle(Color.homeInk2)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                if let line { Text(line).font(.callout).foregroundStyle(Color.homeInk2) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Group {
                switch trailing {
                case .none: EmptyView()
                case .chevron: Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).modifier(ArrowNudge())
                case .progress: ProgressView().controlSize(.small)
                case .hourglass: Image(systemName: "hourglass").font(.footnote)
                case .check: Image(systemName: "checkmark").font(.footnote.weight(.semibold))
                case .problem: Image(systemName: "exclamationmark.circle").font(.footnote.weight(.semibold))
                }
            }
            .foregroundStyle(Color.homeInk2.opacity(0.8))
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .contentShape(.rect)
    }
}

private struct RowDivider: View {
    var body: some View { Divider().padding(.leading, RowLabel.textInset).accessibilityHidden(true) }
}

// MARK: - Shared pieces

/// A photo filling its frame (cropped). Small frames share the grid's thumbnail cache; a large one shows that quick
/// thumbnail first, then asks Photos for a sharp image at the frame's size and the display's scale. A placeholder id
/// draws the empty frame.
private struct HomePhoto: View {
    let id: String
    static let placeholderPrefix = "placeholder:"
    @Environment(\.homeHovering) private var hovering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @State private var image: (id: String, photo: NSImage)?

    static func placeholders(_ key: String, _ n: Int) -> [String] { (0..<n).map { "\(placeholderPrefix)\(key)-\($0)" } }

    var body: some View {
        GeometryReader { g in
            Rectangle()
                .fill(Color.primary.opacity(id.hasPrefix(Self.placeholderPrefix) ? 0.075 : 0.06))
                .overlay {
                    if let image, image.id == id {
                        Image(nsImage: image.photo)
                            .resizable()
                            .scaledToFill()
                            .scaleEffect(hovering && !reduceMotion ? 1.03 : 1)
                            .transition(.opacity)
                    }
                }
                .clipped()
                .task(id: "\(id)-\(Int(max(g.size.width, g.size.height) / 80))") {
                    let longest = max(g.size.width, g.size.height) * displayScale
                    guard longest > 0, !id.hasPrefix(Self.placeholderPrefix) else { return }
                    for await img in ThumbCache.shared.images(id, side: min(longest, 760)) { show(img) }
                    // An aspect-fit request: its short side must still cover the frame, so ask for more than the long side.
                    guard longest > 700, !Task.isCancelled else { return }
                    if let sharp = await PhotoLibrary.shared.large(id, side: min(2400, longest * 1.5)) { show(sharp) }
                }
        }
        .accessibilityHidden(true)
    }

    private func show(_ img: NSImage) {
        guard !Task.isCancelled else { return }
        if image?.id == id { image = (id, img) } else { withAnimation(.easeOut(duration: 0.25)) { image = (id, img) } }
    }
}

/// A loading slot: the real view with its text as bars, pulsing gently (still with Reduce Motion), not clickable, one
/// "Loading" element.
private struct Skeleton: ViewModifier {
    var redacts = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            content
                .redacted(reason: redacts ? .placeholder : [])
                .opacity(reduceMotion ? 0.85 : 0.8 + 0.2 * cos(t * .pi / 1.3))
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }
}

extension View {
    @ViewBuilder fileprivate func skeleton(_ active: Bool = true) -> some View {
        if active { modifier(Skeleton()) } else { self }
    }

    /// A pulse for art only: frames and symbols keep their shapes (redaction would turn a symbol into a solid square).
    @ViewBuilder fileprivate func pulse(_ active: Bool = true) -> some View {
        if active { modifier(Skeleton(redacts: false)) } else { self }
    }
}
