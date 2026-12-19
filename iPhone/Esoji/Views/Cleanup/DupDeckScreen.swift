import Photos
import SwiftUI

/// Duplicates or Similar Shots as a deck (DupDeck), one group per card on the shared CardStack. The card shows every
/// photo of the group large enough to compare, the one esoji would keep marked KEEP; tap another to keep it instead.
/// Swipe right (Keep 1) to approve: the others are marked for the tray, nothing is deleted. Swipe left (Keep All):
/// they aren't duplicates to you, every photo stays and the group isn't shown again. Deleting happens only in the tray
/// (DupTrayScreen), after esoji's confirmation and iOS's prompt. The … menu has See All (the list) and, for true copies,
/// Merge All… (the same confirmation).
struct DupDeckScreen: View {
    let kind: String
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @State private var deck: DupDeck
    @State private var cleanup = CleanupModel.shared
    @State private var marks = DupMarks.shared
    @State private var facts = PhotoFacts.shared
    @State private var viewer: GalleryModel?

    init(kind: String) {
        self.kind = kind
        _deck = State(initialValue: DupDeck.of(kind))
    }

    private var title: String { kind == "duplicates" ? "Duplicates" : "Similar Shots" }
    private var noun: (one: String, many: String) { kind == "duplicates" ? ("copy", "copies") : ("shot", "shots") }
    private var groups: [DupGroup] { cleanup.groups(kind) }
    private var marked: [DupMark] { marks.marks(kind) }
    private var markedIDs: [String] { marked.flatMap(\.marked) }

    var body: some View {
        content
            .navigationTitle(title)
            .modifier(Subtitle(text: subtitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { moreMenu }
            }
            .overlay {
                if cleanup.preparing || cleanup.busy {
                    ProgressView(cleanup.preparing ? "Checking the photos…" : "Waiting for Photos…")
                        .padding(20).glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
            }
            .overlay(alignment: .bottom) { CleanupMessage() }
            .modifier(DeleteConfirmationDialog(plan: cleanup.confirmation(for: "deck"),
                                               confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) },
                                               refused: { cleanup.refused() }))
            .fullScreenCover(isPresented: Binding(get: { viewer?.viewerIndex != nil },
                                                  set: { if !$0 { viewer?.viewerIndex = nil } }),
                             onDismiss: {
                                 viewer = nil
                                 Task { await facts.load(deck.cards.first?.ids ?? []) }
                             }) {
                if let viewer { ViewerView(model: viewer) }
            }
            .onAppear { cleanup.message = nil; cleanup.refreshIfNeeded(); deck.sync() }
            .onChange(of: groups.map(\.id)) { deck.sync() }
            .onChange(of: marked.map(\.id)) { deck.sync() }
            .onChange(of: app.indexGeneration) { cleanup.refreshIfNeeded() }
            .onChange(of: app.rankGeneration) { cleanup.refreshIfNeeded() }
            .task(id: markedIDs) { await facts.load(markedIDs) }
            .task(id: deck.toast?.id) {
                guard let t = deck.toast else { return }
                try? await Task.sleep(for: .seconds(3))
                if deck.toast == t { withAnimation { deck.toast = nil } }
            }
    }

    private var subtitle: String? {
        guard cleanup.loaded, !deck.order.isEmpty else { return nil }
        return "\(deck.position.formatted()) of \(deck.total.formatted())"
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if !cleanup.loaded {
            ProgressView(kind == "duplicates" ? "Finding duplicates…" : "Finding similar shots…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !cleanup.ranked {
            ContentUnavailableView("Not Yet", systemImage: "hourglass",
                                   description: Text("esoji finds \(noun.many) after its ranking pass, which runs once your photos are indexed."))
        } else if deck.cards.isEmpty {
            AllReviewedView(kind: kind, reviewed: deck.total, marked: markedIDs.count, groups: marked.count,
                            bytes: facts.bytes(markedIDs),
                            undo: deck.canUndo ? { withAnimation(.smooth) { _ = deck.undo() } } : nil,
                            openTray: { library.open(.dupTray(kind)) },
                            done: { library.path.removeLast() })
        } else {
            VStack(spacing: 10) {
                DeckProgress(value: deck.progress)
                    .padding(.horizontal, 4)
                    .accessibilityLabel("Progress")
                    .accessibilityValue(subtitle ?? "")
                trayButton
                CardStack(items: deck.cards,
                          yes: keepOne,
                          no: Self.keepAll,
                          canUndo: deck.canUndo,
                          footnote: footnote,
                          accessibilityLabel: accessibilityLabel,
                          accessibilityActions: accessibilityActions,
                          decide: { g, d in deck.decide(g, d) },
                          undo: { deck.undo() }) { g in
                    DupCardView(group: g,
                                choose: { id in cleanup.choose(g, id, adding: false) },
                                open: { id in open(g, at: id) })
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .animation(.easeInOut(duration: 0.2), value: deck.toast)
        }
    }

    /// The tray: how many photos are marked and about how much space they take. Always there, so the person knows
    /// where marked photos went.
    private var trayButton: some View {
        let n = markedIDs.count
        return Button { library.open(.dupTray(kind)) } label: {
            HStack(spacing: 8) {
                Image(systemName: n == 0 ? "tray" : "tray.full")
                Text(trayLine)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(n)))
                Image(systemName: "chevron.forward").font(.caption.weight(.bold)).opacity(0.6)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(.smooth, value: n)
        .accessibilityLabel("Tray")
        .accessibilityValue(trayLine)
        .accessibilityHint("Shows the marked photos. Deleting happens there, after you confirm.")
    }

    private var trayLine: String {
        let n = markedIDs.count
        guard n > 0 else { return "Tray · nothing marked" }
        if let b = facts.bytes(markedIDs) { return "\(n.formatted()) marked · \(PhotoFacts.size(b))" }
        return "\(n.formatted()) marked"
    }

    private var moreMenu: some View {
        Menu {
            Button { library.open(.dupList(kind)) } label: { Label("See All", systemImage: "list.bullet") }
            Button { library.open(.dupTray(kind)) } label: { Label("Tray", systemImage: "tray.full") }
            // Merge All is for true copies only (similar shots are different pictures, each decided on its own).
            if kind == "duplicates" {
                Button { cleanup.askToMerge(groups, kind: kind, from: "deck") } label: {
                    Label("Merge All…", systemImage: "arrow.triangle.merge")
                }
                .disabled(cleanup.busy || cleanup.preparing || cleanup.removable(groups) == 0)
            }
        } label: {
            Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
        }
        .accessibilityLabel("More")
    }

    // MARK: The two outcomes and their words

    /// Keep 1: the primary. Approves the keeper; the rest go to the tray (marked, not deleted).
    private var keepOne: SwipeOutcome {
        let g = deck.cards.first
        let goes = g.map { DupDeck.goes($0).count } ?? 1
        let kept = g.map { $0.ids.count - goes } ?? 1
        return SwipeOutcome(label: "Keep \(kept), mark \(goes)", symbol: "checkmark", stamp: "KEEP \(kept)", tint: .green)
    }

    /// Keep All: neutral. Every photo stays and this group isn't shown again.
    static let keepAll = SwipeOutcome(label: "Keep All", symbol: "square.on.square", stamp: "KEEP ALL", tint: Color(white: 0.92),
                                      symbolStyle: AnyShapeStyle(Color(white: 0.95)))

    /// Under the buttons: what just happened (for a few seconds), else what a swipe really does.
    private var footnote: Text? {
        if let t = deck.toast {
            return Text("\(Image(systemName: t.symbol)) \(t.text)").fontWeight(.semibold).foregroundStyle(.primary)
                .accessibilityLabel(t.text)
        }
        return Text("Swiping only marks photos. Deleting happens in the tray, after you confirm.")
    }

    // MARK: VoiceOver

    private func accessibilityLabel(_ g: DupGroup) -> String {
        let keep = DupDeck.keeper(g)
        let goes = Set(DupDeck.goes(g))
        var parts = ["\(g.ids.count) \(noun.many)"]
        if let d = g.created { parts.append(d.formatted(date: .long, time: .omitted)) }
        for (i, id) in g.ids.enumerated() {
            let state = id == keep ? "kept" : goes.contains(id) ? "marked for the tray if you keep 1" : "kept"
            var p = "\(noun.one.capitalized) \(i + 1), \(state)"
            if let f = facts[id] { p += ", " + DupCardView.factLine(f, compact: false) }
            parts.append(p)
        }
        if let b = facts.bytes(Array(goes)) { parts.append("Keep 1 frees about \(PhotoFacts.size(b))") }
        return parts.joined(separator: ". ")
    }

    private func accessibilityActions(_ g: DupGroup) -> [(name: String, run: () -> Void)] {
        let keep = DupDeck.keeper(g)
        var out: [(name: String, run: () -> Void)] = g.ids.enumerated().compactMap { i, id in
            id == keep ? nil : ("Keep \(noun.one) \(i + 1) instead", { cleanup.choose(g, id, adding: false) })
        }
        out.append(("Compare full screen", { open(g, at: keep) }))
        return out
    }

    // MARK: The viewer

    /// The group full screen, starting at `id` (swipe between them and zoom to compare).
    private func open(_ g: DupGroup, at id: String) {
        let keep = DupDeck.keeper(g)
        let ordered = [keep] + g.ids.filter { $0 != keep }
        let m = GalleryModel(source: .results, items: PhotoSource.assets(ordered))
        m.viewerIndex = m.list.index(of: id) ?? 0
        viewer = m
    }
}

/// CleanupModel's last outcome, said once at the bottom of the screen for a few seconds.
struct CleanupMessage: View {
    @State private var cleanup = CleanupModel.shared

    var body: some View {
        Group {
            if let m = cleanup.message {
                Text(m)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .padding(.horizontal, 20).padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { cleanup.message = nil }
                    .task(id: m) {
                        try? await Task.sleep(for: .seconds(6))
                        withAnimation { if cleanup.message == m { cleanup.message = nil } }
                    }
            }
        }
        .animation(.smooth(duration: 0.25), value: cleanup.message)
    }
}

/// The deck's thin progress bar.
private struct DeckProgress: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(Color.green).frame(width: max(4, g.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 4)
        .animation(.smooth(duration: 0.3), value: value)
    }
}

// MARK: - The card

/// One group on a card. Every photo is shown as large as the card allows, so the difference is readable at a glance:
/// two photos (most groups) share the card half and half (stacked, or side by side on a wide card); three or four sit
/// in a 2 × 2 grid; five or more put the kept one large on top and the rest in a row that scrolls. The kept one has a
/// KEEP badge and an outline; the ones Keep 1 marks are dimmed a little with a GOES badge. Each photo carries its own facts
/// (dimensions, size, edited, favorite). Tap another photo to keep it instead; tap the kept one, or any photo's expand
/// button, to compare them full screen.
struct DupCardView: View {
    let group: DupGroup
    let choose: (String) -> Void
    let open: (String) -> Void
    @State private var facts = PhotoFacts.shared
    @State private var assets: [String: PHAsset] = [:]

    private var keep: String { DupDeck.keeper(group) }
    private var goes: [String] { DupDeck.goes(group) }
    /// The kept one first, then the others in the group's order.
    private var ordered: [String] { [keep] + group.ids.filter { $0 != keep } }
    private var copies: Bool { group.kind == "duplicates" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                photos(in: geo.size)
            }
            footer
        }
        .padding(10)
        .task(id: group.ids) {
            var byID: [String: PHAsset] = [:]
            for a in PhotoSource.assets(group.ids) { byID[a.localIdentifier] = a }
            assets = byID
            await facts.load(group.ids)
        }
    }

    @ViewBuilder private func photos(in size: CGSize) -> some View {
        let gap: CGFloat = 8
        let ids = ordered
        switch ids.count {
        case ...2:
            if size.width > size.height * 1.15 {
                let w = (size.width - gap) / 2
                HStack(spacing: gap) { ForEach(ids, id: \.self) { tile($0, CGSize(width: w, height: size.height)) } }
            } else {
                let h = (size.height - gap) / 2
                VStack(spacing: gap) { ForEach(ids, id: \.self) { tile($0, CGSize(width: size.width, height: h)) } }
            }
        case 3...4:
            let cell = CGSize(width: (size.width - gap) / 2, height: (size.height - gap) / 2)
            VStack(spacing: gap) {
                HStack(spacing: gap) { ForEach(ids.prefix(2), id: \.self) { tile($0, cell) } }
                HStack(spacing: gap) {
                    ForEach(ids.dropFirst(2), id: \.self) { tile($0, cell) }
                    if ids.count == 3 { Color.clear.frame(width: cell.width, height: cell.height) }
                }
            }
        default:
            let rowH = max(96, (size.height - gap) * 0.36)
            let bigH = size.height - gap - rowH
            VStack(spacing: gap) {
                tile(keep, CGSize(width: size.width, height: bigH))
                ScrollView(.horizontal) {
                    HStack(spacing: gap) {
                        ForEach(ids.dropFirst(), id: \.self) { tile($0, CGSize(width: rowH * 0.9, height: rowH), compact: true) }
                    }
                }
                .scrollIndicators(.hidden)
                .frame(height: rowH)
            }
        }
    }

    private func tile(_ id: String, _ size: CGSize, compact: Bool = false) -> some View {
        DupTile(asset: assets[id], fact: facts[id], kept: id == keep, goes: goes.contains(id), size: size,
                compact: compact || size.width < 150 || size.height < 120,
                tap: { id == keep ? open(id) : choose(id) },
                expand: { open(id) })
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                if let d = group.created { Text(d.formatted(.dateTime.month(.abbreviated).day().year())) }
                Text("· \(group.ids.count) \(copies ? "copies" : "shots")").foregroundStyle(.secondary)
            }
            .font(.headline)
            Text(why).font(.footnote).foregroundStyle(.secondary)
        }
        .lineLimit(2)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Why this one is kept, from what the index and Photos say, and what Keep 1 frees.
    private var why: String {
        var parts: [String] = []
        let k = facts[keep]
        let others = group.ids.filter { $0 != keep }.compactMap { facts[$0] }
        if keep != group.suggested {
            parts.append("Your pick")
        } else if let k, k.favorite, others.contains(where: { !$0.favorite }) {
            parts.append("Keeping the favorite")
        } else if copies, let k, others.allSatisfy({ $0.width * $0.height < k.width * k.height }) {
            parts.append("Keeping the largest")
        } else {
            parts.append(copies ? "Keeping esoji's pick" : "Keeping esoji's best shot")
        }
        if let b = facts.bytes(goes), b > 0 { parts.append("frees about \(PhotoFacts.size(b))") }
        parts.append(group.ids.count == 2 ? "tap the other to keep it instead" : "tap another to keep it instead")
        return parts.joined(separator: " · ")
    }

    /// "4032 × 3024 · 2.4 MB · Edited · Favorite" (compact: "2.4 MB · Edited").
    static func factLine(_ f: PhotoFacts.Fact, compact: Bool) -> String {
        var parts: [String] = []
        if !compact { parts.append("\(f.width) × \(f.height)") }
        if let b = f.bytes { parts.append(PhotoFacts.size(b)) } else if compact { parts.append("\(f.width) × \(f.height)") }
        if f.edited { parts.append("Edited") }
        return parts.joined(separator: " · ")
    }
}

/// One photo on a group's card: the whole photo (fitted, over a dark fill), its badge (KEEP, or GOES for the ones Keep
/// 1 marks), its facts at the bottom and an expand button to compare full screen.
private struct DupTile: View {
    let asset: PHAsset?
    let fact: PhotoFacts.Fact?
    let kept: Bool
    let goes: Bool
    let size: CGSize
    let compact: Bool
    let tap: () -> Void
    let expand: () -> Void

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous) }

    var body: some View {
        Button(action: tap) {
            ZStack {
                Rectangle().fill(Color.black.opacity(0.85))
                if let asset { FittedPhoto(asset: asset, size: size).opacity(goes ? 0.72 : 1) }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(kept ? Color.green : .white.opacity(0.08), lineWidth: kept ? 3 : 1) }
            .overlay(alignment: .bottom) { factsBar }
            .overlay(alignment: .topLeading) { badge.padding(compact ? 6 : 8) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            // Small tiles (a row of five or more) have no room for it beside the badge: their long-press opens it.
            if !compact { expandButton }
        }
        .contextMenu {
            Button(action: expand) { Label("Compare Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") }
            if !kept { Button(action: tap) { Label("Keep This One Instead", systemImage: "checkmark.circle") } }
        }
    }

    private var expandButton: some View {
        Button(action: expand) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption.weight(.bold))
                .frame(width: 30, height: 30)
                .glassEffect(.regular.interactive(), in: .circle)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Compare full screen")
    }

    @ViewBuilder private var badge: some View {
        if kept {
            Label("KEEP", systemImage: "checkmark.circle.fill")
                .font((compact ? Font.caption2 : .caption).weight(.heavy))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .foregroundStyle(.black)
                .background(Color.green, in: .capsule)
        } else if goes {
            Label("GOES", systemImage: "tray.and.arrow.down")
                .font((compact ? Font.caption2 : .caption).weight(.heavy))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .foregroundStyle(.white)
                .background(.black.opacity(0.6), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
        }
    }

    @ViewBuilder private var factsBar: some View {
        if let fact {
            HStack(spacing: 6) {
                if fact.favorite { Image(systemName: "heart.fill").accessibilityLabel("Favorite") }
                Text(DupCardView.factLine(fact, compact: compact)).monospacedDigit()
                Spacer(minLength: 0)
            }
            .font((compact ? Font.caption2 : .caption).weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, compact ? 6 : 10)
            .padding(.top, 18).padding(.bottom, compact ? 5 : 8)
            .frame(maxWidth: .infinity)
            .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
            .clipShape(shape)
            .allowsHitTesting(false)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
    }
}

/// A photo fitted to a size: PhotoKit's quick version first, then the full-quality one at that size in pixels.
private struct FittedPhoto: View {
    let asset: PHAsset
    let size: CGSize
    @State private var image: UIImage?
    @State private var request: PHImageRequestID = PHInvalidImageRequestID

    private static let manager = PHCachingImageManager()

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .frame(width: size.width, height: size.height)
        .task(id: "\(asset.localIdentifier)|\(Int(size.width))x\(Int(size.height))") { load() }
        .onDisappear { Self.manager.cancelImageRequest(request) }
    }

    private func load() {
        guard size.width > 0, size.height > 0 else { return }
        let scale = UITraitCollection.current.displayScale
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let id = asset.localIdentifier
        Self.manager.cancelImageRequest(request)
        request = Self.manager.requestImage(for: asset, targetSize: CGSize(width: size.width * scale, height: size.height * scale),
                                            contentMode: .aspectFit, options: options) { img, _ in
            guard let img else { return }
            let apply = { if asset.localIdentifier == id { image = img } }
            if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
        }
    }
}

// MARK: - The end of the deck

/// Every group reviewed: nothing has been deleted yet, and the tray (with what's marked) is where deleting happens.
private struct AllReviewedView: View {
    let kind: String
    let reviewed: Int
    let marked: Int
    let groups: Int
    let bytes: Int64?
    let undo: (() -> Void)?
    let openTray: () -> Void
    let done: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.white, .green)
                Text(reviewed == 0 ? "Nothing to Review" : reviewed == 1 ? "1 Group Reviewed" : "All \(reviewed.formatted()) Groups Reviewed")
                    .font(.title.bold())
                    .multilineTextAlignment(.center)
                Text(marked == 0 ? "Nothing is marked, and nothing was deleted." : "Nothing has been deleted yet.")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                if marked > 0 {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("\(marked.formatted()) \(marked == 1 ? "photo" : "photos") in the tray", systemImage: "tray.full")
                            .font(.headline)
                        Text(trayDetail).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(action: openTray) {
                            Text("Review the Tray").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(.green)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
                }
                HStack(spacing: 12) {
                    if let undo {
                        Button(action: undo) { Label("Undo", systemImage: "arrow.uturn.backward") }
                            .buttonStyle(.glass).controlSize(.large)
                    }
                    Button("Done", action: done).buttonStyle(.glass).controlSize(.large)
                }
            }
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var trayDetail: String {
        var s = "From \(groups.formatted()) \(groups == 1 ? "group" : "groups"); each keeps the photo you chose"
        if let bytes { s += " · frees about \(PhotoFacts.size(bytes))" }
        return s + ". Deleting happens in the tray, after you confirm, and iOS asks too."
    }
}
