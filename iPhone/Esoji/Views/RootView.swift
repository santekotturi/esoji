import Photos
import SwiftUI

/// The app: Home (what's waiting on a decision) at the root of one navigation stack; every other screen is pushed
/// from it: Suggested Favorites' deck and its See All grid, Duplicates, Search (the top button), and the Library grid,
/// Collections and Find More Like These (Home's Browse menu). Settings and the Taste Machine are sheets. Design and
/// sources: docs/iphone-design.md.
struct RootView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @State private var deck = SuggestedDeck.shared

    var body: some View {
        @Bindable var library = library
        NavigationStack(path: $library.path) {
            HomeView().routes()
        }
        .onChange(of: app.photoAccess, initial: true) { _, access in
            if access == .authorized || access == .limited { library.load() }
        }
        .onChange(of: app.indexState, initial: true) { _, s in
            if s == .ready { Task { await TasteModel.shared.refreshSets() } }
            deck.prepare()
        }
        // The deck is built as soon as there's something to rank, in the background of Home (never blocking it).
        .onChange(of: app.counts.embedded > 0) { deck.prepare() }
        .onChange(of: app.phase) { _, p in if p == .ready { deck.prepare() } }
        .onChange(of: app.rankGeneration) { deck.rankChanged() }
        .sheet(isPresented: Bindable(TasteModel.shared).playing) { ThisOrThatView() }
        .sheet(isPresented: $library.showingSettings) { SettingsSheet() }
        .modifier(SetDialogs())
    }
}

/// The Library grid: every photo, your favorites or your videos (the filter button at the top right).
struct LibraryRoot: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        GalleryScreen(source: library.filter.source, title: "Library", controls: AnyView(LibraryFilterMenu()))
            .id(library.filter)
    }
}

/// Search, pushed from Home's top button: the field sits under the title, focused when Search opens with nothing
/// searched yet (Recents and searches to try below it).
struct SearchRoute: View {
    @State private var text = SearchModel.shared.query ?? ""
    @FocusState private var focused: Bool

    var body: some View {
        SearchScreen(text: $text)
            .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Describe a photo")
            .searchFocused($focused)
            .onSubmit(of: .search) { SearchScreen.submit(text) }
            .onAppear { if SearchModel.shared.query == nil { focused = true } }
    }
}

extension View {
    /// The screens Home can push (and they, each other).
    func routes() -> some View {
        navigationDestination(for: Route.self) { RouteView(route: $0) }
    }
}

struct RouteView: View {
    let route: Route
    @Environment(LibraryModel.self) private var library

    var body: some View {
        switch route {
        case .suggested:
            SuggestedDeckScreen()
        case .suggestedAll:
            SuggestedScreen()
        case .daily:
            DailyDeckScreen()
        case .library:
            LibraryRoot()
        case .collections:
            CollectionsView()
        case .search:
            SearchRoute()
        case .likeThese:
            LikeTheseScreen(savedID: nil)
        case .set(let id):
            LikeTheseScreen(savedID: id)
        case .sets:
            AllSetsView()
        case .albums:
            AllAlbumsView()
        case .mediaTypes:
            AllMediaTypesView()
        case .utilities:
            AllUtilitiesView()
        case .duplicates:
            DupDeckScreen(kind: "duplicates")
        case .similar:
            DupDeckScreen(kind: "similar")
        case .dupList(let kind):
            DuplicatesScreen(kind: kind)
        case .dupTray(let kind):
            DupTrayScreen(kind: kind)
        case .receipts:
            ReceiptsScreen()
        case .moment(let id):
            MomentScreen(photoID: id)
        case .people:
            PeopleScreen()
        case .person(let id):
            PersonReviewScreen(personID: id)
        case .hiddenByEsoji:
            HiddenByEsojiScreen()
        default:
            if let source = route.gallerySource {
                GalleryScreen(source: source, title: library.title(of: route))
            }
        }
    }
}

/// Settings, as a sheet (Photos and Maps keep theirs behind one button): waiting photos and Process Now at the top,
/// the test app's index and debug screen under Details.
struct SettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SettingsView()
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .confirm) { dismiss() }
                    }
                }
        }
    }
}

/// What indexing is doing, at a glance (Collections' subtitle and the Settings button's value).
@MainActor
func indexStatus(_ app: AppModel) -> String? {
    if case .converting(let done, let total) = app.indexState, total > 0 {
        return "Updating index \(Int(Double(done) / Double(total) * 100))%"
    }
    if case .failed = app.indexState { return "Needs attention" }
    if app.isIndexing, app.stats.total > 0 {
        return "Indexing \(Int(Double(app.stats.done) / Double(app.stats.total) * 100))%"
    }
    switch app.phase {
    case .downloading: return "Downloading the model"
    case .loading: return "Loading the model"
    case .failed: return "Needs attention"
    default: return nil
    }
}

/// Rename… and Delete… for saved sets, from Collections or the set's screen. Deleting a set removes esoji's record of
/// it (its name and what it learned, rows in the index); no photo is deleted, and the dialog says so.
struct SetDialogs: ViewModifier {
    @State private var taste = TasteModel.shared

    func body(content: Content) -> some View {
        content
            .alert("Rename Set", isPresented: Binding(get: { taste.renaming != nil }, set: { if !$0 { taste.renaming = nil } }),
                   presenting: taste.renaming) { s in
                TextField("Name", text: $taste.nameDraft)
                Button("Rename") { Task { await taste.rename(s, to: taste.nameDraft) } }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete the set “\(taste.deleting?.name ?? "")”?",
                                isPresented: Binding(get: { taste.deleting != nil }, set: { if !$0 { taste.deleting = nil } }),
                                titleVisibility: .visible, presenting: taste.deleting) { s in
                Button("Delete Set", role: .destructive) { Task { await taste.delete(s) } }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This deletes only esoji's set: its name and what it learned. No photos are deleted. They stay in your library as they are.")
            }
            .alert("Couldn't Save the Set", isPresented: Binding(get: { taste.errorMessage != nil }, set: { if !$0 { taste.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(taste.errorMessage ?? "")
            }
    }
}
