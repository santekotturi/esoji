import EsojiCore
import Photos
import PhotosUI
import SwiftUI

/// Home, the app's root (docs/iphone-design.md): the person's own photos, arranged around what's waiting on a decision.
/// - The title sits on the toolbar row ("esoji", inline large) beside Search and Settings; photos waiting to be indexed
///   (or the run's progress) are its subtitle, a quiet status rather than a card.
/// - **Up next**: the first deck that has something waiting (Daily esoji, then Suggested Favorites, Duplicates, Similar
///   Shots). A review deck shows a contact sheet (one large photo, the next two stacked beside it); a cleanup deck shows
///   its first group's photos side by side, large enough to compare. The words sit on a solid panel below the photos:
///   the deck's name (the only serif on Home), what it is, and an accent capsule that names the work ("Review 40
///   photos"). When nothing opens, a status card says why (getting ready, Photos access off, all caught up).
/// - **More to decide**: the other decks that open, as photo tiles in each deck's own shape (offset prints for copies,
///   one large and two small for similar shots, a 2×2 for favorites), then the trays ("3 marked, nothing deleted yet")
///   as plain rows, never as the main action.
/// - The **Taste Machine** (an example pair with an "or" disc), **Remove a Person** (a row with no faces: Home opens
///   every day, and a face someone wants gone shouldn't greet them), **Nothing to decide yet** (decks that can't open,
///   each with its reason) and **Browse** (Library, Collections, Find More Like These).
/// One accent (the coral of the app icon) and a warm paper surface, as asset-catalog tokens with Increase Contrast
/// variants. Counts update live and never block launch. Nothing on Home favorites, hides or deletes: every card only
/// opens a screen. Search and Settings are the two glass buttons at the top right; everything below them is content.
struct HomeView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var deck = SuggestedDeck.shared
    @State private var daily = DailyDeck.shared
    @State private var cleanup = CleanupModel.shared
    @State private var sizes = CopySizes.shared
    @State private var marks = DupMarks.shared

    var body: some View {
        let layout = self.layout
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if app.canReadPhotos && app.showSetup {
                    ModelSetup()
                        .padding(22)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.homeCard, in: RoundedRectangle(cornerRadius: 26))
                } else {
                    VStack(spacing: 0) {
                        switch layout.lead {
                        case .card(let feature):
                            UpNextCard(feature: feature)
                                .id(layout.leadKey)
                                .transition(.opacity)
                        case .status:
                            StatusCard(status: leadStatus)
                                .id(layout.leadKey)
                                .transition(.opacity)
                        case .statusPlaceholder:
                            StatusCard(status: .placeholder, placeholder: true)
                                .id(layout.leadKey)
                                .transition(.opacity)
                        }
                    }
                    // The lead crossfades in both modes (the innermost animation wins for this subtree, so nil here
                    // would make it pop in while the cards below slide).
                    .animation(reduceMotion ? .easeOut(duration: 0.2) : .smooth, value: layout.leadKey)
                }
                if app.photoAccess == .limited {
                    LimitedAccessCard().padding(.top, 12)
                }
                if !layout.tiles.isEmpty || !layout.links.isEmpty {
                    SectionTitle(text: "More to decide").padding(.top, 32)
                    if !layout.tiles.isEmpty { TileGrid(features: layout.tiles) }
                    if !layout.links.isEmpty {
                        LinkRows(links: layout.links).padding(.top, layout.tiles.isEmpty ? 0 : 12)
                    }
                }
                if app.canReadPhotos {
                    TasteMachineCard(pair: tastePair, pairPending: layout.pairPending).padding(.top, 32)
                    RemovePersonCard().padding(.top, 12)
                }
                if !layout.quiet.isEmpty {
                    SectionTitle(text: "Nothing to decide yet").padding(.top, 32)
                    QuietRows(features: layout.quiet)
                }
                SectionTitle(text: "Browse").padding(.top, 32)
                BrowseList()
            }
            // With Reduce Motion the lead swaps without sliding the cards below it.
            .animation(reduceMotion ? nil : .smooth, value: layout.leadKey)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 32)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Color.homePaper)
        .navigationTitle("esoji")
        .toolbarTitleDisplayMode(.inlineLarge)
        .modifier(Subtitle(text: launching ? nil : waitingText))
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Route.search) {
                    Label("Search", systemImage: "magnifyingglass")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { library.showingSettings = true } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .accessibilityValue([indexStatus(app), waitingText].compactMap { $0 }.joined(separator: ", "))
            }
        }
        .onAppear { cleanup.refreshIfNeeded(); sizes.measure(waitingDuplicates) }
        .onChange(of: app.rankGeneration) { cleanup.refreshIfNeeded() }
        .onChange(of: app.indexGeneration) { cleanup.refreshIfNeeded() }
        .onChange(of: app.indexState) { cleanup.refreshIfNeeded() }
        .onChange(of: waitingDuplicates.map(\.id)) { sizes.measure(waitingDuplicates) }
        .onChange(of: layout.settledShape) { _, shape in if let shape { shape.save() } }
    }

    // MARK: Layout

    /// What Home shows, slot by slot. Until the decks have settled, a slot whose content is still loading holds a
    /// skeleton of the card that will fill it, at that card's size, so the page doesn't jump as answers arrive:
    /// - Launching (the index opening, counts or the Limited selection not read yet): the whole page as it was last
    ///   time (HomeShape), every card a skeleton.
    /// - Up next is the first deck that opens, but a deck ahead of it that's still loading holds the slot as its own
    ///   skeleton, so a later deck can't lead for a moment and then be replaced.
    /// - A deck still loading below Up next is a skeleton tile in its place in the grid, not a spinner row elsewhere.
    private var layout: HomeLayout {
        if launching {
            let shape = remembered
            return HomeLayout(lead: shape.lead.map { .card(.placeholder($0)) } ?? .statusPlaceholder,
                              tiles: shape.tiles.map(HomeFeature.placeholder), links: HomeLink.placeholders(shape.links),
                              quiet: [], pairPending: shape.pair, settledShape: nil)
        }
        if indexWaiting != nil {
            return HomeLayout(lead: .status, tiles: [], links: [], quiet: [], pairPending: false, settledShape: nil)
        }
        let all = features
        var lead: HomeFeature?
        for f in all {
            if f.state.opens { lead = f; break }
            if f.state.isLoading { lead = .placeholder(f.kind); break }
        }
        let rest = all.filter { $0.kind != lead?.kind }
        let tiles = rest.compactMap { f -> HomeFeature? in
            if f.state.isLoading { return .placeholder(f.kind) }
            return f.state.opens && !f.peek.isEmpty ? f : nil
        }
        let links = rest.filter { $0.state.opens && $0.peek.isEmpty }.map(HomeLink.init(feature:)) + trays
        let quiet = rest.filter { !$0.state.opens && !$0.state.isLoading }
        let pair = tastePair.count == 2
        // The pair's sources (similar groups, suggestions) still loading: hold its place if there was one last time.
        let pairPending = !pair && remembered.pair && (!cleanup.loaded || suggestedState.isLoading)
        let settled = lead?.placeholder != true && !tiles.contains(where: \.placeholder) && !pairPending
        let shape = settled ? HomeShape(lead: lead?.kind, tiles: tiles.map(\.kind), links: links.count, pair: pair) : nil
        return HomeLayout(lead: lead.map { .card($0) } ?? .status, tiles: tiles, links: links, quiet: quiet,
                          pairPending: pairPending, settledShape: shape)
    }

    /// Before Home can say anything true: the index opening, its counts or the Limited selection not read yet. (Long
    /// waits that say something, like indexing a first library or updating the index, get the status card instead.)
    private var launching: Bool {
        #if DEBUG
        // Design review only, compiled out of Release: `-HomeSkeleton YES` holds Home in its launch skeleton.
        if UserDefaults.standard.bool(forKey: "HomeSkeleton") { return true }
        #endif
        if app.photoAccess == .limited, app.limitedPhotoIDs == nil { return true }
        switch app.indexState {
        case .closed, .opening: return true
        case .ready: return !app.countsRead
        case .converting, .failed: return false
        }
    }

    /// The page's shape from the last time it settled, read once per launch.
    @State private var remembered = HomeShape.load()

    /// The decks, in the order Home offers them; the first that opens is Up next.
    private var features: [HomeFeature] {
        let order = [dailyFeature, suggestedFeature, duplicatesFeature, similarFeature]
        #if DEBUG
        // Design review only, compiled out of Release: `-HomeLead duplicates` (or `similar`, `suggested`, `daily`) as a
        // launch argument moves that deck to the front, so a cleanup-led Up next can be checked with the real index
        // and real photos without first emptying the decks ahead of it. Nothing is faked: counts and photos are the
        // deck's own, and a deck with nothing waiting still can't lead.
        if let lead = UserDefaults.standard.string(forKey: "HomeLead"),
           let i = order.firstIndex(where: { "\($0.kind)" == lead }) {
            return [order[i]] + order.enumerated().filter { $0.offset != i }.map(\.element)
        }
        #endif
        return order
    }

    // MARK: Daily esoji

    private var dailyFeature: HomeFeature {
        let d = daily.daily
        let state = dailyState
        return HomeFeature(kind: .daily, title: HomeFeature.Kind.daily.title, symbol: HomeFeature.Kind.daily.symbol,
                           state: state, blurb: HomeFeature.Kind.daily.blurb,
                           detail: state.opens ? d.map { DailyCopy.span(since: $0.since, until: $0.until) } : nil,
                           date: daily.phase == .ready ? d.map { DailyCopy.day($0.period) } : nil,
                           peek: Array(visibleDaily.prefix(4)), route: .daily)
    }

    private var dailyState: HomeState {
        if let waiting = indexWaiting { return waiting }
        switch daily.phase {
        case .notReady(let s): return s.hasSuffix("…") ? .loading(s) : .waiting(s)
        case .waiting(let n):
            return .waiting(n == 1 ? "Ready once 1 new photo is indexed" : "Ready once \(n.formatted()) new photos are indexed")
        case .ready:
            guard let d = daily.daily, !d.picks.isEmpty else { return .caughtUp("Nothing new today") }
            let left = visibleDaily.count
            if left == 0 { return .caughtUp("No picks left for today") }
            return .count(left, left == 1 ? "new pick" : "new picks")
        }
    }

    // MARK: Suggested Favorites

    private var suggestedFeature: HomeFeature {
        HomeFeature(kind: .suggested, title: HomeFeature.Kind.suggested.title, symbol: HomeFeature.Kind.suggested.symbol,
                    state: suggestedState, blurb: HomeFeature.Kind.suggested.blurb,
                    detail: nil, peek: Array(visibleSuggestions.prefix(4)), route: .suggested)
    }

    private var suggestedState: HomeState {
        if let waiting = indexWaiting { return waiting }
        switch deck.phase {
        case .idle, .building: return .loading("Finding your best photos…")
        case .waitingForModel: return .loading("Loading the image model…")
        case .findingMore: return .loading("Finding more…")
        case .failed(let why): return .waiting(why)
        case .caughtUp:
            if hasLimitedAccess { return .empty("No suggestions available right now") }
            return .caughtUp(deck.favoritedToday == 0 ? "Nothing waiting" : "\(deck.favoritedToday.formatted()) favorited today")
        case .ready:
            let n = visibleSuggestions.count
            if hasLimitedAccess {
                return n == 0 ? .empty("No suggestions available right now") : .available("Suggestions ready to review")
            }
            return n == 0 ? .caughtUp("Nothing waiting") : .count(n, n == 1 ? "photo worth a favorite" : "photos worth a favorite")
        }
    }

    private var visibleDaily: [String] { daily.queue.filter(isVisible) }
    private var visibleSuggestions: [String] { deck.queue.filter(isVisible) }

    // MARK: Duplicates and Similar Shots

    private var duplicatesFeature: HomeFeature {
        let state = duplicatesState
        var busy = false
        if case .waiting = state, app.runStep != nil { busy = true }
        let first = waitingDuplicates.first
        let frees = sizes.bytes.flatMap { $0 > 0 ? "Frees about \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))" : nil }
        return HomeFeature(kind: .duplicates, title: HomeFeature.Kind.duplicates.title,
                           symbol: HomeFeature.Kind.duplicates.symbol, state: state,
                           blurb: HomeFeature.Kind.duplicates.blurb,
                           detail: state.opens && !hasLimitedAccess ? frees : nil, peek: Array(first?.ids.prefix(2) ?? []),
                           groupSize: first?.ids.count ?? 0, route: .duplicates, busy: busy)
    }

    private var duplicatesState: HomeState {
        if let waiting = indexWaiting { return waiting }
        if !cleanup.loaded { return .loading("Looking for copies…") }
        if !cleanup.ranked { return .waiting("Found after esoji's ranking pass") }
        let n = waitingDuplicates.count
        if hasLimitedAccess {
            return n == 0 ? .empty("No copy groups in your selection") : .available("Copy groups ready to review")
        }
        return n == 0 ? .caughtUp("No copies waiting") : .count(n, n == 1 ? "group of copies" : "groups of copies")
    }

    private var similarFeature: HomeFeature {
        let state = similarState
        var busy = false
        if case .waiting = state, app.runStep != nil { busy = true }
        let first = waitingSimilar.first
        return HomeFeature(kind: .similar, title: HomeFeature.Kind.similar.title, symbol: HomeFeature.Kind.similar.symbol,
                           state: state, blurb: HomeFeature.Kind.similar.blurb,
                           detail: nil, peek: Array(first?.ids.prefix(3) ?? []), groupSize: first?.ids.count ?? 0,
                           route: .similar, busy: busy)
    }

    private var similarState: HomeState {
        if let waiting = indexWaiting { return waiting }
        if !cleanup.loaded { return .loading("Looking for similar shots…") }
        if !cleanup.ranked { return .waiting("Found after esoji's ranking pass") }
        let n = waitingSimilar.count
        if hasLimitedAccess {
            return n == 0 ? .empty("No similar groups in your selection") : .available("Similar groups ready to compare")
        }
        return n == 0 ? .caughtUp("No similar shots waiting") : .count(n, n == 1 ? "group to compare" : "groups to compare")
    }

    /// Groups the decks haven't decided (a marked group waits in its tray, not here).
    private var waitingDuplicates: [DupGroup] {
        cleanup.duplicates.filter { $0.ids.allSatisfy(isVisible) && !marks.isMarked($0.id, kind: "duplicates") }
    }

    private var waitingSimilar: [DupGroup] {
        cleanup.similar.filter { $0.ids.allSatisfy(isVisible) && !marks.isMarked($0.id, kind: "similar") }
    }

    /// Each tray with photos marked: a secondary row under the tiles, never the Up next action.
    private var trays: [HomeLink] {
        guard indexWaiting == nil, cleanup.loaded else { return [] }
        return [("duplicates", "Duplicates tray"), ("similar", "Similar Shots tray")].compactMap { kind, title in
            let n = marks.marks(kind).filter { isVisible($0.keep) }.flatMap(\.marked).filter(isVisible).count
            guard n > 0 else { return nil }
            return HomeLink(id: "tray-\(kind)", symbol: "tray.full", title: title,
                            line: hasLimitedAccess ? "Photos marked for review" : "\(n.formatted()) marked, nothing deleted yet",
                            route: .dupTray(kind),
                            hint: "Opens the tray, where you can delete or unmark them")
        }
    }

    /// Two near-identical shots of the person's for the Taste Machine's card: an example of what it asks, shown with
    /// their own photos. A Similar Shots group other than the one already on screen, else two suggestions not on screen.
    private var tastePair: [String] {
        // From the middle of the list: neighbouring groups are often bursts of the same scene as the first one's.
        let onScreen = Set(waitingSimilar.first?.ids ?? [])
        let pairs = cleanup.similar.compactMap { group -> [String]? in
            let pair = Array(group.ids.lazy.filter(isVisible).prefix(2))
            return pair.count == 2 ? pair : nil
        }
        let others = pairs.filter { onScreen.isDisjoint(with: $0) }
        if !others.isEmpty { return others[others.count / 2] }
        let suggestions = visibleSuggestions
        if suggestions.count >= 6 { return Array(suggestions.dropFirst(4).prefix(2)) }
        if let pair = pairs.first { return pair }
        return []
    }

    // MARK: Status

    private var hasLimitedAccess: Bool { app.photoAccess == .limited }

    /// The index keeps previously shared photos. Home offers decisions using the current selection.
    private func isVisible(_ id: String) -> Bool {
        app.photoAccess != .limited || app.limitedPhotoIDs?.contains(id) == true
    }

    /// The states before the index has what any deck needs. Photos access comes first, so a cached deck can't lead
    /// while access is off.
    private var indexWaiting: HomeState? {
        switch app.photoAccess {
        case .denied: return .waiting("Photos access is off")
        case .restricted: return .waiting("Photos access is restricted")
        case .limited where app.limitedPhotoIDs == nil: return .loading("Reading your selected photos…")
        case .limited where app.limitedPhotoIDs?.isEmpty == true: return .waiting("No photos selected")
        default: break
        }
        switch app.indexState {
        case .closed, .opening: return .loading("Getting ready…")
        case .converting(let done, let total):
            return .loading("Updating the index · \(total > 0 ? done * 100 / total : 0)%")
        case .failed: return .waiting("The index needs attention")
        case .ready: break
        }
        if !app.countsRead { return .loading("Getting ready…") }
        if app.counts.embedded == 0 {
            if app.isIndexing, app.stats.total > 0 {
                return .loading("Indexing \(app.stats.done.formatted()) of \(app.stats.total.formatted()) photos")
            }
            if app.counts.assets == 0 { return .waiting("No photos yet") }
            return .waiting("Starts once your photos are indexed")
        }
        return nil
    }

    /// What the status card says when no deck opens: Photos access, then the index, then a deck still working, a deck
    /// waiting on something, else all caught up.
    private var leadStatus: LeadStatus {
        switch app.photoAccess {
        case .denied:
            return LeadStatus(icon: .lock, title: "Photos access is off",
                              line: "esoji reviews your photos on your device. Allow access to Photos in Settings to start.",
                              action: .iPhoneSettings)
        case .restricted:
            return LeadStatus(icon: .lock, title: "Photos access is restricted",
                              line: "This device doesn't let apps read Photos (Screen Time or a device profile), so esoji can't review them.",
                              action: nil)
        default: break
        }
        if let waiting = indexWaiting {
            switch waiting {
            case .waiting("No photos selected"):
                return LeadStatus(icon: .photo, title: "No photos selected",
                                  line: "Select photos below to give esoji something to review.", action: nil)
            case .waiting("No photos yet"):
                return LeadStatus(icon: .photo, title: "No photos yet",
                                  line: "Take or add photos and esoji will have something to show you here.", action: nil)
            case .waiting("The index needs attention"):
                return LeadStatus(icon: .wait, title: "Needs attention",
                                  line: "esoji's index couldn't open. esoji Settings says what happened.", action: .esojiSettings)
            case .waiting:
                return LeadStatus(icon: .wait, title: "Not yet",
                                  line: "Home fills in once your photos are indexed. Process Now is in esoji Settings.",
                                  action: .esojiSettings)
            default:
                return LeadStatus(icon: .progress, title: "Getting ready", line: waiting.line, action: nil)
            }
        }
        let states = features.map(\.state)
        if let s = states.first(where: { if case .loading = $0 { true } else { false } }) {
            return LeadStatus(icon: .progress, title: "Getting ready", line: s.line, action: nil)
        }
        if let s = states.first(where: { if case .waiting = $0 { true } else { false } }) {
            return LeadStatus(icon: .wait, title: "Not yet", line: s.line, action: nil)
        }
        if hasLimitedAccess {
            return LeadStatus(icon: .photo, title: "Nothing to review",
                              line: "You can select more photos below to look for more suggestions.", action: nil)
        }
        return LeadStatus(icon: .done, title: "All caught up",
                          line: "Nothing is waiting on a decision. New photos show up here once they're indexed.", action: nil)
    }

    /// Photos waiting to be indexed, or the run's progress: the title's subtitle. Only once something is indexed (before
    /// that the status card says so).
    private var waitingText: String? {
        guard app.canReadPhotos, app.countsRead, app.counts.embedded > 0 else { return nil }
        if app.isIndexing, app.runStep == "embedding", app.embedTotal > 0 {
            return "Indexing \(app.embedDone.formatted()) of \(app.embedTotal.formatted())"
        }
        guard app.photoAccess == .authorized, let n = app.waitingCount, n > 0 else { return nil }
        // "New" once a whole-library pass has finished: only photos added since can be waiting then.
        let new = app.newSinceFullPass != nil
        return n == 1 ? (new ? "1 new photo to index" : "1 photo to index")
            : (new ? "\(n.formatted()) new photos to index" : "\(n.formatted()) photos to index")
    }
}

// MARK: - Model

/// A deck's state on Home.
enum HomeState: Equatable {
    /// Not ready, and working on it.
    case loading(String)
    /// Not ready, waiting on something (said in the line).
    case waiting(String)
    /// Something waiting: the count and the rest of the sentence ("40" + "photos worth a favorite").
    case count(Int, String)
    /// A queue opens, but Home cannot give its exact count under Limited access.
    case available(String)
    /// Nothing is available from the current selection.
    case empty(String)
    /// Nothing waiting.
    case caughtUp(String)

    var opens: Bool {
        switch self {
        case .count, .available: true
        default: false
        }
    }

    var isLoading: Bool { if case .loading = self { true } else { false } }

    var line: String {
        switch self {
        case .loading(let s), .waiting(let s), .caughtUp(let s), .available(let s), .empty(let s): s
        case .count(let n, let s): "\(n.formatted()) \(s)"
        }
    }

    var accessible: String {
        switch self {
        case .count, .available, .empty: line
        case .loading(let s): "Getting ready, \(s)"
        case .waiting(let s): "Not yet, \(s)"
        case .caughtUp(let s): "All caught up, \(s)"
        }
    }
}

/// One of Home's decks.
struct HomeFeature: Identifiable {
    enum Kind: String, Hashable, Codable {
        case daily, suggested, duplicates, similar

        var title: String {
            switch self {
            case .daily: "Daily esoji"
            case .suggested: "Suggested Favorites"
            case .duplicates: "Duplicates"
            case .similar: "Similar Shots"
            }
        }

        var symbol: String {
            switch self {
            case .daily: "sun.max"
            case .suggested: "heart"
            case .duplicates: "square.on.square"
            case .similar: "square.stack"
            }
        }

        var blurb: String {
            switch self {
            case .daily: "New photos worth a favorite, picked from what esoji saw since the last one."
            case .suggested: "Photos esoji thinks you'll want to keep close. Swipe to favorite or skip."
            case .duplicates: "Exact copies of the same photo. Keep one of each; nothing goes until you confirm."
            case .similar: "Near-identical shots of one moment. Keep the best; nothing goes until you confirm."
            }
        }
    }
    let kind: Kind
    let title: String
    let symbol: String
    let state: HomeState
    /// What the deck is, in a sentence (the Up next panel).
    let blurb: String
    /// One thing more to know ("Since yesterday", "Frees about 2 MB").
    let detail: String?
    /// Daily esoji's day ("Sunday, Nov 22").
    var date: String?
    /// Its top photos (localIdentifiers), the next one first; for a cleanup deck, its first group's.
    let peek: [String]
    /// A cleanup deck's first group: how many photos it holds (the "2 copies" badge).
    var groupSize = 0
    let route: Route
    /// Background work (indexing, the ranking pass) will change what it says.
    var busy = false
    /// A skeleton holding the deck's place while it loads: its card at its usual size, text as bars, no photos.
    var placeholder = false

    /// The deck's card with typical text (each line the length it usually is), drawn as a skeleton.
    static func placeholder(_ kind: Kind) -> HomeFeature {
        let ids = (0..<4).map { "\(HomePhotoPlaceholder.prefix)\(kind)-\($0)" }
        switch kind {
        case .daily:
            return HomeFeature(kind: kind, title: kind.title, symbol: kind.symbol, state: .count(12, "new picks"),
                               blurb: kind.blurb, detail: "Since yesterday", date: "Sunday, Nov 22", peek: ids,
                               route: .daily, placeholder: true)
        case .suggested:
            return HomeFeature(kind: kind, title: kind.title, symbol: kind.symbol,
                               state: .count(40, "photos worth a favorite"), blurb: kind.blurb, detail: nil, peek: ids,
                               route: .suggested, placeholder: true)
        case .duplicates:
            return HomeFeature(kind: kind, title: kind.title, symbol: kind.symbol, state: .count(12, "groups of copies"),
                               blurb: kind.blurb, detail: "Frees about 120 MB", peek: Array(ids.prefix(2)),
                               route: .duplicates, placeholder: true)
        case .similar:
            return HomeFeature(kind: kind, title: kind.title, symbol: kind.symbol, state: .count(12, "groups to compare"),
                               blurb: kind.blurb, detail: nil, peek: Array(ids.prefix(3)), route: .similar,
                               placeholder: true)
        }
    }

    var id: Kind { kind }
    var isCleanup: Bool { kind == .duplicates || kind == .similar }

    private var count: Int? { if case .count(let n, _) = state { n } else { nil } }

    /// The work the card starts, named: "Review 40 photos", "Review 2 groups", "See today's picks".
    var action: String {
        switch kind {
        case .daily: "See today's picks"
        case .suggested:
            if let count { count == 1 ? "Review 1 photo" : "Review \(count.formatted()) photos" }
            else { "Review suggestions" }
        case .duplicates:
            if let count { count == 1 ? "Review 1 group" : "Review \(count.formatted()) groups" }
            else { "Review copies" }
        case .similar:
            if let count { count == 1 ? "Compare 1 group" : "Compare \(count.formatted()) groups" }
            else { "Compare shots" }
        }
    }

    /// The tile's single detail line, so tiles side by side carry the same amount of text.
    var tileDetail: String {
        if let detail { return detail }
        switch kind {
        case .daily: return date ?? "Today's picks"
        case .suggested: return "Swipe to favorite"
        case .duplicates: return "Keep one of each"
        case .similar: return "Keep the best shot"
        }
    }

    /// "2 copies", "3 shots": what the first group holds.
    var badge: String? {
        guard isCleanup, groupSize >= 2 else { return nil }
        return kind == .duplicates ? "\(groupSize) copies" : "\(groupSize) shots"
    }

    var groupLabel: String {
        if case .available = state { "Preview group" } else { "First group" }
    }

    var accessibilityValue: String {
        [date, state.accessible, detail, badge.map { "\(groupLabel), \($0)" }]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A row that opens something: a deck with nothing to show it with, or a tray.
struct HomeLink: Identifiable {
    let id: String
    let symbol: String
    let title: String
    let line: String
    let route: Route
    let hint: String
    var placeholder = false

    init(id: String, symbol: String, title: String, line: String, route: Route, hint: String, placeholder: Bool = false) {
        (self.id, self.symbol, self.title, self.line, self.route, self.hint) = (id, symbol, title, line, route, hint)
        self.placeholder = placeholder
    }

    init(feature f: HomeFeature) {
        self.init(id: "\(f.kind)", symbol: f.symbol, title: f.title, line: f.state.line, route: f.route, hint: f.action)
    }
}

extension HomeLink {
    /// Skeleton rows for the trays and photo-less decks Home showed last time.
    static func placeholders(_ n: Int) -> [HomeLink] {
        (0..<n).map {
            HomeLink(id: "placeholder-\($0)", symbol: "tray.full", title: "Duplicates tray",
                     line: "3 marked, nothing deleted yet", route: .duplicates, hint: "", placeholder: true)
        }
    }
}

/// Home's slots, worked out once per render.
struct HomeLayout {
    enum Lead { case card(HomeFeature), status, statusPlaceholder }
    let lead: Lead
    let tiles: [HomeFeature]
    let links: [HomeLink]
    let quiet: [HomeFeature]
    /// The Taste Machine's example pair is still loading: its photos' place is held.
    let pairPending: Bool
    /// The page's shape once nothing on it is a skeleton (remembered for the next launch).
    let settledShape: HomeShape?

    /// Changes when the lead card is replaced (not when its counts change).
    var leadKey: String {
        switch lead {
        case .card(let f): "\(f.kind)\(f.placeholder ? "-placeholder" : "")"
        case .status: "status"
        case .statusPlaceholder: "status-placeholder"
        }
    }
}

/// What Home looked like when it last settled: which deck led, the tiles in order, how many rows, and whether the Taste
/// Machine had a pair. The next launch draws its skeleton in this shape. Layout only: deck
/// kinds and counts of rows, never a photo id or a number from the library.
struct HomeShape: Codable, Equatable {
    var lead: HomeFeature.Kind?
    var tiles: [HomeFeature.Kind]
    var links: Int
    var pair: Bool

    private static let key = "HomeShape"
    /// First launch: the common case, Suggested Favorites leading with the two cleanup decks below.
    static let typical = HomeShape(lead: .suggested, tiles: [.duplicates, .similar], links: 0, pair: true)

    static func load() -> HomeShape {
        guard let data = UserDefaults.standard.data(forKey: key),
              let shape = try? JSONDecoder().decode(HomeShape.self, from: data) else { return typical }
        return shape
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

/// The status card's content when no deck opens.
struct LeadStatus {
    enum Icon { case progress, wait, done, lock, photo }
    enum Action { case iPhoneSettings, esojiSettings }
    let icon: Icon
    let title: String
    let line: String
    let action: Action?

    /// A typical status card's text, for its skeleton.
    static let placeholder = LeadStatus(icon: .done, title: "All caught up",
                                        line: "Nothing is waiting on a decision. New photos show up here once they're indexed.",
                                        action: nil)
}

// MARK: - Tokens

extension Color {
    /// The coral of the app icon's sun: Home's one accent (actions, the "or" disc, the learning bar).
    static let homeAccent = Color("HomeAccent")
    /// Text and symbols on the accent.
    static let homeAccentInk = Color("HomeAccentInk")
    /// The page: warm paper (light), warm near-black (dark).
    static let homePaper = Color("HomePaper")
    /// Every container on Home.
    static let homeCard = Color("HomeCard")
    /// Secondary text, at least 4.5:1 on paper and card in both appearances.
    static let homeInk2 = Color("HomeInkSecondary")
}

extension View {
    /// Home's one container: the card surface, continuous corners, a hairline edge (it separates card from paper in
    /// light mode; in dark mode it's barely there).
    fileprivate func homeContainer(radius: CGFloat = 24) -> some View {
        background(Color.homeCard)
            .clipShape(.rect(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
            .contentShape(.rect(cornerRadius: radius, style: .continuous))
    }
}

// MARK: - Up next

/// The first deck with something waiting: its photos (a contact sheet, or a cleanup group side by side), then on a
/// solid panel its name, what it is, and the action. The whole card opens the deck.
private struct UpNextCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let feature: HomeFeature

    var body: some View {
        if feature.placeholder {
            card.skeleton()
        } else {
            NavigationLink(value: feature.route) { card }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Up next: \(feature.title). \(feature.action)")
                .accessibilityValue(feature.accessibilityValue)
                .accessibilityHint(feature.isCleanup ? "Opens the deck, one group at a time" : "Opens the deck, one photo at a time")
                .accessibilityAddTraits(.isButton)
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !feature.peek.isEmpty {
                Group {
                    if feature.isCleanup {
                        CompareSheet(ids: Array(feature.peek.prefix(2)),
                                     badge: typeSize.isAccessibilitySize ? nil : feature.badge)
                    } else {
                        ContactSheet(ids: Array(feature.peek.prefix(3)))
                    }
                }
                // The photos keep their shape at every text size; the panel grows instead.
                .aspectRatio(1.25, contentMode: .fit)
            }
            panel
        }
        .homeContainer(radius: 28)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: feature.symbol)
                Text("Up next")
                if let date = feature.date { Text("·"); Text(date) }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color.homeInk2)
            Text(feature.title)
                .font(.system(.title, design: .serif, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.top, 6)
            Text(feature.blurb)
                .font(.subheadline)
                .foregroundStyle(Color.homeInk2)
                .padding(.top, 4)
            if typeSize.isAccessibilitySize, let badge = feature.badge {
                Text("\(feature.groupLabel) · \(badge)").font(.footnote).foregroundStyle(Color.homeInk2).padding(.top, 6)
            }
            if let detail = feature.detail {
                Text(detail).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).padding(.top, 4)
            }
            ActionCapsule(text: feature.action).padding(.top, 16)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The action that names the work, in the accent.
private struct ActionCapsule: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.redactionReasons) private var redaction
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
            if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            Image(systemName: "arrow.right")
        }
        .font(.headline)
        .foregroundStyle(Color.homeAccentInk)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: 48)
        // A skeleton's capsule is a plain shape, not the accent: nothing on a loading page should look tappable.
        .background(redaction.contains(.placeholder) ? Color.primary.opacity(0.08) : Color.homeAccent, in: .capsule)
    }
}

/// One large photo and the next two stacked beside it: the queue, shown as it is.
private struct ContactSheet: View {
    let ids: [String]
    private let gutter: CGFloat = 3

    var body: some View {
        GeometryReader { g in
            HStack(spacing: gutter) {
                if let first = ids.first {
                    HomePhoto(id: first)
                        .frame(width: ids.count > 1 ? (g.size.width - gutter) * 0.66 : g.size.width)
                }
                if ids.count > 1 {
                    VStack(spacing: gutter) {
                        ForEach(ids.dropFirst(), id: \.self) { HomePhoto(id: $0) }
                    }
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
        HStack(spacing: 3) {
            ForEach(ids, id: \.self) { HomePhoto(id: $0) }
        }
        // Top-left, where the tiles put theirs: one place for the badge on every cleanup preview.
        .overlay(alignment: .topLeading) {
            if let badge { Badge(text: badge).padding(12) }
        }
        .accessibilityHidden(true)
    }
}

/// A small solid label on a photo ("2 copies").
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

/// When no deck opens: what's happening instead, and the one thing to do about it when there is one (iPhone Settings
/// for Photos access, esoji Settings for the index).
private struct StatusCard: View {
    let status: LeadStatus
    var placeholder = false
    @Environment(LibraryModel.self) private var library
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if placeholder {
                content.skeleton()
            } else if let action = status.action {
                Button { perform(action) } label: { content }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel(actionTitle(action))
                    .accessibilityValue("\(status.title). \(status.line)")
            } else {
                content.accessibilityElement(children: .combine)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch status.icon {
                case .progress: ProgressView().controlSize(.large)
                case .wait: Image(systemName: "hourglass")
                case .done: Image(systemName: "checkmark.circle")
                case .lock: Image(systemName: "lock")
                case .photo: Image(systemName: "photo.on.rectangle")
                }
            }
            .font(.system(size: 34, weight: .light))
            .foregroundStyle(Color.homeInk2)
            .frame(height: 44, alignment: .leading)
            Text(status.title)
                .font(.system(.title, design: .serif, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.top, 20)
            Text(status.line)
                .font(.body)
                .foregroundStyle(Color.homeInk2)
                .padding(.top, 6)
            if let action = status.action {
                ActionCapsule(text: actionTitle(action)).padding(.top, 20)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(maxWidth: .infinity, minHeight: 240, alignment: .bottomLeading)
        .homeContainer(radius: 28)
    }

    private func actionTitle(_ action: LeadStatus.Action) -> String {
        switch action {
        case .iPhoneSettings: "Open Settings"
        case .esojiSettings: "Open esoji Settings"
        }
    }

    private func perform(_ action: LeadStatus.Action) {
        switch action {
        case .iPhoneSettings: if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .esojiSettings: library.showingSettings = true
        }
    }
}

/// Limited Photos access: what it means for Home, and the two ways to widen it.
private struct LimitedAccessCard: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RowLabel(symbol: "photo.on.rectangle", title: "Limited Photos access",
                     line: "esoji can review the photos you've selected in Photos.")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
            .buttonStyle(PressStyle())
            .padding(.leading, RowLabel.textInset)
            .padding(.trailing, 16)
            .padding(.bottom, 14)
        }
        .homeContainer()
    }

    @ViewBuilder private var buttons: some View {
        Button(action: selectMore) {
            buttonLabel("Select More Photos")
        }
        .accessibilityHint("Opens the Photos picker")
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        } label: {
            buttonLabel("Allow Full Access")
        }
        .accessibilityHint("Opens Settings")
    }

    private func buttonLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.homeAccent)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background {
                Capsule().strokeBorder(Color.homeAccent.opacity(0.65), lineWidth: 1)
            }
            .contentShape(.capsule)
    }

    /// The system's picker for the photos esoji may see (PhotoKit's own sheet; nothing here changes a photo).
    private func selectMore() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard var top = scene?.keyWindow?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top)
    }
}

// MARK: - More to decide

private struct SectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.title2.weight(.bold))
            .padding(.horizontal, 4)
            .padding(.bottom, 12)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The other decks that open, two to a row (one wide tile for an odd one out; one column at accessibility sizes).
private struct TileGrid: View {
    let features: [HomeFeature]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 12) {
            if typeSize.isAccessibilitySize {
                ForEach(features) { tile($0, style: .tall) }
            } else {
                let rows = stride(from: 0, to: features.count, by: 2).map { Array(features[$0..<min($0 + 2, features.count)]) }
                ForEach(rows, id: \.first!.kind) { row in
                    if row.count == 2 {
                        HStack(alignment: .top, spacing: 12) {
                            tile(row[0], style: .square)
                            tile(row[1], style: .square)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    } else {
                        tile(row[0], style: .wide)
                    }
                }
            }
        }
        // A skeleton tile becomes its deck's tile in place: a crossfade, the same size.
        .animation(.easeOut(duration: 0.25), value: features.map(\.placeholder))
    }

    private func tile(_ feature: HomeFeature, style: FeatureTile.Style) -> some View {
        FeatureTile(feature: feature, style: style)
            .id("\(feature.kind)\(feature.placeholder ? "-placeholder" : "")")
            .transition(.opacity)
    }
}

/// A deck's tile: its photos in the deck's own shape, its name, the count in a sentence, and one detail line.
private struct FeatureTile: View {
    enum Style { case square, wide, tall }
    let feature: HomeFeature
    var style: Style = .square
    @ScaledMetric(relativeTo: .headline) private var wideArt: CGFloat = 108
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if feature.placeholder {
            tile.skeleton()
        } else {
            NavigationLink(value: feature.route) { tile }
                .buttonStyle(PressStyle())
                .accessibilityLabel("\(feature.title). \(feature.action)")
                .accessibilityValue(feature.accessibilityValue)
                .accessibilityAddTraits(.isButton)
        }
    }

    private var tile: some View {
        Group {
            switch style {
            case .wide:
                HStack(spacing: 14) {
                    TileArt(feature: feature)
                        .frame(width: wideArt, height: wideArt)
                        .clipShape(.rect(cornerRadius: 16, style: .continuous))
                    words
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.homeInk2.opacity(0.7))
                }
                .padding(10)
                .padding(.trailing, 6)
            case .square, .tall:
                VStack(alignment: .leading, spacing: 0) {
                    TileArt(feature: feature)
                        .aspectRatio(style == .tall ? 1.5 : 1, contentMode: .fit)
                        .clipped()
                    words.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 14)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .homeContainer()
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(feature.title).font(.headline).foregroundStyle(.primary)
            if case .count(let n, let line) = feature.state {
                Text("\(Text(n.formatted()).fontWeight(.semibold).foregroundStyle(.primary)) \(line)")
                    .font(.subheadline).foregroundStyle(Color.homeInk2).monospacedDigit()
                    .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(n)))
            } else if case .available(let line) = feature.state {
                Text(line).font(.subheadline).foregroundStyle(Color.homeInk2)
            }
            Text(feature.tileDetail).font(.footnote).foregroundStyle(Color.homeInk2)
            if style == .tall, let badge = feature.badge {
                Text("\(feature.groupLabel) · \(badge)").font(.footnote).foregroundStyle(Color.homeInk2)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Cleanup groups get inset prints and a group badge. Favorites and today's picks get a 2×2.
private struct TileArt: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let feature: HomeFeature

    var body: some View {
        Group {
            switch feature.kind {
            case .duplicates, .similar:
                PrintArt(ids: feature.peek, badge: typeSize.isAccessibilitySize ? nil : feature.badge)
            case .daily, .suggested: GridArt(ids: Array(feature.peek.prefix(4)))
            }
        }
        .accessibilityHidden(true)
    }
}

/// The first photo fills the tile. The other takes sit on its trailing edge as prints with a card-colored border.
private struct PrintArt: View {
    let ids: [String]
    let badge: String?

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = g.size.height
            let side = min(w, h)
            let r = max(6, side * 0.07)
            let edge = max(2.5, side * 0.022)
            ZStack {
                if let first = ids.first { HomePhoto(id: first) }
                if ids.count > 1 {
                    let width = side * (ids.count == 2 ? 0.44 : 0.39)
                    VStack(spacing: edge) {
                        ForEach(ids.dropFirst(), id: \.self) { id in
                            HomePhoto(id: id)
                                .frame(width: width, height: width * 0.8)
                                .clipShape(.rect(cornerRadius: r, style: .continuous))
                                .padding(edge)
                                .background(Color.homeCard, in: .rect(cornerRadius: r + edge, style: .continuous))
                        }
                    }
                    .padding(max(8, side * 0.06))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
                if let badge {
                    Badge(text: badge)
                        .padding(max(8, side * 0.06))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(width: w, height: h)
        }
    }
}

/// Up to four photos as a 2×2 (fewer fill the frame).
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

/// Rows that open something without photos to show (a tray, a deck whose photos aren't available).
private struct LinkRows: View {
    let links: [HomeLink]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(links.enumerated()), id: \.element.id) { i, link in
                if i > 0 { RowDivider() }
                if link.placeholder {
                    RowLabel(symbol: link.symbol, title: link.title, line: link.line, trailing: .chevron).skeleton()
                } else {
                    NavigationLink(value: link.route) {
                        RowLabel(symbol: link.symbol, title: link.title, line: link.line, trailing: .chevron)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(link.title)
                    .accessibilityValue(link.line)
                    .accessibilityHint(link.hint)
                    .accessibilityAddTraits(.isButton)
                }
            }
        }
        .homeContainer()
    }
}

/// Decks that can't open, one row each, saying why. Not links: a disabled link would grey out the reason.
private struct QuietRows: View {
    let features: [HomeFeature]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(features.enumerated()), id: \.element.kind) { i, f in
                if i > 0 { RowDivider() }
                RowLabel(symbol: f.symbol, title: f.title, line: f.state.line, trailing: trailing(f))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(f.title)
                    .accessibilityValue(f.state.accessible)
            }
        }
        .homeContainer()
    }

    private func trailing(_ f: HomeFeature) -> RowLabel.Trailing {
        switch f.state {
        case .loading: .progress
        case .waiting: f.busy ? .progress : .hourglass
        case .empty: .none
        case .caughtUp, .count, .available: .check
        }
    }
}

/// Every row on Home: the icon in one 28 pt column at the same margin, the title, one line, and what's on the right.
private struct RowLabel: View {
    enum Trailing { case none, chevron, progress, hourglass, check }
    let symbol: String
    let title: String
    var line: String?
    var trailing: Trailing = .none

    /// Where a row's text starts, from the container's edge (the dividers start here too).
    static let textInset: CGFloat = 16 + 28 + 14

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.homeInk2)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                if let line { Text(line).font(.subheadline).foregroundStyle(Color.homeInk2) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Group {
                switch trailing {
                case .none: EmptyView()
                case .chevron: Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                case .progress: ProgressView().controlSize(.small)
                case .hourglass: Image(systemName: "hourglass").font(.footnote)
                case .check: Image(systemName: "checkmark").font(.footnote.weight(.semibold))
                }
            }
            .foregroundStyle(Color.homeInk2.opacity(0.7))
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
        .contentShape(.rect)
    }
}

private struct RowDivider: View {
    var body: some View {
        Divider().padding(.leading, RowLabel.textInset).accessibilityHidden(true)
    }
}

// MARK: - Taste Machine, Remove a Person, Browse

/// The Taste Machine (This or That on the Mac): an example pair of the person's near-identical shots with "or"
/// between them (labelled as an example: the game picks its own pairs), and one footer with one scale: the examples
/// the keeper score learns from (Quality.teach: favorites and approved pairs, plus three per pick) out of the
/// Quality.keeperFull at which it has its full say, as a bar and as words that give the same number. Without a pair,
/// the same card without photos.
struct TasteMachineCard: View {
    @Environment(AppModel.self) private var app
    let pair: [String]
    /// The pair is still loading: its photos' place is held by two skeleton squares.
    var pairPending = false
    @ScaledMetric(relativeTo: .subheadline) private var orSize: CGFloat = 40

    private var showsPair: Bool { pair.count == 2 || pairPending }
    private var shownPair: [String] {
        pair.count == 2 ? pair : ["\(HomePhotoPlaceholder.prefix)taste-0", "\(HomePhotoPlaceholder.prefix)taste-1"]
    }

    var body: some View {
        let teach = Quality.teach(hearts: app.counts.keeperExamples, pairs: app.counts.pairs)
        let filled = min(1, Double(teach) / Double(Quality.keeperFull))
        let progress = teach >= Quality.keeperFull ? "Learning goal reached"
            : "\(teach.formatted()) of \(Quality.keeperFull.formatted()) weighted examples"
        let explanation = "Each favorite or photo approved with “Both are good” counts once. A pick counts \(Quality.pairWeight)."
        Button { TasteModel.shared.playing = true } label: {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Taste Machine").font(.title3.weight(.bold)).foregroundStyle(.primary)
                    Text(showsPair ? "Example pair · Which shot would you keep?"
                         : "Pick the better of two shots to teach esoji your eye.")
                        .font(.subheadline).foregroundStyle(Color.homeInk2)
                }
                .padding(.horizontal, showsPair ? 6 : 0)

                if showsPair {
                    HStack(spacing: 6) {
                        ForEach(shownPair, id: \.self) { id in
                            HomePhoto(id: id)
                                .aspectRatio(1, contentMode: .fit)
                                .clipShape(.rect(cornerRadius: 16, style: .continuous))
                        }
                    }
                    .skeleton(pair.count != 2)
                    .overlay {
                        if pair.count == 2 {
                            Text("or")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(Color.homeAccentInk)
                                .frame(width: orSize, height: orSize)
                                .background(Color.homeAccent, in: .circle)
                                .overlay { Circle().strokeBorder(Color.homeCard, lineWidth: 3) }
                        }
                    }
                    .accessibilityHidden(true)
                    .padding(.top, 12)
                }
                // A skeleton until the counts are read: a bar at zero before then would be a guess.
                VStack(alignment: .leading, spacing: 6) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.1))
                            Capsule().fill(Color.homeAccent).frame(width: g.size.width * filled)
                        }
                    }
                    .frame(height: 6)
                    Text(progress).font(.footnote.weight(.semibold)).foregroundStyle(.primary)
                    Text(explanation).font(.footnote).foregroundStyle(Color.homeInk2)
                }
                .skeleton(!app.countsRead)
                .padding(.horizontal, showsPair ? 6 : 0)
                .padding(.top, 14)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(showsPair ? 10 : 16)
            .padding(.top, showsPair ? 4 : 0)
            .padding(.bottom, showsPair ? 6 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .homeContainer()
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel("Taste Machine. Pick the shot you'd keep")
        .accessibilityValue(app.countsRead ? "\(progress). \(explanation)" : "")
        .accessibilityHint("Opens the game: two shots at a time, you pick the better one")
        .accessibilityAddTraits(.isButton)
    }
}

/// Remove a Person: an occasional tool, not a daily decision, so a quiet row below the decks, and on purpose no faces:
/// Home opens every day, and the person someone wants gone shouldn't greet them. Opens the people grid.
private struct RemovePersonCard: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        NavigationLink(value: Route.people) {
            RowLabel(symbol: "person.crop.circle.badge.minus", title: "Remove a Person", line: line,
                     trailing: blocked ? .progress : .chevron)
                .homeContainer()
        }
        .buttonStyle(PressStyle())
        .disabled(blocked)
        .accessibilityLabel("Remove a Person")
        .accessibilityValue(line)
        .accessibilityAddTraits(blocked ? [] : .isButton)
    }

    private var line: String {
        blocked ? "Looking for faces… It opens once esoji has found one."
            : "Find every photo of someone, then hide or delete them"
    }

    /// Can't open yet: the face scan is running and hasn't found a face, so its screen would have nobody to show.
    /// Once there's one face it opens (its screen says how far the scan is); when no scan is running it opens too,
    /// to say how to start one, since a spinner that never stops would be a lie.
    private var blocked: Bool {
        app.countsRead && app.counts.facesFound == 0 && app.counts.facesTodo > 0 && app.runStep == "faces"
    }
}

/// Everything the app did before, reachable without being prominent: three rows at the bottom.
private struct BrowseList: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        VStack(spacing: 0) {
            row("Library", symbol: "photo.on.rectangle", detail: nil, route: .library)
            RowDivider()
            row("Collections", symbol: "rectangle.stack", detail: "Albums, sets, media types, Receipts & Documents",
                route: .collections)
            RowDivider()
            row("Find More Like These", symbol: "square.stack.3d.up", detail: nil, route: .likeThese)
        }
        .homeContainer()
    }

    private func row(_ title: String, symbol: String, detail: String?, route: Route) -> some View {
        Button { library.open(route) } label: {
            RowLabel(symbol: symbol, title: title, line: detail, trailing: .chevron)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(detail ?? "")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Shared pieces

/// A photo filling its frame (cropped), requested at the frame's own shape and the screen's scale, fading in once.
private struct HomePhoto: View {
    let id: String
    @Environment(\.displayScale) private var displayScale
    @State private var image: (id: String, photo: UIImage)?

    private struct Request: Equatable { let id: String; let width: CGFloat; let height: CGFloat }

    var body: some View {
        GeometryReader { g in
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .overlay {
                    if let image, image.id == id {
                        Image(uiImage: image.photo).resizable().scaledToFill().transition(.opacity)
                    }
                }
                .clipped()
                .task(id: Request(id: id, width: g.size.width.rounded(), height: g.size.height.rounded())) {
                    guard g.size.width > 0, g.size.height > 0, !id.hasPrefix(HomePhotoPlaceholder.prefix),
                          let a = Covers.photo(localId: id) else { return }
                    let loaded = await Covers.image(a, size: g.size, scale: displayScale)
                    guard !Task.isCancelled else { return }
                    // A plain fade, with or without Reduce Motion.
                    withAnimation(.easeOut(duration: 0.25)) { image = loaded.map { (id, $0) } }
                }
        }
        .accessibilityHidden(true)
    }
}

/// Photo ids that are skeleton slots, not photos: HomePhoto leaves them as its empty frame.
enum HomePhotoPlaceholder {
    static let prefix = "placeholder:"
}

/// A loading slot: the real view with its text as bars (SwiftUI's placeholder redaction, so every line keeps the height
/// it will have at the current text size), breathing slowly (still with Reduce Motion), not tappable, and one
/// "Loading" element for VoiceOver. The breathing runs off a timeline, not an animation transaction, so a repeating
/// animation can't leak into the layout around it.
private struct Skeleton: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            content
                .redacted(reason: .placeholder)
                .opacity(reduceMotion ? 0.8 : 0.78 + 0.22 * cos(t * .pi / 0.9))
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
}

/// A card pressed in: a slight give (a dim instead with Reduce Motion).
private struct PressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(configuration.isPressed && reduceMotion ? 0.75 : 1)
            .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.25, bounce: 0.3),
                       value: configuration.isPressed)
    }
}

/// About how much space deleting the suggested copies would free: the sizes Photos records for every copy that isn't the
/// suggested keeper (all of a copy's files: original, edits, a Live Photo's video). Measured off the main thread once
/// per change of the groups; left out (Home says "groups of copies") for very large lists or when Photos doesn't say.
@MainActor @Observable
final class CopySizes {
    static let shared = CopySizes()
    private(set) var bytes: Int64?
    private var measuredKey: String?
    private var task: Task<Void, Never>?

    func measure(_ groups: [DupGroup]) {
        let copies = groups.flatMap { g in g.ids.filter { $0 != g.suggested } }
        let key = "\(groups.count)|\(copies.count)|\(groups.first?.id ?? "")"
        guard key != measuredKey else { return }
        measuredKey = key
        task?.cancel()
        guard !copies.isEmpty, copies.count <= 3000 else { bytes = nil; return }
        task = Task {
            let total = await Task.detached(priority: .utility) { () -> Int64? in
                let result = PHAsset.fetchAssets(withLocalIdentifiers: copies, options: nil)
                var sum: Int64 = 0
                var known = 0
                result.enumerateObjects { a, _, _ in
                    if let bytes = PhotoFacts.resourceBytes(a) {
                        known += 1
                        sum += bytes
                    }
                }
                // Honest or nothing: only when Photos gave a size for every copy.
                return known == copies.count ? sum : nil
            }.value
            guard !Task.isCancelled else { return }
            bytes = total
        }
    }
}
