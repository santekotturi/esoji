import Photos
import SwiftUI

/// Search, the tab bar's search tab: instant results from the words as typed, refined by Apple Intelligence when it's on
/// (SearchModel), in the same grid and viewer as the library. The field is the tab bar's own (it takes the bar's place
/// at the bottom, within reach). Before a search: Recents and a few searches to try (SearchHome), as in Photos. What
/// was understood, the refining, the place notice and the strong / weaker split float under the header in one glass
/// card; strong matches come first and the weaker ones are folded away, as on the Mac.
struct SearchScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    /// The tab bar's search field (RootView's `searchable`).
    @Binding var text: String
    @State private var search = SearchModel.shared
    @State private var askingPlace = false

    var body: some View {
        GalleryContent(model: search.gallery, title: "Search", subtitle: subtitle, screenMenu: menu) { emptyState }
            .floatingStatus(inset: { search.gallery.topInset = $0 }) { status }
            .animation(.smooth(duration: 0.25), value: statusKey)
            .onAppear {
                if let q = search.query, text.isEmpty { text = q }
                OnDeviceSearch.prewarm()
            }
            // Clearing the field (or its ×) goes back to Recents and the searches to try, as in Photos.
            .onChange(of: text) { _, t in if t.isEmpty, search.query != nil, !search.searching { search.clear() } }
            // Each search, with its top result, joins Recents.
            .onChange(of: search.searching) { _, busy in
                if !busy, let q = search.query { RecentSearches.shared.add(q, cover: search.shown.first?.localIdentifier) }
            }
            .confirmationDialog("Look up “\(search.placeNeedsSetting ?? "")” with Apple Maps?", isPresented: $askingPlace,
                                titleVisibility: .visible) {
                Button("Turn On") { search.turnOnPlaceLookup() }
                // Not the cancel role: a popover hides that button, and Not Now is a real choice (it hides the notice
                // for this search). Tapping outside only closes the question.
                Button("Not Now") { search.placeNoticeDismissed = true }
            } message: {
                Text("To search by place, esoji needs to know where it is. " + PlaceNotice.whatIsSent
                     + " You can change this in Settings › Places. Until then, these results aren’t filtered by place.")
            }
    }

    /// Under the title: the words searched for.
    private var subtitle: String? { search.query.map { "“\($0)”" } }

    /// A recent search or one to try: into the field, then searched.
    private func runSearch(_ q: String) {
        text = q
        // The keyboard goes, as after the Search key, so the results aren't under it; the field keeps the words.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        Self.submit(q)
    }

    /// The … menu: the weaker matches, when there are some (also in the card).
    private var menu: [GalleryAction] {
        guard search.query != nil, search.strong > 0, search.weaker > 0 else { return [] }
        return [GalleryAction(id: "weaker", title: search.showWeaker ? "Hide \(search.weaker.formatted()) Weaker Matches"
                                                                     : "Show \(search.weaker.formatted()) Weaker Matches",
                              icon: search.showWeaker ? "eye.slash" : "eye") { _ in search.showWeaker.toggle() }]
    }

    /// The search field's Search key.
    static func submit(_ text: String) {
        let app = AppModel.shared
        guard app.phase == .ready, app.indexState == .ready, app.counts.embedded > 0 else { return }
        SearchModel.shared.run(text)
    }

    // MARK: Floating over the grid

    /// Changes when the card's content does (for its animation).
    private var statusKey: String {
        [search.placeNeedsSetting, search.lookingUp, search.pending.map { "p\($0.strong)" }, search.refining ? "r" : nil,
         search.understood, search.placeLine, search.note, "\(search.strong)/\(search.weaker)/\(search.showWeaker)"]
            .map { $0 ?? "" }.joined(separator: "|")
    }

    /// One glass card: first the thing that needs a decision or is happening (place notice, refined results ready,
    /// looking up, refining), then what was understood (and the place, when it didn't filter), then the strong / weaker
    /// split. Its buttons are plain: no glass on glass.
    @ViewBuilder private var status: some View {
        if search.query != nil, !search.searching || search.lookingUp != nil, hasStatus {
            FloatingStatus {
                VStack(alignment: .leading, spacing: 6) {
                    if let name = search.placeNeedsSetting {
                        Button { askingPlace = true } label: {
                            row("mappin.and.ellipse", "To search by place, esoji needs to look up “\(name)” with Apple Maps.",
                                trailing: "Turn On…", primary: true)
                        }
                    }
                    if let name = search.lookingUp {
                        progress("Looking up “\(name)” with Apple Maps…")
                    }
                    if let p = search.pending {
                        Button { search.showPending() } label: {
                            row("sparkles", "Refined results ready · \(p.strong.formatted()) strong", trailing: "Show", primary: true)
                        }
                    } else if search.refining {
                        progress("Quick results · refining with Apple Intelligence…")
                    }
                    if let u = search.understood {
                        Text(u).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                    if let line = search.placeLine {
                        if search.placeFailed {
                            Button { search.retry() } label: { row("mappin.slash", line, trailing: "Try Again", primary: false) }
                        } else {
                            row("mappin.slash", line, trailing: nil, primary: false)
                        }
                    }
                    if let n = search.note {
                        Text(n).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    if search.strong == 0, !search.all.isEmpty, !search.searching {
                        Text("Nothing clearly matches. Closest \(search.all.count.formatted()):").foregroundStyle(.secondary)
                    } else if search.weaker > 0 {
                        Button { search.showWeaker.toggle() } label: {
                            Label(search.showWeaker ? "Hide \(search.weaker.formatted()) weaker matches"
                                                    : "\(search.strong.formatted()) strong · show \(search.weaker.formatted()) weaker",
                                  systemImage: search.showWeaker ? "chevron.down" : "chevron.right")
                                .fontWeight(.medium)
                                .frame(minHeight: 28)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var hasStatus: Bool {
        search.refining || search.pending != nil || search.understood != nil || search.note != nil || search.weaker > 0
            || search.placeNeedsSetting != nil || search.placeLine != nil || search.lookingUp != nil
            || (search.strong == 0 && !search.all.isEmpty)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
    }

    /// An icon, a line, and what tapping it does (a word at the trailing end).
    private func row(_ icon: String, _ text: String, trailing: String?, primary: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(primary ? Color.accentColor : .secondary)
            Text(text).foregroundStyle(primary ? .primary : .secondary).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if let trailing {
                Spacer(minLength: 4)
                Text(trailing).fontWeight(.semibold).foregroundStyle(Color.accentColor)
            }
        }
        .frame(minHeight: 28)
        .contentShape(.rect)
    }

    // MARK: Empty states

    @ViewBuilder private var emptyState: some View {
        if search.searching {
            ProgressView("Searching…")
        } else if app.photoAccess != .authorized, app.photoAccess != .limited, app.photoAccess != .notDetermined {
            PhotosAccessView()
        } else if case .converting(let done, let total) = app.indexState {
            ContentUnavailableView {
                Label("Updating the Index", systemImage: "arrow.triangle.2.circlepath")
            } description: {
                Text("esoji is moving its index to a new format, once. Your indexed photos are kept.")
            } actions: {
                ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 200)
            }
        } else if case .failed = app.indexState {
            ContentUnavailableView {
                Label("The Index Can't Be Used", systemImage: "exclamationmark.triangle")
            } description: {
                Text("Search is off until it's fixed. Settings says why; nothing was deleted.")
            } actions: {
                settingsButton
            }
        } else if app.phase != .ready || app.indexState != .ready {
            notReady
        } else if app.counts.embedded == 0 {
            ContentUnavailableView {
                Label("Nothing Is Indexed Yet", systemImage: "sparkle.magnifyingglass")
            } description: {
                Text("Search finds photos by what's in them. esoji first reads each photo once, on this device. Start indexing in Settings, or leave it to run overnight while your device charges.")
            } actions: {
                settingsButton
            }
        } else if let q = search.query {
            ContentUnavailableView.search(text: q)
        } else {
            SearchHome(run: runSearch)
        }
    }

    @ViewBuilder private var notReady: some View {
        switch app.phase {
        case .downloading, .loading:
            ContentUnavailableView {
                Label("The Search Model Is Loading", systemImage: "hourglass")
            } description: {
                Text(app.phase == .downloading
                     ? "esoji is downloading its image model (once). Search works when it's done."
                     : "The first load can take a minute or two. Search works when it's done.")
            } actions: {
                ProgressView()
                settingsButton
            }
        default:
            ContentUnavailableView {
                Label("Search Isn't Ready", systemImage: "exclamationmark.magnifyingglass")
            } description: {
                Text("The search model or the index isn't loaded. Settings shows what's happening.")
            } actions: {
                settingsButton
            }
        }
    }

    private var settingsButton: some View {
        Button("Open Settings") { library.showingSettings = true }
            .buttonStyle(.borderedProminent)
    }
}

/// When a search names a place and Settings › Places is off, the card says so and Turn On… asks first, with this:
/// what would be sent. The results meanwhile aren't filtered by place.
enum PlaceNotice {
    /// The same sentence as under the setting in Settings.
    static let whatIsSent = "Only the place name you type is sent to Apple. Your photos, where they were taken and the rest of your search are never sent."
}
