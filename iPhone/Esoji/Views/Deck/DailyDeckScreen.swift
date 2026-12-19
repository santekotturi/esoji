import Photos
import SwiftUI

/// Daily esoji's picks, one photo at a time (DailyDeck), in Suggested Favorites' deck with its words: swipe right or
/// tap Favorite to favorite it in Photos, swipe left or tap "Not this one" to pass (esoji won't suggest it again; it
/// stays in your library). "3 of 6" at the top; tap the photo to open it full screen. At the end, what was favorited,
/// with Undo and Done.
struct DailyDeckScreen: View {
    @Environment(LibraryModel.self) private var library
    @State private var deck = DailyDeck.shared
    @State private var viewer: GalleryModel?
    /// The line under the buttons explains passing the first few times.
    @AppStorage("DailyPassHelpCount") private var passHelpCount = 0

    var body: some View {
        content
            .navigationTitle("Daily esoji")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Daily esoji").font(.headline)
                        if let subtitle {
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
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
            .onAppear { deck.visible = true; deck.opened() }
            .onDisappear { deck.visible = false; Task { await deck.refresh() } }
            .task(id: deck.toast?.id) {
                guard let t = deck.toast else { return }
                try? await Task.sleep(for: .seconds(3))
                if deck.toast == t { withAnimation { deck.toast = nil } }
            }
    }

    private var subtitle: String? {
        guard let p = deck.position else { return deck.daily.map { DailyCopy.day($0.period) } }
        return "\(p.formatted()) of \(deck.total.formatted()) · \(deck.daily.map { DailyCopy.day($0.period) } ?? "")"
    }

    @ViewBuilder private var content: some View {
        if !deck.queue.isEmpty {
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
                          decide: decide,
                          undo: { deck.undo() },
                          tap: open) { card in
                    SuggestionCardView(card: card)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .animation(.easeInOut(duration: 0.2), value: deck.toast)
        } else {
            DailyDoneView(favorited: deck.favorited, total: deck.total,
                          undo: deck.canUndo ? { withAnimation(.smooth) { _ = deck.undo() } } : nil) {
                library.path.removeLast()
            }
        }
    }

    /// Under the buttons: what just happened, else (the first few times) what passing does here.
    private var footnote: Text? {
        if let t = deck.toast {
            return Text("\(Image(systemName: t.symbol)) \(t.text)").fontWeight(.semibold).foregroundStyle(.primary)
                .accessibilityLabel(t.text)
        }
        if passHelpCount < SuggestedDeckScreen.passHelpTimes {
            return Text("Passing keeps the photo in your library. esoji just won't suggest it again.")
        }
        return nil
    }

    private func decide(_ card: DeckCard, _ direction: SwipeDirection) {
        if direction == .left { passHelpCount += 1 }
        deck.decide(card, direction)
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
        if let n = card.note { parts.append(n) }
        return parts.joined(separator: ", ")
    }
}

/// The end of today's picks.
private struct DailyDoneView: View {
    let favorited: Int
    let total: Int
    let undo: (() -> Void)?
    let done: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.white, .pink)
                    .symbolEffect(.bounce, value: favorited)
                Text("That's Today's Daily esoji").font(.title.bold()).multilineTextAlignment(.center)
                Text(favorited == 0 ? "No new favorites from it." : "You favorited \(favorited.formatted()) of \(total.formatted()).")
                    .font(.headline)
                Text("The next one comes tomorrow, from the photos you take until then.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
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

/// Daily esoji's words, shared by Home's card and the deck.
enum DailyCopy {
    /// "Wednesday, Nov 18" for a digest's period (YYYY-MM-DD, local).
    static func day(_ period: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: period) else { return period }
        return d.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }

    /// What the digest covers: photos esoji first saw since the last one ("Since yesterday", or "Since Nov 12" after
    /// a few days without one).
    static func span(since: Double, until: Double) -> String {
        (until - since) / 86400 <= 1.5 ? "Since yesterday"
            : "Since \(Date(timeIntervalSince1970: since).formatted(.dateTime.month(.abbreviated).day()))"
    }
}
