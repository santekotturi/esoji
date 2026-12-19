import AppKit
import SwiftUI
import Observation
import Photos

@MainActor
@Observable
final class AppState {
    // Grid
    var source: Source = .home
    var assets: [Asset] = []                 // as loaded (ranking order for suggestions and search)
    var selection: Set<String> = [] {
        didSet { if !selection.isEmpty { noteLooking() } }
    }
    var selectionAnchor: String?
    var sort: SortMode = .best
    /// How the search box understands a query after the instant results: "apple" (Apple Intelligence on this Mac, the
    /// default), "assistant" (the smarter refinement, by the chosen assistant: Claude Code or Codex), or "off". The
    /// assistant is only used after the person turns it on (CloudPolicy); picking it without that asks first.
    /// Saved "claude" (from before Codex) reads as "assistant"; the old "local" choice (Qwen) reads as "apple".
    var searchPlanner: String = AppState.savedPlanner() {
        didSet { UserDefaults.standard.set(searchPlanner, forKey: "LibrarySearchPlanner") }
    }
    private static func savedPlanner() -> String {
        switch UserDefaults.standard.string(forKey: "LibrarySearchPlanner") {
        case "assistant", "claude": "assistant"
        case "off": "off"
        default: "apple"
        }
    }
    /// What actually runs: the assistant only with consent for the chosen one, Apple Intelligence only when this Mac
    /// has it on and ready (OnDeviceSearch.unavailableReason says why not); otherwise instant results only.
    var effectivePlanner: String {
        switch searchPlanner {
        case "assistant": return CloudPolicy.allowed ? "assistant" : "off"
        case "apple": return OnDeviceSearch.available ? "apple" : "off"
        default: return "off"
        }
    }
    /// The chosen assistant and what the person agreed to (mirrors CloudPolicy so views update).
    var assistant = CloudPolicy.provider
    var cloudOn = CloudPolicy.allowed
    var cloudNames = CloudPolicy.names
    /// Apple Intelligence can run on this Mac now (OnDeviceSearch.unavailableReason says why not); re-read on Check Again.
    var appleAvailable = OnDeviceSearch.available
    /// The chosen assistant's command is on this Mac (Apple Intelligence: the model is on and ready).
    var assistantInstalled: Bool { assistant == .apple ? appleAvailable : assistant.installed }
    /// The chat can be used: Apple Intelligence (on this Mac, no consent needed), or Claude Code or Codex with consent.
    var chatOn: Bool { assistant == .apple || cloudOn }

    func refreshAppleAvailability() {
        appleAvailable = OnDeviceSearch.available
        CloudPolicy.sync()          // a new install's default becomes Apple Intelligence once it's available
        mirrorCloud()
    }
    var showCloudConsent = false
    /// Settings > Privacy: clears what Full Disk Access imported, makes the worker and the chat's tool server drop
    /// it from memory, and starts a new chat so the old context (which may hold those names) isn't carried on.
    func forgetPhotosDatabase() async throws {
        guard let store else { throw SQLError(description: "the index isn't open") }
        try store.forgetPhotosDatabase()
        UserDefaults.standard.set(false, forKey: "EsojiPhotosDBImported")
        search.reloadLibrary()
        refreshSidebar()
        if !chat.messages.isEmpty { await chat.reset(note: "Started a new chat after clearing data from Photos' database.") }
        store.deleteChatHandles()        // aliases map to People names
        ChatArchive.stopResuming(); chat.refreshRecent()      // saved conversations may hold those names: they reopen to read only
    }

    /// Changing what may go to the chosen assistant. Narrowing it (the assistant off, or names off) starts a new chat
    /// and deletes the old transcript, so context sent under the earlier choice isn't sent again. (What already
    /// reached Anthropic or OpenAI can't be recalled from here.)
    func setCloud(on: Bool, names: Bool) {
        let narrowed = (cloudOn && !on) || (cloudNames && !(on && names))
        CloudPolicy.set(consent: on, names: names)
        mirrorCloud()
        if narrowed { narrow(note: cloudOn ? "Started a new chat without names, so earlier names aren't sent again." : nil) }
    }

    /// Choosing Apple Intelligence, Claude Code, Codex or none (Settings > Assistant). Claude Code and Codex each need their own consent. The open conversation can't
    /// move to another assistant: a new chat starts (the old one stays in Recent Chats and reopens to read). Off is a
    /// narrowing, like turning the assistant off.
    func setAssistant(_ p: AssistantProvider) {
        guard p != assistant else { return }
        let wasOn = cloudOn
        CloudPolicy.set(provider: p)
        mirrorCloud()
        if wasOn && p == .off {
            narrow(note: nil)
        } else if !chat.messages.isEmpty || chat.openSession != nil {
            Task { await chat.reset(note: p == .off ? nil : "Started a new chat with \(p.title).", keep: true) }
        }
    }

    private func mirrorCloud() {
        assistant = CloudPolicy.provider
        cloudOn = CloudPolicy.allowed
        cloudNames = CloudPolicy.names
        if !cloudOn && searchPlanner == "assistant" { searchPlanner = "apple" }
    }

    private func narrow(note: String?) {
        Task {
            if !chat.messages.isEmpty { await chat.reset(note: note) }
            ChatArchive.stopResuming(); chat.refreshRecent()      // saved conversations reopen to read, and are not sent again
        }
    }

    /// Erase All in Settings: stops everything, deletes, checks. Returns what couldn't be removed.
    func eraseEverything() async -> [String] {
        indexer = nil
        store = nil
        like.reset()
        return await Task.detached { LocalData.eraseAll() }.value
    }
    var refining = false
    var toast: Toast?                        // "Favorited 120 photos · Undo"

    enum SortMode: String, CaseIterable, Identifiable {
        case best = "Best match", newest = "Newest first", oldest = "Oldest first"
        var id: String { rawValue }
    }

    struct Toast: Equatable { let text: String; let planID: Int?; var unhide: [String]? = nil }

    /// What the grid shows: `assets` in the chosen order.
    var shown: [Asset] {
        switch sort {
        case .best: assets
        case .newest: assets.sorted { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }
        case .oldest: assets.sorted { ($0.created ?? .distantPast) < ($1.created ?? .distantPast) }
        }
    }
    var viewer: Asset? {
        didSet { if viewer != nil { noteLooking() } }
    }
    var tileSize: CGFloat = 170
    /// Edit > Find Photos (⌘F) bumps this; the search field takes focus, even when the toolbar has run out of room.
    var findRequested = 0
    var searchText = ""
    var searching = false
    var searchNote: String?
    var lens = "everything"
    var lensPrompt = ""
    var suggesting = false
    @ObservationIgnored private var rankingRequest = 0
    /// Search and "more like this": the first `strongCount` of `assets` stand out; the rest are weaker matches.
    var strongCount: Int?
    var showWeaker = false
    var seek: [String: Double] = [:]          // video uuid -> second of its best moment (viewer starts there)
    @ObservationIgnored var lastPlan: [String: Any] = [:]
    @ObservationIgnored private var typing: Task<Void, Never>?

    // Living albums and this-or-that
    var rules: [Rule] = []
    var pair: [String]?                      // two near-identical shots to choose between
    var pairAnswersThisSession = 0
    private var pairTrainingAnswers = 0
    var loadingPair = false
    var pairError: String?
    @ObservationIgnored private var pairSession = UUID()
    var showPairs = false
    /// Bumped each time a This or That answer has been saved (even one that lands after the sheet closed), so Home can
    /// re-check whether a pair is left.
    var pairFeedbackSaved = 0

    // Duplicate cleanup
    var dupKind = "duplicates"                 // or "similar"
    var dupGroups: [DupGroup] = []
    var dupCounts: [String: Int] = [:]
    var dupLoading = false
    var dupBusy = false
    var dupMessage: String?
    /// Opened from a digest: only groups with one of these photos (nil = every group).
    var dupFilter: Set<String>?

    // Morning and Weekly esoji
    var digests: [Digest] = []

    // Sidebar data
    var views: [ChatView] = []
    var plans: [Plan] = []
    var stats = IndexStore.Stats()

    // Plan review
    var unticked: Set<String> = []
    var applying = false
    var planError: String?

    // Index
    var phase: Indexer.Phase = .idle
    /// Photos are searchable back to this date (they're understood newest first); shown on the indexing banner.
    var indexedBackTo: Date?
    var indexNote: String?
    var authorized = false
    @ObservationIgnored private var starting = false
    /// The assistant panel. Closed on a first launch, so Home has the window; after that, as the person last left it.
    var showChat = UserDefaults.standard.object(forKey: "AssistantPanelOpen") != nil && UserDefaults.standard.bool(forKey: "AssistantPanelOpen") {
        didSet { if showChat != oldValue { UserDefaults.standard.set(showChat, forKey: "AssistantPanelOpen") } }
    }

    let chat = ChatService()
    /// Find More Like These, saved sets and what Suggested Hearts is based on (LikeThese.swift).
    let like = LikeThese()
    @ObservationIgnored let search = SearchService()
    @ObservationIgnored private(set) var store: IndexStore?
    @ObservationIgnored private var indexer: Indexer?
    @ObservationIgnored private var lastDataVersion = -1
    @ObservationIgnored private var knownViewID = 0
    @ObservationIgnored private var knownPlanID = 0
    @ObservationIgnored private var poll: Timer?
    @ObservationIgnored private var lastPlanOpened = Date.distantPast
    @ObservationIgnored private var changeDebounce: Task<Void, Never>?

    var currentPlan: Plan? {
        if case .plan(let id) = source { return plans.first { $0.id == id } ?? store?.plan(id: id) }
        return nil
    }

    /// Photos access was turned on in System Settings while esoji showed "needs access": carry on without a relaunch.
    func recheckPhotosAccess() {
        guard !authorized, !starting, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        Task { await start() }
    }

    func start() async {
        guard !starting, !authorized else { return }
        starting = true
        defer { starting = false }
        Paths.removeOldWorkerCopy()
        let status = await PhotoLibrary.shared.authorize()
        authorized = status == .authorized
        if !authorized { AppLog.write("Photos access: \(status.rawValue) (needs Full Access)") }
        guard authorized else { return }
        do { store = try IndexStore() } catch { indexNote = "Could not open the index: \(error)"; return }
        knownViewID = store?.views(limit: 1).first?.id ?? 0
        chat.lookup = { [weak self] conv in self?.handleNames(conv: conv) ?? [:] }
        chat.onForget = { [weak self] conv in self?.store?.deleteChatHandles(conv: conv) }
        chat.selectedSet = { [weak self] conv in self.flatMap { s in s.store?.photoSet(conv: conv, uuids: s.selection.sorted()) } }
        chat.nameChat = { [weak self] request, conv in      // your words, with People names as this chat's aliases
            if CloudPolicy.provider == .apple { return await OnDeviceChat.title(for: request) }    // made on this Mac
            guard let self, CloudPolicy.allowed else { return nil }
            let words = CloudPolicy.names ? request : (self.store?.aliasText(conv: conv, request) ?? "")
            return await self.search.chatTitle(words)
        }
        store?.pruneChatHandles(keep: Set(ChatArchive.all().compactMap(\.conv)))     // handles of chats that are gone
        nameUnnamedChats()
        knownPlanID = store?.plans(limit: 1).first?.id ?? 0
        refreshSidebar()
        // `open Library.app --args -LibraryOpenPlan 3` opens a plan directly (handy for testing).
        let openPlan = UserDefaults.standard.integer(forKey: "LibraryOpenPlan")
        if openPlan > 0 { source = .plan(openPlan) }
        if UserDefaults.standard.bool(forKey: "LibraryOpenSuggestions") { source = .best }
        if let l = UserDefaults.standard.string(forKey: "LibraryLens") { lens = l }
        reload()
        AppLog.write("esoji \(UpdateCheck.versionAndCommit) started; macOS \(ProcessInfo.processInfo.operatingSystemVersionString); assistant: \(CloudPolicy.provider.rawValue); claude: \(ClaudeCode.shared.path ?? "not installed"); codex: \(CodexCLI.shared.path ?? "not installed")")
        indexer = Indexer { [weak self] phase, note in
            Task { @MainActor in
                guard let self else { return }
                if self.phase != phase {
                    switch phase {
                    case .embedding(let d, let t) where d > 0 && d % 500 != 0 && d != t: break   // log every 500
                    case .downloading(let engine, let b, _) where b > 0:
                        if case .downloading(engine, _, _) = self.phase { break }              // log each download once
                        AppLog.write("index: downloading the \(engine ? "search engine" : "image model")")
                    default: AppLog.write("index: \(phase)" + (note.map { " · \($0)" } ?? ""))
                    }
                }
                self.phase = phase
                if case .downloading = phase { return }          // progress ticks: nothing else to refresh
                if case .embedding = phase { self.indexedBackTo = Indexer.progress.backTo }
                if let note { self.indexNote = note }
                if case .embedding(let d, _) = phase, d % 200 != 0 { return }
                self.refreshSidebar()
                if phase == .finished || phase == .extras { self.reload() }
                if phase == .finished { Task { await self.refreshLivingAlbums() } }
                if phase == .finished { DigestScheduler.shared.indexFinished() }
            }
        }
        PhotoLibrary.shared.onChange = { [weak self] in
            Task { @MainActor in self?.photosChanged() }
        }
        PhotoLibrary.shared.startObserving()
        startDigests()
        installKeyboard()
        poll = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForChatWrites() }
        }
        search.warm()
        loadPhotosAlbums()
        reindex()
        Task { await refreshLivingAlbums() }
        Task {   // the sidebar badge: how many copies could go
            let r = await search.duplicates("find", ["kind": "duplicates", "limit": 0])
            dupCounts = (r["counts"] as? [String: Int]) ?? dupCounts
        }
    }

    func reindex(embed: Bool = true) {
        guard let indexer else { return }
        Task.detached { await indexer.run(embed: embed) }
    }

    /// New or changed photos in Photos: re-read metadata soon, embed what is new.
    private func photosChanged() {
        loadPhotosAlbums()
        changeDebounce?.cancel()
        changeDebounce = Task {
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            reindex()
        }
    }

    // MARK: Grid

    func select(_ s: Source) {
        source = s
        if s != .duplicates { dupFilter = nil }
        if case .view(let id) = s { chat.reopen(forView: id) }     // bring back the conversation that made it
        if case .chat(let session) = s { chat.reopen(session: session) }
        selection = []
        unticked = []
        planError = nil
        strongCount = nil
        showWeaker = false
        seek = [:]
        reload()
    }

    func reload() {
        guard let store else { return }
        switch source {
        case .view(let id):
            assets = store.assets(uuids: store.views(limit: 200).first { $0.id == id }?.uuids ?? [])
        case .chat(let session):        // its latest photos; none yet is fine (the conversation is in the panel)
            let latest = chat.recent.first { $0.session == session }?.views.max()
            assets = latest.map { id in store.assets(uuids: store.views(limit: 200).first { $0.id == id }?.uuids ?? []) } ?? []
        case .plan(let id):
            guard let p = store.plan(id: id) else { assets = []; return }
            // Least confident first: that is where the mistakes are.
            let order = p.items.sorted { $0.confidence < $1.confidence }.map(\.uuid)
            assets = store.assets(uuids: order)
        case .search(let q):
            runSearch(q)
        case .similar(let u):
            runSimilar(u)
        case .likeThese, .savedSet:
            runLikeThese()
        case .bestVideos:
            runBestVideos()
        case .duplicates:
            assets = []
            loadDuplicates()
        case .albums:
            assets = []
        case .home:
            assets = []
            refreshDigests()
        case .digests:
            assets = []
            refreshDigests()            // and marks them opened
        case .removePerson:
            assets = []
            loadRemovePeople()
        case .photosAlbum(let id):
            func find(_ xs: [PhotosAlbum]) -> String? {
                for x in xs { if x.id == id { return x.title }; if let t = find(x.children ?? []) { return t } }
                return nil
            }
            albumTitle = find(photosAlbums)
            let members = PhotoLibrary.shared.albumUUIDs(id)
            assets = store.assets(uuids: members)
            loadAlbumContext(id, members: members)
        case .rule(let id):
            assets = store.assets(uuids: store.ruleMembers(id))
        case .best:
            runSuggest()
        default:
            assets = store.assets(source)
        }
    }

    func submitSearch() {
        typing?.cancel()
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { select(.all); return }
        select(.search(q))
    }

    /// Search as you type: instant results (no planner) 150 ms after the last keystroke. Return runs the planner too.
    func typed() {
        typing?.cancel()
        if effectivePlanner == "apple" { OnDeviceSearch.prewarm() }
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            if case .search = source { select(.all) }
            return
        }
        if case .search(let cur) = source, cur == q { return }
        typing = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let r = await search.search(q, prefix: true)
            guard !Task.isCancelled, searchText.trimmingCharacters(in: .whitespaces) == q else { return }
            if source != .search(q) {
                source = .search(q); selection = []; unticked = []; showWeaker = false
            }
            show(r)
            searchNote = r.error
            lastPlan = r.plan
            searchTrace = SearchTrace(query: q, instantCount: r.uuids.count, instantSeconds: r.seconds,
                                      found: Self.describe(plan: r.plan, quick: true), error: r.error)
        }
    }

    /// Refined results that arrived after you'd started looking at the quick ones (scrolled, selected or opened a
    /// photo): held back so nothing moves under you, until you choose Show (RefineBanner).
    var pendingRefined: SearchService.Result?
    /// You've scrolled, selected or opened a photo since these search results came in.
    @ObservationIgnored private var searchLooking = false
    /// Bumped to scroll the grid back to the top (after showing refined results).
    var scrollToTop = 0

    /// The grid scrolled, a photo was selected or opened: while a refinement is coming, hold it back.
    func noteLooking() {
        if refining { searchLooking = true }
    }

    func showRefined() {
        guard let p = pendingRefined else { return }
        pendingRefined = nil
        withAnimation(.smooth(duration: 0.3)) { show(p) }
        scrollToTop += 1
    }

    private func show(_ r: SearchService.Result) {
        assets = store?.assets(uuids: r.uuids) ?? []
        strongCount = r.strong
        seek = r.seek
    }

    static let lenses: [(id: String, title: String, icon: String)] = [
        ("nature", "Nature", "mountain.2"), ("people", "People", "person.2"), ("pets", "Pets", "pawprint"),
        ("adventure", "Adventure", "figure.hiking"), ("city", "City & Travel", "building.2"), ("everything", "Everything", "square.grid.2x2"),
    ]

    var lensTitle: String {
        let p = lensPrompt.trimmingCharacters(in: .whitespaces)
        return p.isEmpty ? (Self.lenses.first { $0.id == lens }?.title ?? "Everything") : "“\(p)”"
    }

    func setLens(_ id: String) { lens = id; lensPrompt = ""; reload() }

    private func runSuggest() {
        suggesting = true
        rankingRequest += 1
        let request = rankingRequest
        let (l, p) = (lens, lensPrompt.trimmingCharacters(in: .whitespaces))
        let basis = basedOnTitle == nil ? "hearts" : like.basedOn       // or a set or album chosen in Based on
        Task {
            let r = basis == "hearts" ? await search.suggest(lens: l, prompt: p.isEmpty ? nil : p) : await suggestBasedOn()
            guard source == .best, request == rankingRequest else { return }
            suggesting = false
            if let e = r.error {
                searchNote = e
                assets = basis == "hearts" ? store?.suggestedHearts() ?? [] : []   // fall back to the stored scores
            } else {
                searchNote = nil
                assets = store?.assets(uuids: r.uuids) ?? []
            }
        }
    }

    /// Two steps: instant results, then (unless off) a planner understands the query and refines them.
    /// The refined results came from an earlier understanding of the same words (see SearchService.planSearch).
    var searchRemembered: Date?

    /// Refine Again: asks the planner anew for this search and remembers the new understanding.
    func refineAgain() {
        guard case .search(let q) = source, !refining else { return }
        runSearch(q, fresh: true)
    }

    /// With search understanding off: refine this one search with `planner` (the assistant needs consent, as always).
    func refineOnce(with planner: String) {
        guard case .search(let q) = source, !refining, planner != "assistant" || CloudPolicy.allowed else { return }
        runSearch(q, planner: planner)
    }

    /// A From Chat result made for the same words as this search (the chat's own picks, kept as they were).
    var chatResultForSearch: ChatView? {
        guard case .search(let q) = source else { return nil }
        let key = q.lowercased().split(separator: " ").joined(separator: " ")
        return views.first { $0.title.lowercased().split(separator: " ").joined(separator: " ") == key }
    }

    /// What the search box did for the current search, shown as a trace in the side panel (SearchTraceCard).
    struct SearchTrace {
        var query = ""
        var instantCount: Int?
        var instantSeconds: Double?
        var found: String?                 // what the quick step recognised: "Found: Sunset · photos"
        var planner: String?               // apple or assistant, when refining
        var refineStarted: Date?
        var refineSeconds: Double?
        var understood: String?            // "Understood: Sunset, Mountain · photos"
        var planLines: [String] = []       // the understanding, key by key
        var queries: [String] = []         // the on-device model's other phrasings, each searched too
        var refinedCount: Int?
        var error: String?
    }
    var searchTrace = SearchTrace()

    private func runSearch(_ q: String, fresh: Bool = false, planner override: String? = nil) {
        searching = true
        searchRemembered = nil
        searchNote = nil
        searchTrace = SearchTrace(query: q)
        pendingRefined = nil
        searchLooking = false
        Task {
            let r = await search.search(q)
            guard case .search(let cur) = source, cur == q else { return }
            searching = false
            show(r)
            lastPlan = r.plan
            searchNote = r.error
            searchTrace.instantCount = r.uuids.count
            searchTrace.instantSeconds = r.seconds
            searchTrace.found = Self.describe(plan: r.plan, quick: true)
            searchTrace.error = r.error
            let planner = override ?? effectivePlanner
            guard planner != "off" else { return }
            refining = true
            searchTrace.planner = planner
            searchTrace.refineStarted = Date()
            let p = await search.planSearch(q, planner: planner, fresh: fresh)
            guard case .search(let still) = source, still == q else { return }
            refining = false
            searchRemembered = p.remembered
            searchTrace.refineSeconds = searchTrace.refineStarted.map { Date().timeIntervalSince($0) }
            if let e = p.error {
                searchNote = "Couldn't refine: \(e)"
                searchTrace.error = e
                return
            }
            // Quick enough (a remembered understanding), or you haven't started looking: swap in smoothly.
            // Otherwise hold them, so the grid doesn't jump while you're looking.
            let quick = (searchTrace.refineSeconds ?? 0) < 1.5
            if searchLooking && !quick { pendingRefined = p }
            else { withAnimation(.smooth(duration: 0.3)) { show(p) } }
            lastPlan = p.plan
            searchTrace.understood = Self.describe(plan: p.plan)
            searchTrace.planLines = Self.planLines(p.plan)
            searchTrace.queries = (p.plan["queries"] as? [String]) ?? []
            searchTrace.refinedCount = p.uuids.count
        }
    }

    private func runSimilar(_ uuid: String) {
        searching = true
        searchNote = nil
        Task {
            let r = await search.similar(uuid)
            guard source == .similar(uuid) else { return }
            searching = false
            show(r)
            if let e = r.error { searchNote = e }
        }
    }

    func findSimilar(_ a: Asset) {
        viewer = nil
        select(.similar(a.uuid))
    }

    private func runBestVideos() {
        suggesting = true
        rankingRequest += 1
        let request = rankingRequest
        let (l, p) = (lens, lensPrompt.trimmingCharacters(in: .whitespaces))
        Task {
            let r = await search.bestVideos(lens: l, prompt: p.isEmpty ? nil : p)
            guard source == .bestVideos, request == rankingRequest else { return }
            suggesting = false
            show(r)
            strongCount = nil
            searchNote = r.error
        }
    }

    /// "Understood: Biscuit · Mountain, Snow · Jun 1 – Aug 31, 2026 · without cars"
    /// How a search was understood, in words, for the side panel: only what was actually set.
    static func planLines(_ plan: [String: Any]) -> [String] {
        func list(_ k: String) -> String? {
            guard let a = plan[k] as? [String], !a.isEmpty else { return nil }
            return a.joined(separator: ", ")
        }
        var out: [String] = []
        if let t = plan["text"] as? String, !t.isEmpty { out.append("Looks like: \(t)") }
        if let l = list("labels") { out.append("Labels: \(l)") }
        if let p = list("people") { out.append("People: \(p)") }
        if let p = list("not_people") { out.append("Without people: \(p)") }
        if let p = list("places") { out.append("Places: \(p.capitalized)") }
        let from = plan["date_from"] as? String, to = plan["date_to"] as? String
        if from != nil || to != nil { out.append("Dates: " + [from, to].compactMap { $0 }.joined(separator: " – ")) }
        if let k = plan["kind"] as? String { out.append("Kind: " + (k == "video" ? "videos" : k == "screenshot" ? "screenshots" : "photos")) }
        if let a = plan["avoid"] as? String, !a.isEmpty { out.append("Without: \(a)") }
        if let s = plan["sound"] as? String, !s.isEmpty { out.append("Sounds like: \(s)") }
        if plan["quality"] as? Bool == true || (plan["quality"] as? Int ?? 0) > 0 { out.append("Best first") }
        return out
    }

    static func describe(plan: [String: Any], quick: Bool = false) -> String {
        var parts: [String] = []
        if let people = plan["people"] as? [String], !people.isEmpty { parts.append(people.joined(separator: ", ")) }
        if let labels = plan["labels"] as? [String], !labels.isEmpty { parts.append(labels.joined(separator: ", ")) }
        if let places = plan["places"] as? [String], !places.isEmpty { parts.append("in " + places.map(\.capitalized).joined(separator: ", ")) }
        let from = plan["date_from"] as? String, to = plan["date_to"] as? String
        if from != nil || to != nil { parts.append([from, to].compactMap { $0 }.joined(separator: " – ")) }
        if let kind = plan["kind"] as? String { parts.append(kind == "video" ? "videos" : kind == "screenshot" ? "screenshots" : "photos") }
        if let avoid = plan["avoid"] as? String { parts.append("without " + avoid) }
        if let sound = plan["sound"] as? String { parts.append("sounds like " + sound) }
        if plan["quality"] as? Bool == true { parts.append("best first") }
        if quick { return parts.isEmpty ? "" : "Found: " + parts.joined(separator: " · ") }
        return parts.isEmpty ? "Understood your search." : "Understood: " + parts.joined(separator: " · ")
    }

    // MARK: Living albums

    /// Turns the strong matches of this search into an album plan that stays up to date: new matches come back for review.
    func makeLivingAlbum() {
        guard let store, case .search(let q) = source else { return }
        let n = min(strongCount ?? 0, 300)
        guard n > 0 else { return }
        let picks = Array(assets.prefix(n))
        let title = q.prefix(1).uppercased() + q.dropFirst()
        let items = picks.enumerated().map { i, a in
            PlanItem(uuid: a.uuid, confidence: max(0.35, 1 - Double(i) / Double(max(n, 1)) * 0.6), reason: "Matches “\(q)”")
        }
        guard let id = store.createPlan(kind: .album, title: title, items: items,
                                        summary: "A living album: the \(n) strong matches for “\(q)”. When new photos match, esoji proposes them here for review. What you untick teaches it.",
                                        leftOut: [LeftOut(reason: "weaker matches", count: max(0, assets.count - n))]) else { return }
        knownPlanID = id
        let plan = lastPlan
        Task {
            await search.living("create", ["title": title, "plan": plan, "plan_id": id])
            refreshSidebar()
            select(.plan(id))
        }
    }

    func refreshLivingAlbums() async {
        await search.living("refresh")
        refreshSidebar()
        // albums you asked esoji to fill: re-read what's in them now, then look for new photos that belong
        for r in rules where r.likeAlbum && r.status == "active" {
            guard let id = r.albumLocalID else { continue }
            let members = PhotoLibrary.shared.albumUUIDs(id)
            guard members.count >= 3 else { continue }
            await search.living("snapshot_album", ["album_id": id, "title": r.title, "members": members])
            await search.living("like_album", ["album_id": id, "title": r.title])
        }
        refreshSidebar()
    }

    func openRule(_ r: Rule) {
        if let p = r.pendingPlanID { select(.plan(p)) } else { select(.rule(r.id)) }
    }

    func pauseRule(_ r: Rule) {
        Task {
            await search.living("pause", ["rule": r.id, "status": r.status == "active" ? "paused" : "active"])
            refreshSidebar()
        }
    }

    /// "Not this one" on a suggestion: it goes, and look-alikes are pushed down from now on.
    func reject(_ uuids: [String]) {
        let ctx = source == .best ? "lens:\(lens)" : "hearts"
        assets.removeAll { uuids.contains($0.uuid) }
        selection.subtract(uuids)
        Task { await search.living("reject", ["uuids": uuids, "context": ctx]) }
    }

    // MARK: Delete, from any grid or the viewer

    /// Photos waiting for the Delete dialog (ContentView). Set only by a person's action: Delete… in a photo's menu,
    /// the selection bar or the viewer. The dialog's Delete button still needs a mouse click (HumanConfirmation).
    var pendingDelete: [String]?
    var deleting = false

    /// Delete… on one photo: the whole selection if that photo is in it, otherwise just that photo.
    func askToDelete(_ uuid: String) { pendingDelete = selection.contains(uuid) ? Array(selection) : [uuid] }

    /// What the dialog is about to delete, for its title: "this photo", "this video", "12 photos".
    func deleteNoun(_ us: [String]) -> String {
        let videos = assets.filter { us.contains($0.uuid) && $0.isVideo }.count
        if us.count == 1 { return videos == 1 ? "this video" : "this photo" }
        return "\(us.count) \(videos == us.count ? "videos" : videos == 0 ? "photos" : "items")"
    }

    /// Deletes exactly the photos you confirmed with a click; macOS confirms again. The viewer moves on to the next
    /// photo, or closes when there isn't one.
    func deletePhotos(_ us: [String], confirmation: HumanDeleteConfirmation) {
        deleting = true
        Task {
            defer { deleting = false }
            do {
                let n = try await PhotoLibrary.shared.deletePhotos(us, confirmation: confirmation)
                await forgetEverywhere(us)
                AppLog.write("deleted \(n) photos")
                toast = Toast(text: "Deleted \(n) \(n == 1 ? "item" : "items"). They're in Recently Deleted for 30 days.", planID: nil)
            } catch {
                toast = Toast(text: (error as NSError).code == 3072 ? "Cancelled. Nothing was deleted."
                                                                    : "Photos didn't delete them: \(error.localizedDescription)", planID: nil)
            }
        }
    }

    // MARK: Suggested albums

    var suggestingAlbums = false
    var pendingSuggestions = 0            // skeleton cards shown while new suggestions are made
    var albumPrompt = ""
    /// On Suggested Albums the panel's message box makes an album on this Mac; this switches it to talking with Claude.
    var albumsTalkToAssistant = false
    var albumFilter = "review"            // "review" | "created"
    var photosAlbums: [PhotosAlbum] = []
    var albumTitle: String?               // the open Photos album's name
    var albumContext: [String: Any] = [:] // what the open album is about (inferred + your words)
    var albumDescription = ""
    var findingForAlbum = false
    /// Album mode: the open album's pending suggestions, shown in the side panel (ticked by default).
    var albumPlanID: Int?
    var albumSuggestions: [Asset] = []

    func showAlbumSuggestions(_ planID: Int) {
        guard let p = store?.plan(id: planID), p.status == .proposed else { albumPlanID = nil; albumSuggestions = []; return }
        albumPlanID = planID
        unticked = []
        albumShown = 25
        chat.clearUndo(Set(albumSteps.map(\.id)))
        albumSteps = []
        for i in p.items { albumItems[i.uuid] = i }
        albumSuggestions = store?.assets(uuids: p.items.sorted { $0.confidence > $1.confidence }.map(\.uuid)) ?? []
    }

    // MARK: Refining the suggestion set (follow-ups in album mode), with undo

    struct SetStep: Identifiable { let id = UUID(); let label: String; let before: [String]; let filterID: String? }
    var albumSteps: [SetStep] = []
    var albumShown = 25                       // suggestions are reviewed 25 at a time
    @ObservationIgnored var albumItems: [String: PlanItem] = [:]
    var refiningSet = false

    /// Replace the suggestion set (keeps each photo's confidence and reason, so Undo can bring it back as it was).
    private func setAlbumSet(_ uuids: [String]) {
        albumSuggestions = store?.assets(uuids: uuids) ?? []
        if let id = albumPlanID { store?.setPlanItems(id, kept: uuids.compactMap { albumItems[$0] }) }
    }

    private static let removeRE = try! NSRegularExpression(pattern: #"^(?:please\s+)?(?:remove|hide|drop|exclude|filter out|get rid of|take out|lose|skip|no|without|not)\s+(.+)$"#)
    private static let onlyRE = try! NSRegularExpression(pattern: #"^(?:please\s+)?(?:only|just|keep only|keep just|show only|only keep|only show)\s+(.+)$"#)

    /// "remove the ones with white frames", "only Biscuit", "no cars": filters the current suggestions on this Mac.
    /// Returns false when the message isn't a refinement (it goes to Claude instead).
    func refineAlbumSet(_ text: String) -> Bool {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        let r = NSRange(t.startIndex..., in: t)
        var mode = "", target = ""
        if let m = Self.removeRE.firstMatch(in: t, range: r), let g = Range(m.range(at: 1), in: t) { mode = "remove"; target = String(t[g]) }
        else if let m = Self.onlyRE.firstMatch(in: t, range: r), let g = Range(m.range(at: 1), in: t) { mode = "only"; target = String(t[g]) }
        guard !mode.isEmpty, !target.isEmpty else { return false }
        target = target.replacingOccurrences(of: #"^(the )?(ones|photos|pictures|pics|shots)( that have| with| where| of| that are)? "#, with: "", options: .regularExpression)
        let kind = target.range(of: #"\b(frames?|framed|borders?|margins?|mats?|matted)\b"#, options: .regularExpression) != nil ? "frame" : "content"
        let fid = UUID().uuidString
        Task {
            let before = albumSuggestions.map(\.uuid)
            if let label = await applySetFilter(mode: mode, what: target, kind: kind, to: before) {
                let step = SetStep(label: label, before: before, filterID: fid)
                albumSteps.append(step)
                chat.note(user: text, reply: label, undoStep: step.id)
                if let a = currentAlbumID {
                    await search.living("album_filters", ["album_id": a, "add": ["id": fid, "mode": mode, "what": target, "kind": kind]])
                }
            } else {
                chat.note(user: text, reply: "Nothing in these \(before.count) suggestions matched “\(target)”, so nothing changed.")
            }
        }
        return true
    }

    /// Runs one filter over `uuids` and updates the set. Returns what happened, or nil if it changed nothing.
    private func applySetFilter(mode: String, what: String, kind: String, to uuids: [String]) async -> String? {
        refiningSet = true
        defer { refiningSet = false }
        var hits = Set<String>()
        if kind == "frame" {
            for u in uuids {
                if let img = await ThumbCache.shared.image(u, side: 300), ImageChecks.hasWhiteFrame(img) { hits.insert(u) }
            }
        } else {
            let r = await search.living("refine", ["uuids": uuids, "text": what])
            hits = Set((r["hits"] as? [String]) ?? [])
        }
        let after = mode == "remove" ? uuids.filter { !hits.contains($0) } : uuids.filter { hits.contains($0) }
        guard after.count != uuids.count else { return nil }
        setAlbumSet(after)
        let gone = uuids.count - after.count
        let thing = kind == "frame" ? "with a white frame" : "matching “\(what)”"
        return mode == "remove" ? "Removed \(gone) \(gone == 1 ? "photo" : "photos") \(thing). \(after.count) left."
                                : "Kept the \(after.count) \(thing); set aside \(gone)."
    }

    /// Undo a refinement: the set goes back to how it was before it (later refinements are undone too).
    func undoSetStep(_ id: UUID) {
        guard let k = albumSteps.firstIndex(where: { $0.id == id }) else { return }
        let undone = Array(albumSteps[k...])
        setAlbumSet(albumSteps[k].before)
        albumSteps.removeSubrange(k...)
        chat.clearUndo(Set(undone.map(\.id)))
        chat.note(user: nil, reply: "Undone: \(undone.map(\.label).joined(separator: " · ")) Those photos are back.")
        if let a = currentAlbumID {
            Task { for s in undone { if let f = s.filterID { await search.living("album_filters", ["album_id": a, "remove_id": f]) } } }
        }
    }

    /// After a new Find: re-apply the filters you kept for this album, each one undoable.
    private func reapplyAlbumFilters() async {
        guard let a = currentAlbumID else { return }
        let r = await search.living("album_filters", ["album_id": a])
        for f in (r["filters"] as? [[String: Any]]) ?? [] {
            guard let mode = f["mode"] as? String, let what = f["what"] as? String else { continue }
            let before = albumSuggestions.map(\.uuid)
            if let label = await applySetFilter(mode: mode, what: what, kind: (f["kind"] as? String) ?? "content", to: before) {
                let step = SetStep(label: "Your filter: " + label, before: before, filterID: f["id"] as? String)
                albumSteps.append(step)
                chat.note(user: nil, reply: step.label, undoStep: step.id)
            }
        }
    }

    /// The panel's Add button: adds what's still ticked to the open album; what you unticked teaches it.
    func addSuggestionsToAlbum() {
        guard let id = albumPlanID, let store else { return }
        // only what you've looked at (the first `albumShown`): the rest stay for next time
        let seen = albumSuggestions.prefix(albumShown).map(\.uuid)
        store.setPlanItems(id, kept: seen.compactMap { albumItems[$0] })
        guard let p = store.plan(id: id) else { return }
        apply(p)
    }
    @ObservationIgnored var descriptionFocused = false
    var albumSuggestion: String? { albumContext["suggestion"] as? String }

    /// Tab in an empty "What belongs in it?" field takes the suggestion.
    func acceptAlbumSuggestion() -> Bool {
        guard albumDescription.isEmpty, let s = albumSuggestion, !s.isEmpty else { return false }
        albumDescription = s
        return true
    }

    var currentAlbumID: String? { if case .photosAlbum(let id) = source { return id }; return nil }

    /// The album a plan adds to, if it adds to one you already have, named as it is in Photos (the title a plan
    /// carries comes from Claude or esoji and could name a different album). A proposed plan whose rule has an album
    /// always counts, since that's where Apply adds its photos.
    func targetAlbum(_ plan: Plan) -> Rule? {
        guard let rid = plan.ruleID, var r = rules.first(where: { $0.id == rid }) ?? store?.rule(id: rid), let id = r.albumLocalID,
              plan.status == .proposed || r.likeAlbum || plan.title.hasPrefix("Add to ") || plan.title.hasPrefix("New for ") else { return nil }
        if let real = PhotoLibrary.shared.albumTitle(id) { r.title = real }
        return r
    }

    /// The plan's headline. Additions to an album you have always show that album's name in Photos.
    func planTitle(_ plan: Plan) -> String {
        guard let t = targetAlbum(plan) else { return plan.title }
        return plan.title.hasPrefix("New for ") ? "New for \(t.title)" : "Add to \(t.title)"
    }

    /// Album mode: photos that belong in the open album (like its photos, and your description if you gave one).
    func findPhotosForAlbum() {
        guard let id = currentAlbumID, !findingForAlbum else { return }
        let title = albumTitle ?? "Album"
        let desc = albumDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        findingForAlbum = true
        Task {
            defer { findingForAlbum = false }
            if desc != ((albumContext["description"] as? String) ?? "") {
                await search.living("describe_album", ["album_id": id, "title": title, "description": desc])
                albumContext["description"] = desc
            }
            let r = await search.living("like_album", ["album_id": id, "title": title])
            refreshSidebar()
            if let e = r["error"] as? String { toast = Toast(text: e, planID: nil); return }
            if let pid = r["plan"] as? Int, (r["count"] as? Int ?? 0) > 0 {
                showAlbumSuggestions(pid)
                await reapplyAlbumFilters()
            } else {
                albumPlanID = nil; albumSuggestions = []
                toast = Toast(text: "Nothing new looks like it belongs in “\(title)”.", planID: nil)
            }
        }
    }

    private func loadAlbumContext(_ id: String, members: [String]) {
        let title = albumTitle ?? "Album"
        albumContext = [:]
        Task {
            await search.living("snapshot_album", ["album_id": id, "title": title, "members": members])
            let c = await search.living("album_context", ["album_id": id, "title": title])
            guard currentAlbumID == id else { return }
            albumContext = c
            albumDescription = (c["description"] as? String) ?? ""
            if let r = rules.first(where: { $0.albumLocalID == id }), let pid = r.pendingPlanID { showAlbumSuggestions(pid) }
            else { albumPlanID = nil; albumSuggestions = [] }
        }
    }

    /// Suggested albums in the gallery: newest first.
    var albumPlans: [Plan] {
        plans.filter { $0.kind == .album && (albumFilter == "review" ? $0.status == .proposed : $0.status == .applied) }
    }

    func loadPhotosAlbums() { photosAlbums = PhotoLibrary.shared.userAlbums() }

    func openPhotosAlbum(_ a: PhotosAlbum) { albumTitle = a.title; select(.photosAlbum(a.id)) }

    /// Create straight from a card: everything in the suggestion, nothing unticked.
    func createFromCard(_ p: Plan) {
        unticked = []
        apply(p)
    }

    /// The + next to Suggested Albums: adds the next batch (about 10) it hasn't suggested before.
    func suggestMoreAlbums(_ kind: String, text: String? = nil) {
        guard !suggestingAlbums else { return }
        suggestingAlbums = true
        albumFilter = "review"
        pendingSuggestions = kind == "prompt" ? 1 : 6
        Task {
            // a described album is planned by the assistant when it's on; otherwise by the quick understanding alone
            let r = await search.suggestAlbums(kind, text: text, planner: effectivePlanner == "assistant" ? "assistant" : "off")
            suggestingAlbums = false
            pendingSuggestions = 0
            if kind == "prompt", r.error == nil { albumPrompt = "" }
            refreshSidebar()
            if let e = r.error { toast = Toast(text: "Couldn't suggest albums: \(e)", planID: nil); return }
            toast = Toast(text: r.made.isEmpty ? "No new albums to suggest there."
                                               : "\(r.made.count) new: " + r.made.prefix(3).joined(separator: ", ") + (r.made.count > 3 ? "…" : ""),
                          planID: nil)
        }
    }

    /// Lets Claude look at the library's metadata and propose albums (it can only propose; you apply).
    func askForAlbumIdeas() {
        showChat = true
        albumsTalkToAssistant = true
        sendChat("Suggest 5 albums I'd enjoy that aren't in Suggested Albums yet: look at my trips, people, seasons and the things I photograph most. Make each one as a plan, a living album when it's about what's in the photos.")
    }

    // MARK: Remove a Person

    var removePeople: [PersonCard] = []
    var removeTarget: String?                       // the person chosen (a name, or "the person you picked")
    var removeBuckets: [String: [String]] = [:]     // alone, with_you, group, maybe (named) or matches (picked)
    var removeBucket = "alone"
    var removeShown = 25                             // reviewed 25 at a time
    var removeCandidates: [Asset] = []               // "describe them": photos to tick
    var removePicked: Set<String> = []
    var removeBusy = false
    var removeAsk = ""
    /// Goes up when "Someone else" is clicked: the panel opens (if hidden), focuses its field and highlights it.
    var removeAskFocus = 0
    func describeSomeoneElse() {
        showChat = true
        removeAskFocus += 1
    }
    var removeMessage: String?

    var removeVisible: [Asset] {
        store?.assets(uuids: Array((removeBuckets[removeBucket] ?? []).prefix(removeShown))) ?? []
    }
    /// What Hide / Delete act on: the photos you've seen in this tab that are still ticked.
    var removeActionable: [String] { removeVisible.map(\.uuid).filter { !unticked.contains($0) } }

    func loadRemovePeople() {
        Task {
            let r = await search.people("everyone")
            removePeople = ((r["people"] as? [[String: Any]]) ?? []).compactMap { p in
                guard let n = p["name"] as? String, let c = p["cover"] as? String else { return nil }
                return PersonCard(name: n, count: (p["count"] as? Int) ?? 0, cover: c, pet: (p["pet"] as? Bool) ?? false)
            }
        }
    }

    func choosePerson(_ name: String) {
        removeBusy = true
        removeMessage = nil
        Task {
            defer { removeBusy = false }
            let r = await search.people("photos_of", ["name": name])
            var b: [String: [String]] = [:]
            for k in ["alone", "with_you", "group", "maybe"] { b[k] = (r["\(k)"] as? [String]) ?? [] }
            removeBuckets = b
            removeTarget = name
            setRemoveBucket(["alone", "with_you", "group", "maybe"].first { !(b[$0] ?? []).isEmpty } ?? "alone")
        }
    }

    /// Group photos and "possibly them" start unticked: you may want to keep shared moments, and matches can be wrong.
    func setRemoveBucket(_ k: String) {
        removeBucket = k
        removeShown = 25
        unticked = (k == "group" || k == "maybe") ? Set(removeBuckets[k] ?? []) : []
    }

    /// The chat panel's question: a name it knows opens that person; anything else is a description.
    func askWhoToRemove() {
        let q = removeAsk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if let p = removePeople.first(where: { $0.name.lowercased() == q.lowercased() || $0.name.lowercased().hasPrefix(q.lowercased() + " ")
                                                || $0.name.split(separator: " ").first.map { String($0).lowercased() == q.lowercased() } == true }) {
            removeCandidates = []; choosePerson(p.name); return
        }
        removeBusy = true
        Task {
            defer { removeBusy = false }
            let r = await search.people("candidates", ["text": q])
            removeCandidates = store?.assets(uuids: (r["uuids"] as? [String]) ?? []) ?? []
            removePicked = []
            removeMessage = removeCandidates.isEmpty ? "Nothing fits that yet. Try other words." : nil
        }
    }

    func togglePicked(_ u: String) { if removePicked.contains(u) { removePicked.remove(u) } else { removePicked.insert(u) } }

    /// From the photos you ticked, rank every face esoji found by how closely it matches theirs.
    func findPickedPerson() {
        let ex = Array(removePicked)
        guard !ex.isEmpty else { return }
        removeBusy = true
        Task {
            defer { removeBusy = false }
            let r = await search.people("face_matches", ["examples": ex])
            let us = (r["uuids"] as? [String]) ?? []
            if us.count <= ex.count, let note = r["note"] as? String { removeMessage = note }
            removeBuckets = ["matches": us]
            removeTarget = "the person you picked"
            removeCandidates = []
            setRemoveBucket("matches")
        }
    }

    func leaveRemoveTarget() { removeTarget = nil; removeBuckets = [:]; unticked = []; removeCandidates = []; removeAsk = "" }

    private func dropFromRemove(_ us: [String]) {
        let gone = Set(us)
        for k in removeBuckets.keys { removeBuckets[k]?.removeAll { gone.contains($0) } }
        unticked.subtract(gone)
    }

    /// Hide: reversible (Photos' Hidden album). Undo from the message that follows.
    /// Hide (grid, selection bar): Photos' Hidden album, like Hide in Photos. Gone from your library, Memories and
    /// widgets, and from esoji's index with everything it learned from them; Undo on the toast brings them back.
    func hidePhotos(_ us: [String]) {
        guard !us.isEmpty else { return }
        Task {
            do {
                let n = try await PhotoLibrary.shared.setHidden(us, true)
                await forgetEverywhere(us)
                AppLog.write("hid \(n) photos")
                toast = Toast(text: "Hid \(n) \(n == 1 ? "photo" : "photos"). They're in Photos' Hidden album.", planID: nil, unhide: us)
            } catch {
                toast = Toast(text: "Photos didn't hide them: \(error.localizedDescription)", planID: nil)
            }
        }
    }

    /// After Photos hid or deleted these: everything esoji knows about them goes. The index row and everything
    /// derived from it (embeddings, captions, text read, video moments, faces, feedback, pairs, chat sets, views and
    /// proposals: index.forget, which also has the worker and the chat's tools drop them from memory), thumbnails in
    /// memory and any waiting on disk to be understood, and every list on screen.
    func forgetEverywhere(_ us: [String]) async {
        _ = await search.duplicates("forget", ["uuids": us])
        for u in us {
            for ext in ["jpg", "tmp"] { try? FileManager.default.removeItem(at: Paths.thumbsForEmbedding.appendingPathComponent("\(u).\(ext)")) }
        }
        ThumbCache.shared.forget(us)
        let gone = Set(us)
        if let v = viewer, gone.contains(v.uuid) {         // the viewer moves on to the next photo still here
            let list = shown
            let i = list.firstIndex { $0.uuid == v.uuid } ?? 0
            viewer = list[i...].dropFirst().first { !gone.contains($0.uuid) } ?? list[..<i].last { !gone.contains($0.uuid) }
        }
        assets.removeAll { gone.contains($0.uuid) }
        albumSuggestions.removeAll { gone.contains($0.uuid) }
        like.forget(gone)
        selection.subtract(gone)
        dropFromRemove(us)
        refreshSidebar()
        if source == .duplicates { loadDuplicates() }
    }

    func hideRemoveSelection() {
        let us = removeActionable
        guard !us.isEmpty else { return }
        removeBusy = true
        Task {
            defer { removeBusy = false }
            do {
                let n = try await PhotoLibrary.shared.setHidden(us, true)
                await forgetEverywhere(us)
                AppLog.write("remove a person: hid \(n) photos")
                toast = Toast(text: "Hid \(n) \(n == 1 ? "photo" : "photos"). They're in Photos' Hidden album.", planID: nil, unhide: us)
            } catch { removeMessage = "Photos didn't hide them: \(error.localizedDescription)" }
        }
    }

    /// Delete: only with the proof of your mouse click on the dialog's Delete button; macOS confirms again.
    func deleteRemoveSelection(_ us: [String], confirmation: HumanDeleteConfirmation) {
        removeBusy = true
        Task {
            defer { removeBusy = false }
            do {
                let n = try await PhotoLibrary.shared.deletePhotos(us, confirmation: confirmation)
                await forgetEverywhere(us)
                AppLog.write("remove a person: deleted \(n) photos")
                toast = Toast(text: "Deleted \(n) \(n == 1 ? "photo" : "photos"). They're in Recently Deleted for 30 days.", planID: nil)
            } catch {
                removeMessage = (error as NSError).code == 3072 ? "Cancelled. Nothing was deleted." : "Photos didn't delete them: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Duplicates

    func loadDuplicates() {
        dupLoading = true
        let kind = dupKind
        Task {
            let r = await search.duplicates("find", ["kind": kind])
            guard dupKind == kind else { return }
            dupLoading = false
            dupCounts = (r["counts"] as? [String: Int]) ?? [:]
            let only = dupFilter
            dupGroups = ((r["groups"] as? [[String: Any]]) ?? []).compactMap { g in
                guard let us = g["uuids"] as? [String], let k = g["keep"] as? String else { return nil }
                if let only, only.isDisjoint(with: us) { return nil }
                return DupGroup(uuids: us, keep: k, kind: (g["kind"] as? String) ?? kind,
                                created: (g["created"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
            }
            if let e = r["error"] as? String { dupMessage = e }
        }
    }

    /// The numbers on the Duplicates and Similar tabs, without replacing the groups on screen (and the keepers chosen in them).
    private func refreshDuplicateCounts() {
        let kind = dupKind
        Task {
            let r = await search.duplicates("find", ["kind": kind, "limit": 0])
            if let c = r["counts"] as? [String: Int], dupKind == kind { dupCounts = c }
        }
    }

    func setDupKind(_ k: String) { dupKind = k; dupGroups = []; loadDuplicates() }

    /// Click: keep just this one. ⌘-click: keep this one too (or stop keeping it). ⌘-clicking the last kept copy
    /// keeps none: merging that group deletes every copy (the confirmation says so).
    func chooseKeeper(_ group: DupGroup, _ uuid: String, adding: Bool = false) {
        guard let i = dupGroups.firstIndex(where: { $0.id == group.id }) else { return }
        var g = dupGroups[i]
        if !adding {
            g.keep = uuid; g.alsoKeep = []
        } else if uuid == g.keep {
            g.keep = g.alsoKeep.first                                       // the first pick moves on, or none is kept
            if let next = g.keep { g.alsoKeep.remove(next) }
        } else if g.alsoKeep.contains(uuid) {
            g.alsoKeep.remove(uuid)
        } else if g.keep == nil {
            g.keep = uuid
        } else {
            g.alsoKeep.insert(uuid)
        }
        dupGroups[i] = g
    }

    /// Keep none of this group: merging it deletes every copy.
    func keepNone(_ group: DupGroup) {
        guard let i = dupGroups.firstIndex(where: { $0.id == group.id }) else { return }
        dupGroups[i].keep = nil
        dupGroups[i].alsoKeep = []
    }

    func notDuplicates(_ group: DupGroup) {
        dupGroups.removeAll { $0.id == group.id }
        Task { _ = await search.duplicates("dismiss", ["uuids": group.uuids]) }
    }

    /// Photos that will go if these groups are merged.
    func removable(_ groups: [DupGroup]) -> Int { groups.reduce(0) { $0 + $1.toDelete.count } }

    /// After you confirm: keeper gets hearts and albums, the rest are deleted (macOS asks again; Recently Deleted keeps them 30 days).
    func merge(_ groups: [DupGroup], confirmation: HumanDeleteConfirmation) {
        guard !groups.isEmpty, !dupBusy else { return }
        dupBusy = true
        dupMessage = nil
        Task {
            defer { dupBusy = false }
            let merges = groups.filter { !$0.toDelete.isEmpty }.map { g in (keep: g.keep, remove: g.toDelete) }
            // PhotoKit handles a few hundred at a time comfortably; macOS asks once per batch. A later batch can be
            // cancelled or fail after earlier ones went through, so what really was deleted is kept as it happens.
            var gone: [String] = [], hearted = 0, albums = 0
            var failure: Error?
            for i in stride(from: 0, to: merges.count, by: 400) {
                do {
                    let r = try await PhotoLibrary.shared.mergeAndDelete(Array(merges[i..<min(i + 400, merges.count)]), confirmation: confirmation)
                    gone += r.removed; hearted += r.hearted; albums += r.albumAdds
                } catch { failure = error; break }
            }
            let deleted = gone.count
            if deleted > 0 {
                AppLog.write("duplicates: deleted \(deleted) photos")
                _ = await search.duplicates("forget", ["uuids": gone])      // only the ones Photos deleted
                var parts = ["Deleted \(deleted) \(deleted == 1 ? "copy" : "copies")"]
                if hearted > 0 { parts.append("moved \(hearted) \(hearted == 1 ? "favorite" : "favorites")") }
                if albums > 0 { parts.append("kept \(albums) album \(albums == 1 ? "spot" : "spots")") }
                toast = Toast(text: parts.joined(separator: " · ") + ". They're in Recently Deleted for 30 days.", planID: nil)
                refreshSidebar()
            }
            if let failure {
                let cancelled = (failure as NSError).code == 3072
                if deleted == 0 {
                    dupMessage = cancelled ? "Cancelled. Nothing was deleted." : "Photos didn't delete them: \(failure.localizedDescription)"
                } else {
                    let done = "\(deleted) \(deleted == 1 ? "copy was" : "copies were") already deleted (they're in Recently Deleted for 30 days)"
                    dupMessage = cancelled ? "Cancelled. \(done); the rest were left alone."
                                           : "Photos stopped partway: \(done). \(failure.localizedDescription)"
                }
            }
            if deleted > 0 {
                // Groups that lost a photo leave the list; the ones still waiting keep the keepers you chose.
                let lost = Set(gone)
                dupGroups.removeAll { !lost.isDisjoint(with: $0.uuids) }
                if dupGroups.isEmpty { loadDuplicates() } else { refreshDuplicateCounts() }     // empty: fetch any further groups
            } else if failure == nil {
                dupMessage = "Nothing was deleted: these photos have changed in Photos since the list was made."
                loadDuplicates()
            }
        }
    }

    // MARK: This or that

    /// Your hearts and the share with people in them, for the note that offers This or That (TeachTasteNote).
    func heartsMix() -> (hearts: Int, peopleShare: Double)? { store?.heartsMix() }

    func startThisOrThat() {
        guard !showPairs else { return }
        pairSession = UUID()
        pairAnswersThisSession = 0
        pairTrainingAnswers = 0
        showPairs = true
        skipPair()
    }

    func pick(_ index: Int) {
        guard let p = pair, p.count == 2, p.indices.contains(index) else { return }
        savePairFeedback("pick", ["winner": p[index], "loser": p[1 - index]])
    }

    func approvePair() {
        guard let pair, pair.count == 2 else { return }
        savePairFeedback("approve_pair", ["uuids": pair])
    }

    func rejectPair() {
        guard let pair, pair.count == 2 else { return }
        savePairFeedback("reject", ["uuids": pair, "context": "hearts"], rejected: true)
    }

    private func savePairFeedback(_ action: String, _ args: [String: Any], rejected: Bool = false) {
        guard let pair, !loadingPair else { return }
        let session = pairSession
        beginPairRequest()
        Task {
            let result = await search.living(action, args)
            guard result["ok"] as? Bool == true else {
                if session == pairSession { restorePair(pair) }
                return
            }
            pairFeedbackSaved += 1
            if rejected, source == .best {
                assets.removeAll { pair.contains($0.uuid) }
                selection.subtract(pair)
                reload()
            }
            guard session == pairSession else {
                if !rejected { reindex(embed: false) }
                return
            }
            pairAnswersThisSession += 1
            if !rejected {
                pairTrainingAnswers += 1
                if pairTrainingAnswers % 25 == 0 { reindex(embed: false) }
            }
            refreshSidebar()
            await loadPair(in: session)
        }
    }

    func skipPair() {
        guard showPairs, !loadingPair else { return }
        let session = pairSession
        beginPairRequest()
        Task { await loadPair(in: session) }
    }

    private func beginPairRequest() {
        loadingPair = true
        pairError = nil
        pair = nil
    }

    private func restorePair(_ photos: [String]) {
        loadingPair = false
        pair = photos
        pairError = "Couldn’t save your feedback. Try again."
    }

    private func loadPair(in session: UUID) async {
        guard session == pairSession else { return }
        let result = await search.living("next_pair")
        guard session == pairSession else { return }
        pair = result["pair"] as? [String]
        loadingPair = false
        if result["error"] != nil { pairError = "Couldn’t load the next pair." }
    }

    func endThisOrThat() {
        guard showPairs else { return }
        showPairs = false
        pairSession = UUID()
        pair = nil
        loadingPair = false
        if pairTrainingAnswers > 0 { reindex(embed: false) }
    }

    // MARK: Chat writes (views and plans appear in the index)

    private func checkForChatWrites() {
        guard let store else { return }
        let v = store.db.dataVersion
        guard v != lastDataVersion else { return }
        lastDataVersion = v
        refreshSidebar()
        // A new plan always opens for review. A set shown right after it (the same answer) does not take its place.
        if let newest = store.plans(limit: 1).first, newest.id > knownPlanID {
            knownPlanID = newest.id
            lastPlanOpened = Date()
            if let album = currentAlbumID, let rid = newest.ruleID, store.rule(id: rid)?.albumLocalID == album {
                showAlbumSuggestions(newest.id)       // stays in the album; the side panel shows them
            } else {
                select(.plan(newest.id))
            }
        }
        if let view = views.first, view.id > knownViewID {
            knownViewID = view.id
            chat.attach(view: view.id)
            if Date().timeIntervalSince(lastPlanOpened) > 90 { select(.view(view.id)) }
        }
    }

    /// The conversation a page belongs to: a chat, or one of the sets it showed.
    var chatForSource: SavedChat? {
        switch source {
        case .chat(let s): return chat.recent.first { $0.session == s }
        case .view(let id): return chat.recent.first { $0.views.contains(id) }
        default: return nil
        }
    }

    func refreshSidebar() {
        guard let store else { return }
        views = store.views()
        plans = store.plans().filter { $0.ruleID == nil || $0.status != .proposed || !$0.title.hasPrefix("New for ") }
        rules = store.rules()
        like.saved = store.savedSets()
        stats = store.stats()
    }

    func sendChat(_ text: String) {
        if text.hasPrefix("/") { chat.send(text) { _ in }; return }        // /compact, /clear
        if currentAlbumID != nil, !albumSuggestions.isEmpty, refineAlbumSet(text) { return }
        var context: String?
        let conv = chat.conv
        // Unless names may be shared, People names in your words and in the context go as this conversation's
        // aliases (PERSON_A); the panel shows them as names again (ChatService.shown). Apple Intelligence runs on this
        // Mac, so its conversations keep real names (and only those: a conversation never moves to another assistant).
        let onDevice = CloudPolicy.provider == .apple && (chat.openSession == nil || chat.provider == .apple)
        let outgoing: (String) -> String = { [weak self] s in
            CloudPolicy.names || onDevice ? s : (self?.store?.aliasText(conv: conv, s) ?? "")
        }
        if let id = currentAlbumID, let store {
            let t = albumTitle ?? "Album"
            let handle = store.albumHandle(conv: conv, albumID: id)      // Claude never sees the album's id
            let about = [(albumContext["description"] as? String).map { "the user describes it as: \($0)" },
                         (albumContext["inferred"] as? String).map { "inferred from its photos: \($0)" }]
                .compactMap { $0 }.joined(separator: "; ")
            context = outgoing("The user is looking at their Photos album “\(t)” (album \(handle), \(assets.count) photos\(about.isEmpty ? "" : "; " + about)). Unless they say otherwise, they want photos added to this album: use suggest_for_album, or search and then plan_add_to_album, with album \(handle). Never create a new album for this.")
        } else if source == .albums {
            context = "The user is on Suggested Albums. Unless they say otherwise, they want new album ideas: make each one as a plan (a living album when it's about what's in the photos). Don't repeat albums already suggested."
        }
        chat.send(text, context: context, outbound: outgoing(text)) { [weak self] _ in self?.checkForChatWrites() }
    }

    /// What the panel shows for this conversation's handles: People names, and album names for album handles.
    func handleNames(conv: String) -> [String: String] {
        guard let store else { return [:] }
        func title(_ id: String) -> String? {
            func find(_ xs: [PhotosAlbum]) -> String? {
                for x in xs { if x.id == id { return x.title }; if let t = find(x.children ?? []) { return t } }
                return nil
            }
            return find(photosAlbums) ?? (currentAlbumID == id ? albumTitle : nil)
        }
        var out: [String: String] = [:]
        for (h, v) in store.handles(conv: conv) { out[h] = v.kind == "person" ? v.value : "“\(title(v.value) ?? "your album")”" }
        return out
    }

    @ObservationIgnored private var namingChats = false

    /// Saved chats without a name get one from the assistant in the background (at launch, and after New Chat), from the
    /// first thing you asked, with People names as that chat's aliases. Only with the assistant on; at most 10 at a time.
    func nameUnnamedChats() {
        let onDevice = CloudPolicy.provider == .apple       // names made on this Mac, from the words as typed
        guard CloudPolicy.allowed || onDevice, !namingChats, let store else { return }
        let todo = Array(ChatArchive.all().filter { $0.name == nil && $0.session != chat.openSession }.prefix(10))
        guard !todo.isEmpty else { return }
        namingChats = true
        Task {
            defer { namingChats = false }
            for c in todo {
                guard CloudPolicy.allowed || onDevice, let first = c.lines.first(where: { $0.role == "user" })?.text else { continue }
                if onDevice {
                    guard let title = await OnDeviceChat.title(for: first), var fresh = ChatArchive.load(c.session), fresh.name == nil else { continue }
                    fresh.name = title
                    ChatArchive.save(fresh)
                    chat.refreshRecent()
                    continue
                }
                let conv = c.conv ?? UUID().uuidString          // older chats had no aliases: a throwaway set
                let words = CloudPolicy.names ? first : store.aliasText(conv: conv, first)
                guard let t = await search.chatTitle(words) else { continue }
                var title = t
                for (h, v) in store.handles(conv: conv) where v.kind == "person" { title = title.replacingOccurrences(of: h, with: v.value) }
                if c.conv == nil { store.deleteChatHandles(conv: conv) }
                guard var fresh = ChatArchive.load(c.session), fresh.name == nil else { continue }
                fresh.name = title
                ChatArchive.save(fresh)
                chat.refreshRecent()
            }
        }
    }

    /// New Chat: this conversation stays in Recent Chats (and gets its name if it hasn't one yet).
    /// New Chat was pressed: the empty chat shows in Recent Chats until its first message makes it a real one.
    var newChatPending = false

    func newChat() {
        newChatPending = true
        Task {
            await chat.reset(keep: true)
            showChat = true
            nameUnnamedChats()
        }
    }

    /// Delete Chat Transcripts: the handles and aliases of every conversation go too.
    func forgetChatHandles() { store?.deleteChatHandles() }

    /// What's waiting for "Delete?" confirmation in the sidebar.
    enum ChatDeletion: Identifiable, Equatable {
        case chat(session: String, title: String), view(id: Int, title: String), all
        var id: String {
            switch self {
            case .chat(let s, _): "chat:\(s)"
            case .view(let i, _): "view:\(i)"
            case .all: "all"
            }
        }
    }
    var confirmChatDeletion: ChatDeletion?

    /// Off a chat (or one of its sets) that's going away.
    private func leaveIfShowing(chat session: String?, views ids: [Int]) {
        switch source {
        case .chat(let s) where s == session: select(.all)
        case .view(let id) where ids.contains(id): select(.all)
        default: break
        }
    }

    /// Delete Chat: the conversation, its transcript, its handles and the sets of photos it showed.
    func deleteChat(_ session: String) {
        let sets = chat.recent.first { $0.session == session }?.views ?? []
        leaveIfShowing(chat: session, views: sets)
        Task {
            await chat.delete(session: session)
            store?.deleteViews(sets)
            refreshSidebar()
        }
    }

    /// An older set of photos from the chat (from before conversations were kept).
    func deleteView(_ id: Int) {
        leaveIfShowing(chat: nil, views: [id])
        store?.deleteViews([id])
        refreshSidebar()
    }

    /// Delete All Chats: every conversation, transcript, handle and set of photos the chat showed.
    func deleteAllChats() async -> [String] {
        if case .chat = source { select(.all) } else if case .view = source { select(.all) }
        await chat.reset()                      // the open chat's Claude process has exited
        let left = await Task.detached { ChatHistory.eraseAll() }.value
        chat.refreshRecent()
        store?.deleteChatHandles()
        store?.deleteViews(nil)
        refreshSidebar()
        newChatPending = false
        return left
    }

    /// Forget Search History: the search box reads the same words afresh next time.
    func forgetSearchHistory() {
        store?.forgetSearchHistory()
        searchRemembered = nil
    }

    // MARK: Hearts and plans

    func toggleHeart(_ a: Asset) {
        Task {
            do {
                try await PhotoLibrary.shared.setHeart(a.uuid, !a.favorite)
                store?.setFavorite([a.uuid], !a.favorite)
                reloadKeepingViewer()
            } catch { planError = error.localizedDescription }
        }
    }

    private func reloadKeepingViewer() {
        let v = viewer?.uuid
        reload()
        if let v { viewer = assets.first { $0.uuid == v } }
        refreshSidebar()
    }

    func toggleTick(_ uuid: String) {
        if unticked.contains(uuid) { unticked.remove(uuid) } else { unticked.insert(uuid) }
    }

    // MARK: Selection

    /// Click: select one. ⌘-click: add or remove. ⇧-click: select the range from the last click.
    func click(_ uuid: String) {
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) {
            if selection.contains(uuid) { selection.remove(uuid) } else { selection.insert(uuid) }
            selectionAnchor = uuid
        } else if mods.contains(.shift), let anchor = selectionAnchor,
                  let i = shown.firstIndex(where: { $0.uuid == anchor }), let j = shown.firstIndex(where: { $0.uuid == uuid }) {
            selection.formUnion(shown[min(i, j)...max(i, j)].map(\.uuid))
        } else {
            selection = [uuid]
            selectionAnchor = uuid
        }
    }

    func selectAll() { selection = Set(shown.map(\.uuid)); selectionAnchor = shown.first?.uuid }

    /// ⌘A and Esc act on the grid unless you're typing (search, chat, lens description).
    private func installKeyboard() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 48, e.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
               let self, self.descriptionFocused, self.acceptAlbumSuggestion() { return nil }   // Tab accepts the suggestion
            guard let self, NSApp.keyWindow?.firstResponder as? NSText == nil, self.viewer == nil else { return e }
            if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, e.charactersIgnoringModifiers == "a",
               self.currentPlan == nil, !self.shown.isEmpty {
                self.selectAll(); return nil
            }
            if e.keyCode == 53, !self.selection.isEmpty { self.selection = []; return nil }   // Esc
            return e
        }
    }

    /// Hearts what you selected. You chose them, so it applies straight away, journaled like a plan so Undo works.
    func heartSelection() {
        guard let store else { return }
        let picks = shown.filter { selection.contains($0.uuid) && !$0.favorite }
        guard !picks.isEmpty else { return }
        let items = picks.map { PlanItem(uuid: $0.uuid, confidence: 1, reason: "You selected it") }
        guard let id = store.createPlan(kind: .hearts, title: "Favorites · \(picks.count) selected", items: items,
                                        summary: "Photos you selected in \(source.title).") else { return }
        knownPlanID = id
        applying = true
        Task {
            defer { applying = false }
            do {
                let payload = try await PhotoLibrary.shared.applyHearts(uuids: picks.map(\.uuid))
                store.setFavorite(picks.map(\.uuid), true)
                try store.addJournal(plan: id, payload)
                store.setStatus(plan: id, .applied)
                selection = []
                toast = Toast(text: "Favorited \(picks.count) \(picks.count == 1 ? "photo" : "photos")", planID: id)
                refreshSidebar()
                reload()
            } catch {
                store.setStatus(plan: id, .discarded)
                toast = Toast(text: "Photos didn't accept the favorites: \(error.localizedDescription)", planID: nil)
            }
        }
    }

    func undoToast() {
        if let us = toast?.unhide {
            Task {
                let n = (try? await PhotoLibrary.shared.setHidden(us, false)) ?? 0
                toast = Toast(text: "\(n) \(n == 1 ? "photo is" : "photos are") back in your library", planID: nil)
                reindex(embed: true)
            }
            return
        }
        guard let id = toast?.planID, let p = store?.plan(id: id) else { toast = nil; return }
        undo(p)
        toast = Toast(text: p.kind == .album ? "Album removed from Photos" : "Favorites undone", planID: nil)
    }

    func apply(_ plan: Plan) {
        guard let store, plan.status == .proposed else { return }
        let keep = plan.items.map(\.uuid).filter { !unticked.contains($0) }
        guard !keep.isEmpty else { planError = "Nothing ticked."; return }
        applying = true
        planError = nil
        Task {
            defer { applying = false }
            do {
                let folderID = try? store.db.query("SELECT v FROM meta WHERE k = 'library_folder'").first?.string("v")
                let payload: IndexStore.JournalPayload
                switch plan.kind {
                case .album:
                    let rule = plan.ruleID.flatMap { store.rule(id: $0) }
                    payload = try await PhotoLibrary.shared.applyAlbum(title: rule?.title ?? plan.title, uuids: keep,
                                                                       folderID: folderID ?? nil, existingAlbumID: rule?.albumLocalID)
                    if let rid = plan.ruleID, rule?.albumLocalID == nil, let a = payload.albumLocalID { store.setRuleAlbum(rid, albumLocalID: a) }
                case .hearts:
                    payload = try await PhotoLibrary.shared.applyHearts(uuids: keep)
                    store.setFavorite(keep, true)
                }
                if let f = payload.folderLocalID { try? store.db.run("INSERT OR REPLACE INTO meta(k, v) VALUES ('library_folder', ?)", f) }
                try store.addJournal(plan: plan.id, payload)
                store.setStatus(plan: plan.id, .applied)
                // what you kept and unticked teaches the album (or the suggestions) this plan came from
                let rejected = plan.items.map(\.uuid).filter { unticked.contains($0) }
                await search.living("review", ["plan_id": plan.id, "kept": keep, "rejected": rejected])
                if plan.kind == .album {
                    let into = targetAlbum(plan)
                    toast = Toast(text: into != nil ? "Added \(keep.count) to “\(into!.title)”" : "Created “\(plan.title)” in Photos", planID: plan.id)
                    loadPhotosAlbums()
                    if plan.id == albumPlanID { albumPlanID = nil; albumSuggestions = [] }
                }
                refreshSidebar()
                reload()
            } catch {
                planError = "Photos did not accept the change: \(error.localizedDescription)"
            }
        }
    }

    func undo(_ plan: Plan) {
        guard let store, let j = store.lastJournal(plan: plan.id) else { return }
        applying = true
        Task {
            defer { applying = false }
            do {
                try await PhotoLibrary.shared.undo(j.payload)
                for (u, was) in j.payload.heartsBefore { store.setFavorite([u], was) }
                store.markUndone(journal: j.id)
                store.setStatus(plan: plan.id, .undone)
                refreshSidebar()
                reload()
            } catch {
                planError = "Undo failed: \(error.localizedDescription)"
            }
        }
    }

    func discard(_ plan: Plan) {
        store?.setStatus(plan: plan.id, .discarded)
        refreshSidebar()
        if source != .albums { select(plan.kind == .album ? .albums : .all) }
    }

    /// About 5% of the period's photos, as the PRD suggests, and never more than the suggestions on screen.
    var suggestedBatchSize: Int {
        guard source == .best else { return 0 }
        let cap = max(10, Int(Double(store?.photoCount() ?? 0) * 0.05))
        return min(cap, assets.count)
    }

    /// Turns the top suggestions into a hearts plan: reviewed in the grid, applied with a button, undoable.
    func planSuggestedHearts() {
        guard let store, source == .best else { return }
        let n = suggestedBatchSize
        let picks = Array(assets.prefix(n))
        let basis = basedOnTitle          // a set or album chosen in Based on, instead of your hearts
        let items = picks.map { a in
            PlanItem(uuid: a.uuid, confidence: a.tastePct ?? 0.5,
                     reason: basis.map { "Looks like \($0)" } ?? "Best of its moment: beautiful, and stands out the way your favorites do")
        }
        let total = store.photoCount()
        let summary = basis.map { "The \(n) recent photos that look most like \($0): at most two per moment, from your last 6 months (\(total) photos)." }
            ?? "The \(n) most beautiful recent photos that stand out from their moments the way your favorites do: at most two per moment, from your last 6 months (\(total) photos)."
        let left = [LeftOut(reason: "other good photos, below the cap of about 5% of the period", count: max(0, assets.count - n)),
                    LeftOut(reason: "photos you already favorited", count: nil)]
        if let id = store.createPlan(kind: .hearts, title: "Favorites · \(basis.map { "Like \($0)" } ?? lensTitle) · last 6 months", items: items, summary: summary, leftOut: left) {
            knownPlanID = id
            refreshSidebar()
            select(.plan(id))
        }
    }

    func reason(for uuid: String) -> PlanItem? { currentPlan?.items.first { $0.uuid == uuid } }

    // MARK: Morning and Weekly esoji

    private func startDigests() {
        let d = DigestScheduler.shared
        d.onOpen = { [weak self] in self?.select(.digests) }
        d.onChange = { [weak self] in self?.refreshDigests() }
        d.reindex = { [weak self] in self?.reindex() }
        d.indexing = { [weak self] in
            guard let self else { return false }
            switch self.phase { case .idle, .finished, .failed: return false; default: return true }
        }
        d.start()
        refreshDigests()
    }

    func refreshDigests() {
        digests = store?.digests() ?? []
        if source == .digests, case let new = digests.filter({ $0.opened == nil }).map(\.id), !new.isEmpty {
            store?.markDigestsOpened(new)
            digests = store?.digests() ?? []
        }
    }

    /// Digests not opened yet that have something in them (the sidebar badge).
    var unopenedDigests: Int { digests.filter { $0.opened == nil && !$0.isEmpty }.count }

    private static let digestDay: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMd"); return f }()

    /// An open plan made from this section earlier, if it's still there and not discarded.
    func digestPlan(_ d: Digest, _ key: String) -> Plan? {
        guard let id = d.acted[key], let p = store?.plan(id: id), p.status != .discarded else { return nil }
        return p
    }

    /// Hearts from a digest become a hearts plan: reviewed in the grid, applied with a button, undoable.
    func reviewDigestHearts(_ d: Digest) {
        guard let store else { return }
        if let p = digestPlan(d, "hearts") { select(.plan(p.id)); return }
        let picks = store.assets(uuids: d.hearts).filter { !$0.favorite }
        guard !picks.isEmpty else { toast = Toast(text: "They're all favorites already.", planID: nil); return }
        let items = picks.map { PlanItem(uuid: $0.uuid, confidence: $0.tastePct ?? 0.5, reason: "One of the best new photos of its moment") }
        let day = Self.digestDay.string(from: d.date)
        let title = d.kind == "daily" ? "Morning esoji · \(day)" : "Best of the week · \(day)"
        let summary = d.kind == "daily" ? "The best new photos since the last Morning esoji, one or two per moment."
                                        : "The best photos of the week, one or two per moment."
        guard let id = store.createPlan(kind: .hearts, title: title, items: items, summary: summary) else { return }
        store.setDigestActed(d.id, "hearts", id)
        knownPlanID = id
        refreshSidebar()
        refreshDigests()
        select(.plan(id))
    }

    /// A suggested album or memory becomes an album plan; Create Album makes it in Photos.
    func reviewDigestAlbum(_ d: Digest, _ a: Digest.Album, memory: Bool) {
        guard let store else { return }
        if let p = digestPlan(d, a.key) { select(.plan(p.id)); return }
        let items = store.assets(uuids: a.uuids).map {
            PlanItem(uuid: $0.uuid, confidence: $0.tastePct ?? 0.5, reason: memory ? "One of your best shots of that day" : "Best of its moment on this trip")
        }
        guard !items.isEmpty else { return }
        let summary = memory ? "A memory: \(items.count) of your best shots of one moment."
                             : "Trip highlights: the best one or two shots of each moment, \(items.count) of \(a.total ?? items.count)."
        guard let id = store.createPlan(kind: .album, title: a.title, items: items, summary: summary,
                                        leftOut: memory ? [] : [LeftOut(reason: "near-duplicates and weaker shots of the same moments", count: max(0, (a.total ?? 0) - items.count))])
        else { return }
        store.setDigestActed(d.id, a.key, id)
        knownPlanID = id
        refreshSidebar()
        refreshDigests()
        select(.plan(id))
    }

    /// The Duplicates review, showing only this digest's groups. Deleting still needs the person's click on Delete.
    func reviewDigestDuplicates(_ d: Digest) {
        store?.setDigestActed(d.id, "duplicates", 1)
        refreshDigests()
        let kind = d.duplicates.contains { $0.kind == "duplicates" } ? "duplicates" : "similar"
        dupKind = kind
        dupGroups = []
        dupFilter = Set(d.duplicates.flatMap(\.uuids))       // kept by select(.duplicates)
        select(.duplicates)
    }

    func showAllDuplicates() { dupFilter = nil; dupGroups = []; loadDuplicates() }
}
