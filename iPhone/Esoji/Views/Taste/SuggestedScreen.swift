import Photos
import SwiftUI

/// Every suggestion in a grid ("See All", from the deck's top right): the grid and viewer of every gallery, with a
/// heart on each thumbnail that favorites it with one tap (no select mode needed). The header says "All Suggestions"
/// with the lens (or "Like “Set”") under it; the lens menu is the glass button beside Select. What's improving the
/// suggestions, or an update waiting to be shown, floats under the header in one glass card.
struct SuggestedScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @State private var model = SuggestedModel.shared
    @State private var taste = TasteModel.shared

    var body: some View {
        GalleryContent(model: model.gallery, title: "All Suggestions", subtitle: LensMenu.title(model: model, taste: taste),
                       controls: AnyView(LensMenu())) { emptyState }
            .floatingStatus(inset: { model.gallery.topInset = $0 }) { status }
            .animation(.smooth(duration: 0.25), value: statusKey)
            .overlay(alignment: .bottom) { undoBar }
            .onAppear {
                model.onScreen = true
                if ready { model.appeared() }
            }
            .onDisappear { model.onScreen = false }
            .onChange(of: ready) { _, r in if r { model.appeared() } }
            .onChange(of: app.rankGeneration) { _, _ in model.rankChanged() }
            .onChange(of: app.phase) { _, p in if p == .ready, model.note != nil { model.load() } }
            .modifier(YourWordsAlert())
    }

    private var ready: Bool { app.indexState == .ready && app.counts.embedded > 0 }

    // MARK: Floating over the grid

    private var statusKey: String {
        "\(model.pendingUpdate?.count ?? -1)|\(improving ?? "")"
    }

    /// One message at a time: an update to show first, then what's still improving the suggestions.
    @ViewBuilder private var status: some View {
        if let p = model.pendingUpdate {
            Button { model.showPending() } label: {
                Label("Updated suggestions ready · \(p.count.formatted()) · Show", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 4)
                    .frame(minHeight: 32)
            }
            .buttonStyle(.glassProminent)
            .tint(.pink)
            .padding(.top, 6)
            .transition(.opacity)
        } else if let line = improving {
            FloatingStatus {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityLabel("Improving suggestions")
                    if !line.isEmpty {
                        Text(line).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// What's still making suggestions better: shown while it runs, never blocking them.
    private var improving: String? {
        switch app.runStep {
        case "quality" where app.qualityTotal > 0:
            return ""          // just the spinner: the count of photos checked means nothing to the person
        case "ranking":
            return ""
        case "embedding" where app.stats.total > 0:
            return "Indexing, \(Int(Double(app.stats.done) / Double(app.stats.total) * 100))%. Suggestions get better as it goes."
        default:
            return app.counts.ranked == 0 && app.counts.embedded > 0 ? "esoji hasn't ranked your photos yet; for now these go by the lens alone." : nil
        }
    }

    // MARK: Undo for Not This One

    @ViewBuilder private var undoBar: some View {
        if let r = model.lastRejected {
            HStack(spacing: 12) {
                Text(r.ids.count == 1 ? "Won't suggest it again" : "Won't suggest these \(r.ids.count) again")
                    .font(.subheadline.weight(.medium))
                Button("Undo") { model.undoReject() }.font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 24)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task(id: r.ids) {
                try? await Task.sleep(for: .seconds(4))
                withAnimation { model.clearUndo() }
            }
        }
    }

    // MARK: Empty states: one plain sentence and one useful action each

    @ViewBuilder private var emptyState: some View {
        if model.loading {
            ProgressView("Finding your best photos…")
        } else if app.photoAccess != .authorized, app.photoAccess != .limited, app.photoAccess != .notDetermined {
            PhotosAccessView()
        } else if app.indexState != .ready {
            ContentUnavailableView {
                Label("The Index Isn't Open", systemImage: "hourglass")
            } description: {
                Text("Suggestions appear once the index is open. Settings shows what's happening.")
            } actions: { settingsButton }
        } else if app.counts.embedded == 0 {
            ContentUnavailableView {
                Label("Nothing Is Indexed Yet", systemImage: "heart")
            } description: {
                Text("esoji suggests your best photos once it has looked at them, on this device. Start indexing in Settings, or leave it to run overnight while your device charges.")
            } actions: { settingsButton }
        } else if model.needsModel, app.phase != .ready {
            ContentUnavailableView {
                Label("The Image Model Is Loading", systemImage: "hourglass")
            } description: {
                Text("Lenses need the model to read their words. Everything works without it: the best of each moment, by how well made each photo is.")
            } actions: {
                Button("Show Everything") { model.setLens("everything") }.buttonStyle(.borderedProminent).tint(.pink)
            }
        } else if let n = model.note {
            ContentUnavailableView {
                Label("No Suggestions", systemImage: "heart")
            } description: { Text(n) } actions: {
                Button("Try Again") { model.load() }.buttonStyle(.borderedProminent).tint(.pink)
            }
        } else if model.loaded {
            ContentUnavailableView {
                Label("No Suggestions Right Now", systemImage: "heart")
            } description: {
                Text(taste.basedOnTitle == nil
                     ? "esoji suggests from the last 6 months. Favorites and photos you said no to aren't suggested again."
                     : "Nothing recent looks enough like \(taste.basedOnTitle!) yet.")
            } actions: {
                if taste.basedOnTitle != nil {
                    Button("Base It on Your Favorites") { model.setBasedOn("hearts") }.buttonStyle(.borderedProminent).tint(.pink)
                } else if model.lens != "everything" || model.prompt != nil {
                    Button("Show Everything") { model.setLens("everything") }.buttonStyle(.borderedProminent).tint(.pink)
                }
            }
        }
    }

    private var settingsButton: some View {
        Button("Open Settings") { library.showingSettings = true }.buttonStyle(.borderedProminent)
    }
}
