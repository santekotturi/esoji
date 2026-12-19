import Photos
import SwiftUI

/// Suggested Favorites, one photo at a time (SuggestedDeck): swipe right or tap Favorite to favorite it in Photos,
/// swipe left or tap "Not this one" to pass (the first time it goes to the back of the queue; the second time esoji
/// stops suggesting it). Passing never takes a photo out of the library, and the screen says so where it matters.
/// "8 of 412" and a thin bar at the top; See All (every suggestion in a grid, a heart on each) and the … menu (the
/// lens, your words, Based On, the Taste Machine) at the top right. Tap the photo to open it full screen.
struct SuggestedDeckScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @State private var deck = SuggestedDeck.shared
    @State private var taste = TasteModel.shared
    @State private var viewer: GalleryModel?
    /// How many times the person has passed: the line under the buttons explains passing the first few times.
    @AppStorage("DeckPassHelpCount") private var passHelpCount = 0

    static let passHelpTimes = 6

    var body: some View {
        content
            .navigationTitle("Suggested Favorites")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Our own title and count, not navigationSubtitle: the system's sits tight under the title, and the
                // count wants a little air above it.
                ToolbarItem(placement: .principal) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Suggested Favorites").font(.headline)
                        HStack(spacing: 6) {
                            if let subtitle {
                                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            }
                            // Indexing, quality or ranking still running: suggestions are still improving. Shown
                            // here, not on Home's card, because the card already opens.
                            if app.runStep != nil {
                                ProgressView().controlSize(.mini).accessibilityLabel("Improving suggestions")
                            }
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: Route.suggestedAll) {
                        // Words, not a grid icon: the icon alone didn't say it opens every suggestion at once.
                        Text("See All")
                    }
                    .accessibilityLabel("See all suggestions")
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    LensMenu(style: .more, moment: momentCard.map { card in (card.momentSize, { openMoment(card) }) })
                }
            }
            .fullScreenCover(isPresented: Binding(get: { viewer?.viewerIndex != nil },
                                                  set: { if !$0 { viewer?.viewerIndex = nil } }),
                             onDismiss: {
                                 if let id = deck.viewing { deck.viewerClosed(id) }
                                 viewer = nil
                             }) {
                if let viewer { ViewerView(model: viewer) }
            }
            .modifier(YourWordsAlert(active: !SuggestedModel.shared.onScreen))
            .onAppear { deck.visible = true; deck.prepare() }
            .onDisappear { deck.visible = false }
            .onChange(of: app.phase) { _, p in if p == .ready, deck.phase == .waitingForModel { deck.build() } }
            .task(id: deck.toast?.id) {
                guard let t = deck.toast else { return }
                try? await Task.sleep(for: .seconds(3))
                if deck.toast == t { withAnimation { deck.toast = nil } }
            }
    }

    private var subtitle: String? {
        guard deck.phase == .ready, deck.total > 0 else { return nil }
        if let p = deck.position { return "\(p.formatted()) of \(deck.total.formatted())" }
        return deck.queue.count == 1 ? "Second look · 1 left" : "Second look · \(deck.queue.count.formatted()) left"
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch deck.phase {
        case .ready:
            VStack(spacing: 12) {
                ProgressBar(value: deck.progress)
                    .padding(.horizontal, 4)
                    .accessibilityLabel("Progress")
                    .accessibilityValue(subtitle ?? "")
                CardStack(items: deck.cards,
                          yes: SuggestedDeckScreen.favorite,
                          no: SuggestedDeckScreen.pass,
                          canUndo: deck.canUndo,
                          footnote: footnote,
                          accessibilityLabel: accessibilityLabel,
                          accessibilityActions: { card in
                              card.momentSize >= 2 ? [("See This Moment", { openMoment(card) })] : []
                          },
                          decide: decide,
                          undo: { deck.undo() },
                          tap: open) { card in
                    SuggestionCardView(card: card, openMoment: card.contextIsMoment ? { openMoment(card) } : nil)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .animation(.easeInOut(duration: 0.2), value: deck.toast)
        case .building:
            ProgressView("Finding your best photos…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .findingMore:
            ContentUnavailableView {
                Label("Finding More…", systemImage: "sparkles")
            } description: {
                Text("esoji is learning from what you just chose, then looking again.")
            } actions: {
                ProgressView()
            }
        case .caughtUp:
            CaughtUpView(favorited: deck.favoritedToday, hearts: app.counts.hearts,
                         undo: deck.canUndo ? { withAnimation(.smooth) { _ = deck.undo() } } : nil) {
                library.path.removeLast()
            }
        case .waitingForModel:
            ContentUnavailableView {
                Label("The Image Model Is Loading", systemImage: "hourglass")
            } description: {
                Text("This lens needs the model to read its words. Everything works without it: the best of each moment, by how well made each photo is.")
            } actions: {
                Button("Show Everything") { SuggestedModel.shared.setLens("everything") }
                    .buttonStyle(.glassProminent).tint(.pink)
            }
        case .failed(let why):
            ContentUnavailableView {
                Label("No Suggestions", systemImage: "heart")
            } description: { Text(why) } actions: {
                Button("Try Again") { deck.build() }.buttonStyle(.glassProminent).tint(.pink)
            }
        case .idle:
            ContentUnavailableView {
                Label("Getting Ready", systemImage: "hourglass")
            } description: {
                Text(app.counts.embedded == 0 && app.indexState == .ready
                     ? "esoji suggests your best photos once it has looked at them, on this device. Start indexing in Settings, or leave it to run overnight while your device charges."
                     : "Suggestions appear once the index is open. Settings shows what's happening.")
            } actions: {
                Button("Open Settings") { library.showingSettings = true }.buttonStyle(.glass)
            }
        }
    }

    // MARK: The two outcomes and their words

    /// Favorite: the primary, in the heart's colour.
    static let favorite = SwipeOutcome(label: "Favorite", symbol: "heart.fill", stamp: "FAVORITE", tint: .pink, buttonSymbol: "heart.fill")
    /// Not this one: neutral (never red, never a bin). The stamp says PASS.
    static let pass = SwipeOutcome(label: "Not this one", symbol: "xmark", stamp: "PASS", tint: Color(white: 0.92),
                                   symbolStyle: AnyShapeStyle(Color(white: 0.95)))

    /// Under the buttons: what just happened (for a few seconds), else what passing does (the first few times, and
    /// always on a second look, where passing is for good).
    private var footnote: Text? {
        if let t = deck.toast {
            return Text("\(Image(systemName: t.symbol)) \(t.text)").fontWeight(.semibold).foregroundStyle(.primary)
                .accessibilityLabel(t.text)
        }
        if deck.cards.first?.secondLook == true {
            return Text("Second look. Passing again means esoji won't suggest it again. It stays in your library.")
        }
        if passHelpCount < Self.passHelpTimes {
            return Text("Passing keeps the photo in your library and moves it to the end.")
        }
        return nil
    }

    private func decide(_ card: DeckCard, _ direction: SwipeDirection) {
        if direction == .left { passHelpCount += 1 }
        deck.decide(card, direction)
    }

    /// The top card, when its moment has more than one photo to choose among (the … menu's See This Moment).
    private var momentCard: DeckCard? {
        guard deck.phase == .ready, let card = deck.cards.first, card.momentSize >= 2 else { return nil }
        return card
    }

    /// Every photo of the card's moment, to favorite a different one or skip the rest (MomentScreen).
    private func openMoment(_ card: DeckCard) {
        guard deck.cards.first?.id == card.id else { return }
        library.open(.moment(card.id))
    }

    private func open(_ card: DeckCard) {
        let m = GalleryModel(source: .results, items: [card.asset])
        m.viewerIndex = 0
        deck.viewing = card.id
        viewer = m
    }

    private func accessibilityLabel(_ card: DeckCard) -> String {
        var parts = [card.asset.mediaType == .video ? "Video" : "Photo"]
        if let d = card.asset.creationDate { parts.append(d.formatted(date: .long, time: .shortened)) }
        if let c = card.context { parts.append(c) }
        if card.secondLook { parts.append("Second look") }
        if let n = card.note { parts.append(n) }
        return parts.joined(separator: ", ")
    }
}

/// The deck's thin progress bar (Daily esoji's deck too).
struct ProgressBar: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(Color.pink).frame(width: max(4, g.size.width * min(max(value, 0), 1)))
            }
        }
        .frame(height: 4)
        .animation(.smooth(duration: 0.3), value: value)
    }
}

/// The end of the deck: how many were favorited today, and, while esoji knows little of your eye, the Taste Machine.
private struct CaughtUpView: View {
    let favorited: Int
    let hearts: Int
    /// Takes back the last decision (its card comes back), while there is one.
    let undo: (() -> Void)?
    let done: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.white, .pink)
                    .symbolEffect(.bounce, value: favorited)
                Text("All Caught Up").font(.title.bold())
                Text(favorited == 0 ? "No new favorites today." : favorited == 1 ? "You favorited 1 photo today." : "You favorited \(favorited.formatted()) photos today.")
                    .font(.headline)
                Text("Nothing else is waiting. New suggestions come as you take photos and as esoji learns your eye.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if hearts < TasteMachineNudge.fewHearts {
                    TasteMachineNudge(hearts: hearts)
                }
                HStack(spacing: 12) {
                    if let undo {
                        Button(action: undo) { Label("Undo", systemImage: "arrow.uturn.backward") }
                            .buttonStyle(.glass).controlSize(.large)
                    }
                    Button("Done", action: done)
                        .buttonStyle(.glassProminent).tint(.pink).controlSize(.large)
                }
            }
            .padding(24)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// While esoji has few favorites to learn from: the Taste Machine teaches it faster (two takes of one moment, so only
/// the shot differs).
struct TasteMachineNudge: View {
    let hearts: Int
    static let fewHearts = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Taste Machine", systemImage: "rectangle.on.rectangle.angled").font(.headline)
            Text(hearts == 0
                 ? "No favorites yet, so suggestions go by how well made each photo is. A few rounds of the Taste Machine teach esoji your eye."
                 : "esoji has \(hearts) \(hearts == 1 ? "favorite" : "favorites") to learn your eye from. A few rounds of the Taste Machine teach it faster.")
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open the Taste Machine") { TasteModel.shared.playing = true }
                .buttonStyle(.bordered).tint(.purple)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 20, style: .continuous))
    }
}

/// One suggestion on a card: the whole photo, fitted, over a blurred fill of itself (so portrait and landscape both
/// fill the card); the date and its line at the bottom. A fast first image, then full quality.
struct SuggestionCardView: View {
    let card: DeckCard
    /// Tapping the moment line ("1 of 6 taken around this time ›") opens every photo of the moment.
    var openMoment: (() -> Void)?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                DeckPhoto(asset: card.asset, size: geo.size)
                if card.asset.mediaType == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 64))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.35))
                        .shadow(radius: 6)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(alignment: .bottom) { meta }
            .overlay(alignment: .top) { badges }
        }
    }

    private var meta: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let d = card.asset.creationDate {
                Text(d.formatted(.dateTime.month(.abbreviated).day().year()))
                    .font(.headline)
            }
            if let c = card.context {
                if let openMoment {
                    momentButton(c, action: openMoment)
                } else {
                    Text(c).font(.subheadline).opacity(0.85)
                }
            }
        }
        .foregroundStyle(.white)
        .lineLimit(2)
        // Large, but never so large that the words bury the photo.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18).padding(.top, 36).padding(.bottom, 26)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom))
    }

    /// The moment line as a small glass capsule with a chevron: a control over the photo, as the viewer's are. 44 pt
    /// tall to tap; a drag that starts on it still swipes the card.
    private func momentButton(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "chevron.forward").font(.caption.weight(.bold)).opacity(0.8)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .glassEffect(.regular.interactive(), in: .capsule)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.leading, -12)
        .accessibilityLabel("\(text). See this moment")
    }

    @ViewBuilder private var badges: some View {
        VStack(spacing: 8) {
            if let note = card.note {
                Label(note, systemImage: "exclamationmark.circle")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: .rect(cornerRadius: 14))
                    .fixedSize(horizontal: false, vertical: true)
            } else if card.secondLook {
                Text("Second look")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: .capsule)
            }
        }
        .padding(.top, 14).padding(.horizontal, 14)
    }
}

/// A card's image: PhotoKit's quick version first, then the full-quality one at the card's size in pixels.
private struct DeckPhoto: View {
    let asset: PHAsset
    let size: CGSize
    @State private var image: UIImage?
    @State private var request: PHImageRequestID = PHInvalidImageRequestID

    private static let manager = PHCachingImageManager()

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .blur(radius: 40, opaque: true)
                    .overlay(Color.black.opacity(0.3))
                    .clipped()
                    .accessibilityHidden(true)
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(width: size.width, height: size.height)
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
