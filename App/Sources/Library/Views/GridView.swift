import SwiftUI

struct GridView: View {
    @Environment(AppState.self) private var state

    /// A chat that showed more than one set: step through them above the grid.
    private var showsHistory: Bool { (state.chatForSource?.views.count ?? 0) > 1 }

    var body: some View {
        let plan = state.currentPlan
        VStack(spacing: 0) {
            if case .search = state.source {
                RefineBanner()
            } else if showsHistory {
                ChatHistoryStrip()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Color.clear.frame(height: 0).id("top")
                        if IndexingBanner.showing(state) { IndexingBanner().padding(.horizontal, 20) }
                        if let plan { PlanHeader(plan: plan).padding(.horizontal, 20) }
                        if state.source == .best, state.basedOnTitle == nil {
                            TeachTasteNote()
                        } else if state.source == .bestVideos {
                            Text("Play a video to start at its best moment.")
                                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 12)
                        }
                        if case .search = state.source { SearchHeader().padding(.horizontal, 20) }
                        else if case .similar = state.source { SearchHeader().padding(.horizontal, 20) }
                        else if state.showingLikeThese { LikeHeader() }
                        else if case .rule(let id) = state.source, let r = state.rules.first(where: { $0.id == id }) {
                            ScreenIntro(icon: "rectangle.stack.badge.play", title: r.title,
                                        detail: r.status == "active" ? "A living album. New matches appear here for review." : "Paused. No new matches are proposed.")
                        } else if state.source != .best && state.source != .bestVideos, let note = state.searchNote {
                            Text(note).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20)
                        }
                    }
                    .padding(.top, 12)
                    let all = state.shown
                    // Search: strong matches, then the weaker ones folded away (only in best-match order).
                    let split = state.sort == .best ? state.strongCount.map { min($0, all.count) } : nil
                    let head = split.map { Array(all.prefix($0)) } ?? all
                    grid(head, plan: plan)
                    if let n = split, n < all.count {
                        WeakerDivider(count: all.count - n, strong: n)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                        if state.showWeaker || n == 0 { grid(Array(all.dropFirst(n)), plan: plan) }
                    }
                    Color.clear.frame(height: 12)
                }
                .scrollEdgeEffectStyle(.soft, for: .all)
                .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { old, new in
                    if abs(new - old) > 1 && new > 40 { state.noteLooking() }      // you've started looking: hold refinements
                }
                .onChange(of: state.scrollToTop) { _, _ in withAnimation(.smooth) { proxy.scrollTo("top", anchor: .top) } }
            }
            .overlay {
                if state.assets.isEmpty && !state.searching && !state.suggesting { EmptyGrid() }
            }
            bottomBar
        }
        .animation(.smooth, value: state.refining)
        .animation(.smooth, value: state.pendingRefined != nil)
    }

    /// Review and selection actions take priority over the current screen’s action.
    @ViewBuilder private var bottomBar: some View {
        if let plan = state.currentPlan { PlanBar(plan: plan) }
        else if !state.selection.isEmpty { SelectionBar() }
        else if let t = state.toast { ToastBar(toast: t, docked: true) }
        else if state.showingLikeThese, !state.like.positives.isEmpty { LikeBar() }
        else if state.source == .best, !state.assets.isEmpty {
            GridActionBar(title: "\(state.assets.count.formatted()) suggestions") {
                Button { state.planSuggestedHearts() } label: {
                    Label("Review Top \(state.suggestedBatchSize)", systemImage: "heart.fill")
                }
                .buttonStyle(.borderedProminent)
                .help("Review the top suggestions before adding them to Favorites")
                .disabled(state.suggestedBatchSize == 0 || state.suggesting)
            }
        } else if state.source == .bestVideos, !state.assets.isEmpty {
            GridActionBar(title: "\(state.assets.count.formatted()) videos", subtitle: "Best first · right-click a video for more like it") { EmptyView() }
        } else if case .search = state.source, let n = state.strongCount, n > 0 {
            GridActionBar(title: "\(n.formatted()) strong \(n == 1 ? "match" : "matches")",
                        subtitle: state.refining ? "Refining…" : state.searchRemembered != nil ? "Understood as before" : nil) {
                if state.effectivePlanner != "off" && !state.refining {
                    Button { state.refineAgain() } label: { Label("Refine Again", systemImage: "arrow.trianglehead.2.clockwise") }
                        .buttonStyle(.bordered)
                        .help(state.searchRemembered.map { "These words were understood the same way on \($0.formatted(date: .abbreviated, time: .shortened)), so you get the same results. Refine again to ask for a new take." }
                              ?? "Ask for a new take on these words")
                }
                Button { state.makeLivingAlbum() } label: { Label("Make Living Album", systemImage: "rectangle.stack.badge.play") }
                    .buttonStyle(.borderedProminent)
                    .help("An album of these strong matches that keeps itself up to date: new matches come to you for review")
            }
        } else if case .rule(let id) = state.source, let r = state.rules.first(where: { $0.id == id }) {
            GridActionBar(title: "\(state.assets.count) photos", subtitle: r.status == "active" ? "Up to date" : "Paused") {
                Button(r.status == "active" ? "Pause" : "Resume") { state.pauseRule(r) }.buttonStyle(.bordered)
                Button { Task { await state.refreshLivingAlbums() } } label: { Label("Check Now", systemImage: "arrow.clockwise") }
                    .buttonStyle(.bordered)
            }
        }
    }
}

extension GridView {
    func grid(_ items: [Asset], plan: Plan?) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: state.tileSize, maximum: state.tileSize * 1.6), spacing: 4)], spacing: 4) {
            ForEach(items) { a in Tile(asset: a, plan: plan) }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
    }
}

/// "12 weaker matches" with a show/hide toggle. With no strong matches at all, says so and shows the closest.
struct WeakerDivider: View {
    @Environment(AppState.self) private var state
    let count: Int
    let strong: Int

    var body: some View {
        HStack(spacing: 10) {
            VStack { Divider() }
            if strong == 0 {
                Text("Nothing clearly matches. Closest \(count.formatted()):").font(.callout).foregroundStyle(.secondary)
            } else {
                Button {
                    withAnimation(.smooth) { state.showWeaker.toggle() }
                } label: {
                    Label("\(count.formatted()) weaker \(count == 1 ? "match" : "matches")",
                          systemImage: state.showWeaker ? "chevron.down" : "chevron.right")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            VStack { Divider() }
        }
    }
}

/// What the search understood (plain text over the results; the action is in the footer).
struct SearchHeader: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let n = state.strongCount, n == 0, !state.assets.isEmpty {
                Text("No strong matches").font(.headline)
            }
            if let note = state.searchNote, !note.isEmpty {
                Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            }

        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A living album with nothing new to review: what's in it, pause or resume.
struct RuleHeader: View {
    @Environment(AppState.self) private var state
    let id: Int

    var body: some View {
        if let r = state.rules.first(where: { $0.id == id }) {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.stack.badge.play").font(.title2).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.title).font(.title3.weight(.semibold))
                    Text(r.status == "active" ? "Up to date. New matches will appear here for review." : "Paused. No new matches are proposed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(r.status == "active" ? "Pause" : "Resume") { state.pauseRule(r) }.buttonStyle(.glass)
                Button { Task { await state.refreshLivingAlbums() } } label: { Label("Check Now", systemImage: "arrow.clockwise") }
                    .buttonStyle(.glass)
            }
        }
    }
}

struct EmptyGrid: View {
    @Environment(AppState.self) private var state
    var body: some View {
        switch state.source {
        case .best:
            ContentUnavailableView("No suggestions yet", systemImage: "heart",
                                   description: Text("Suggestions appear once Gemma has looked at your recent photos and learned from your favorites."))
        case .search(let q):
            ContentUnavailableView.search(text: q)
        case .bestVideos:
            ContentUnavailableView("Videos are being indexed", systemImage: "video",
                                   description: Text("esoji is looking at your videos moment by moment. Best Videos fills in as it goes."))
        default:
            if state.stats.assets == 0 {
                SetupCard()
            } else {
                ContentUnavailableView("Nothing here", systemImage: "photo")
            }
        }
    }
}

struct Tile: View {
    @Environment(AppState.self) private var state
    let asset: Asset
    let plan: Plan?
    @State private var image: NSImage?
    @State private var hovering = false

    private var inReview: Bool { plan?.status == .proposed }
    private var ticked: Bool { !state.unticked.contains(asset.uuid) }

    var body: some View {
        let side = state.tileSize
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(.quaternary)
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().scaledToFill()
                        .transition(.opacity)
                }
            }
            .clipShape(.rect(cornerRadius: 6))
        .opacity(inReview && !ticked ? 0.35 : 1)
        .overlay(alignment: .topLeading) {
            if inReview {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ticked ? Color.accentColor : .black.opacity(0.25))
                    .padding(6)
            }
        }
        .overlay(alignment: .bottomLeading) { badges }
        .overlay(alignment: .topTrailing) {
            if hovering, !inReview, state.showingLikeThese { TeachButtons(asset: asset) }
        }
        .overlay(alignment: .topTrailing) {
            if let item = state.reason(for: asset.uuid), inReview, item.confidence < 0.6 {
                Text("check").font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .glassEffect(.regular.tint(.orange.opacity(0.5)), in: .capsule)
                    .padding(6)
            }
        }
        .overlay {
            if state.selection.contains(asset.uuid) {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3)
            }
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { state.viewer = asset }
        .onTapGesture {
            if inReview { state.toggleTick(asset.uuid) } else { state.click(asset.uuid) }
        }
        .help(state.reason(for: asset.uuid)?.reason ?? "")
        .contextMenu {
            Button("Open") { state.viewer = asset }
            Button("Find Similar") { state.findSimilar(asset) }
            if state.selection.contains(asset.uuid), state.selection.count > 1 {
                Button("Find More Like These") { state.findMoreLikeThese() }
            }
            Button("Show in Photos") { PhotoLibrary.shared.showInPhotos(asset.uuid) }
            Divider()
            Button(asset.favorite ? "Unfavorite" : "Favorite") { state.toggleHeart(asset) }
            if state.source == .best {
                Button("Not This One") {
                    state.reject(state.selection.contains(asset.uuid) ? Array(state.selection) : [asset.uuid])
                }
            }
            if state.showingLikeThese {
                let targets = state.selection.contains(asset.uuid) ? Array(state.selection) : [asset.uuid]
                Button("Add to the Set") { state.teach(targets, good: true) }
                Button("Not Like These") { state.teach(targets, good: false) }
            }
            Divider()
            Button {
                state.hidePhotos(state.selection.contains(asset.uuid) ? Array(state.selection) : [asset.uuid])
            } label: {
                let n = state.selection.contains(asset.uuid) ? state.selection.count : 1
                Label(n == 1 ? "Hide" : "Hide \(n) Items", systemImage: "eye.slash")
            }
            .help("Moves it to Photos' Hidden album and out of esoji. Undo is on the message that follows.")
            Button(role: .destructive) { state.askToDelete(asset.uuid) } label: {
                let n = state.selection.contains(asset.uuid) ? state.selection.count : 1
                Label(n == 1 ? "Delete…" : "Delete \(n) Items…", systemImage: "trash")
            }
        }
        .task(id: "\(asset.uuid)-\(Int(side / 60))") {
            for await img in ThumbCache.shared.images(asset.uuid, side: side * 2) { image = img }
        }
    }

    @ViewBuilder private var badges: some View {
        HStack(spacing: 4) {
            if asset.favorite {
                Image(systemName: "heart.fill").font(.caption2).foregroundStyle(.white)
                    .shadow(radius: 2)
            }
            if asset.isVideo {
                if let t = state.seek[asset.uuid], asset.duration > 6 {
                    Label(Duration.seconds(t).formatted(.time(pattern: .minuteSecond)), systemImage: "play.fill")
                        .labelStyle(.titleAndIcon)
                        .font(.caption2.monospacedDigit().weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .glassEffect(.regular.tint(.black.opacity(0.2)), in: .capsule)
                        .help("Best moment at \(Duration.seconds(t).formatted(.time(pattern: .minuteSecond))) of \(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))")
                } else {
                    Text(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
                        .font(.caption2.monospacedDigit().weight(.medium)).foregroundStyle(.white)
                        .shadow(radius: 2)
                }
            }
            if hovering, let p = asset.tastePct {
                Text("\(Int(p * 100))")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .glassEffect(.regular, in: .capsule)
                    .help("Taste: better than \(Int(p * 100))% of your library")
            }
        }
        .padding(6)
    }
}

/// Keeps recent sharp thumbnails in memory so scrolling back is instant. Only final (sharp) images are cached.
@MainActor
final class ThumbCache {
    static let shared = ThumbCache()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.countLimit = 3000 }

    private func bucket(_ side: CGFloat) -> Int { side <= 300 ? 300 : (side <= 520 ? 520 : 760) }

    /// Yields a quick preview, then the sharp thumbnail (or just the cached sharp one).
    func images(_ uuid: String, side: CGFloat) -> AsyncStream<NSImage> {
        let b = bucket(side)
        let key = "\(uuid)-\(b)" as NSString
        return AsyncStream { cont in
            if let i = cache.object(forKey: key) { cont.yield(i); cont.finish(); return }
            let task = Task { @MainActor in
                for await t in PhotoLibrary.shared.thumbnails(uuid, side: CGFloat(b)) {
                    if t.final { self.cache.setObject(t.image, forKey: key) }
                    cont.yield(t.image)
                }
                cont.finish()
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// Hidden or deleted photos: their thumbnails leave memory too.
    func forget(_ uuids: [String]) {
        for u in uuids { for b in [300, 520, 760] { cache.removeObject(forKey: "\(u)-\(b)" as NSString) } }
    }

    func image(_ uuid: String, side: CGFloat) async -> NSImage? {
        var last: NSImage?
        for await i in images(uuid, side: side) { last = i }
        return last
    }
}

/// Shows refinement progress and lets the user swap in results that were held back.
struct RefineBanner: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if let pending = state.pendingRefined {
            GridNotice {
                Text("Refined results ready · \(pending.strong.formatted()) strong matches")
                Spacer()
                Button("Show") { state.showRefined() }
                    .buttonStyle(.borderedProminent)
            }
        } else if state.refining {
            GridNotice {
                ProgressView().controlSize(.small)
                Text(state.searchTrace.planner == "assistant" ? "Refining with \(state.assistant.short)…" : "Refining results…")
                Spacer()
            }
        }
    }
}

/// Step through the photo sets from this conversation.
struct ChatHistoryStrip: View {
    @Environment(AppState.self) private var state

    var body: some View {
        if let chat = state.chatForSource {
            let sets = chat.views.sorted().compactMap { id in state.views.first { $0.id == id } }
            let current: Int? = { if case .view(let id) = state.source { return id }; return sets.last?.id }()
            let index = sets.firstIndex { $0.id == current } ?? max(0, sets.count - 1)
            if sets.indices.contains(index) {
                GridNotice {
                    Button("Previous Set", systemImage: "chevron.left") {
                        state.select(.view(sets[index - 1].id))
                    }
                    .labelStyle(.iconOnly)
                    .disabled(index == 0)
                    Picker("Photo Set", selection: Binding(get: { sets[index].id }, set: { state.select(.view($0)) })) {
                        ForEach(Array(sets.enumerated()), id: \.element.id) { offset, set in
                            Text("\(offset + 1). \(set.title) (\(set.uuids.count))").tag(set.id)
                        }
                    }
                    .lineLimit(1)
                    Button("Next Set", systemImage: "chevron.right") {
                        state.select(.view(sets[index + 1].id))
                    }
                    .labelStyle(.iconOnly)
                    .disabled(index + 1 >= sets.count)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

private struct GridNotice<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) { content }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            Divider()
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// First launch, before there's anything to show: the steps esoji goes through, with real progress for the two
/// downloads (measured on disk) and counts for the rest. Each step ticks off as it finishes.
struct SetupCard: View {
    @Environment(AppState.self) private var state

    static func fraction(_ bytes: Int64, _ expected: Int64) -> Double {
        expected > 0 ? min(0.97, Double(bytes) / Double(expected)) : 0      // never "full" before the step really ends
    }

    static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    static func detail(engine: Bool, bytes: Int64, expected: Int64) -> String {
        engine ? "Installing the search engine · \(size(bytes)) so far, about \(size(expected))"
               : "Downloading the image model · \(size(bytes)) of about \(size(expected))"
    }

    private enum Step { case waiting, active, done }

    var body: some View {
        let p = state.phase
        let setupDone = UserDefaults.standard.bool(forKey: "LibrarySetupDone") || Paths.bundledTaste == nil
        let engine: Step, model: Step
        switch p {
        case .downloading(true, _, _), .setup: (engine, model) = (.active, .waiting)
        case .downloading(false, _, _): (engine, model) = (.done, .active)
        default: (engine, model) = setupDone ? (.done, .done) : (.waiting, .waiting)
        }
        let reading: Step = { switch p { case .reading, .extras: return .active; default: return state.stats.assets > 0 ? .done : .waiting } }()
        let understanding: Step = { if case .embedding = p { return .active }; return .waiting }()

        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Setting up esoji").font(.title2.weight(.semibold))
                Text("One time. esoji downloads its search engine and image model, about 3 GB, then reads your library. Your photos stay on this Mac.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 14) {
                if Paths.bundledTaste != nil {
                    step("shippingbox", "Search engine", engine, progress: {
                        if case .downloading(true, let b, let x) = p { return (Self.fraction(b, x), "\(Self.size(b)) so far, about \(Self.size(x))") }
                        return nil
                    }())
                    step("cpu", "Image model", model, progress: {
                        if case .downloading(false, let b, let x) = p { return (Self.fraction(b, x), "\(Self.size(b)) of about \(Self.size(x))") }
                        return nil
                    }())
                }
                step("photo.stack", "Reading your library", reading, progress: nil)
                step("sparkle.magnifyingglass", "Understanding your photos", understanding, progress: {
                    if case .embedding(let d, let t) = p, t > 0 { return (Double(d) / Double(t), "\(d.formatted()) of \(t.formatted())") }
                    return nil
                }())
            }
            if case .failed(let m) = p {
                Text(m).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                Button { state.reindex() } label: { Label("Try Again", systemImage: "arrow.clockwise") }.buttonStyle(.glass)
            }
        }
        .padding(24)
        .frame(maxWidth: 460)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .animation(.smooth, value: p)
    }

    private func step(_ icon: String, _ title: String, _ s: Step, progress: (Double, String)?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                switch s {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .active: ProgressView().controlSize(.small)
                case .waiting: Image(systemName: icon).foregroundStyle(.tertiary)
                }
            }
            .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.body.weight(s == .active ? .semibold : .regular))
                    .foregroundStyle(s == .waiting ? .secondary : .primary)
                if let progress {
                    ProgressView(value: progress.0).progressViewStyle(.linear)
                    Text(progress.1).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
    }
}

/// Across the top of the grid while esoji's first full pass over the library runs: what it's doing, how far along,
/// and that esoji can be used meanwhile. Gone once every photo is understood; the sidebar's status stays.
struct IndexingBanner: View {
    @Environment(AppState.self) private var state

    static func showing(_ state: AppState) -> Bool {
        let s = state.stats
        guard s.assets > 0, s.embeddable > 0, s.embedded < s.embeddable else { return false }
        switch state.phase {
        case .reading, .extras, .embedding, .downloading, .setup, .idle: return true
        default: return false
        }
    }

    var body: some View {
        let (done, total) = Self.understood(state)
        let frac = Self.fraction(state)
        HStack(alignment: .center, spacing: 14) {
            ProgressView().controlSize(.regular)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline)
                    Text("\(Int(frac * 100))% · \(done.formatted()) of \(total.formatted())")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                if let d = state.indexedBackTo {
                    Label("Searchable back to \(d.formatted(.dateTime.month(.wide).year()))", systemImage: "calendar")
                        .font(.callout.weight(.medium)).foregroundStyle(.primary)
                }
                ProgressView(value: frac).progressViewStyle(.linear)
                Text((step.map { "Now: \($0). " } ?? "") + "You can use esoji meanwhile: it starts with your newest photos, and search and suggestions get better as it goes. A large library takes a few hours; it carries on where it left off if you quit.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .padding(.bottom, 6)
    }

    /// Photos understood out of all that can be, across runs: this run reports d of its own t to do, and the ones
    /// understood before it are the rest of the library. The banner, the status pill and its popover all show this.
    static func understood(_ state: AppState) -> (done: Int, total: Int) {
        let total = state.stats.embeddable
        if case .embedding(let d, let t) = state.phase, t > 0 { return (min(total, max(0, total - t) + d), total) }
        return (min(state.stats.embedded, total), total)
    }

    static func fraction(_ state: AppState) -> Double {
        let (done, total) = understood(state)
        return total > 0 ? Double(done) / Double(total) : 0
    }

    /// The count is always photos understood, so the title says that; another step running shows underneath.
    private var title: String { "Understanding your photos" }

    private var step: String? {
        switch state.phase {
        case .reading: "reading your library"
        case .extras: "reading names and labels"
        case .downloading, .setup: "setting up the search engine"
        default: nil
        }
    }
}
