import Photos
import SwiftUI

/// A library section or album: its grid, made once per visit (PhotoKit fetches lazily, so this is cheap).
struct GalleryScreen: View {
    let source: GallerySource
    let title: String
    /// A glass button beside Select (Library's filter).
    var controls: AnyView?
    @Environment(AppModel.self) private var app
    @State private var model: GalleryModel?

    var body: some View {
        Group {
            switch app.photoAccess {
            case .authorized, .limited:
                if let model {
                    GalleryContent(model: model, title: title, subtitle: subtitle(model), controls: controls,
                                   screenMenu: albumMenu(model)) {
                        ContentUnavailableView(emptyTitle, systemImage: emptyIcon)
                    }
                } else {
                    Color.clear.onAppear { model = GalleryModel(source: source) }
                }
            case .notDetermined:
                ProgressView()
            default:
                PhotosAccessView()
            }
        }
        .navigationTitle(title)
    }

    /// Under the title: the dates of the photos on screen for the whole library (nil here: the grid reports them), the
    /// count for a filter or an album ("4 Favorites", "120 Items"), as Photos does when a filter is on.
    private func subtitle(_ model: GalleryModel) -> String? {
        let n = model.list.count
        switch source {
        case .all, .results: return nil
        case .favorites: return n == 1 ? "1 Favorite" : "\(n.formatted()) Favorites"
        case .videos: return n == 1 ? "1 Video" : "\(n.formatted()) Videos"
        case .album: return n == 1 ? "1 Item" : "\(n.formatted()) Items"
        }
    }

    @Environment(LibraryModel.self) private var library

    /// An album's … menu: Find More Like This Album (its photos as the set).
    private func albumMenu(_ model: GalleryModel) -> [GalleryAction] {
        guard case .album = source else { return [] }
        return [GalleryAction(id: "more-album", title: "Find More Like This Album", icon: "square.stack.3d.up") { _ in
            let ids = (0..<model.list.count).map { model.list[$0].localIdentifier }
            guard !ids.isEmpty else { return }
            LikeTheseModel.shared.start(localIds: ids, from: "“\(title)”")
            library.open(.likeThese)
        }]
    }

    private var emptyTitle: String {
        switch source {
        case .favorites: "No Favorites"
        case .videos: "No Videos"
        case .album: "This Album Is Empty"
        default: "No Photos"
        }
    }

    private var emptyIcon: String {
        switch source {
        case .favorites: "heart"
        case .videos: "video"
        default: "photo.on.rectangle"
        }
    }
}

/// Photos access is off: say so, with the way to turn it on.
struct PhotosAccessView: View {
    var body: some View {
        ContentUnavailableView {
            Label("Photos Access Is Off", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text("esoji shows and searches the photos on this device. Turn on access in Settings › Apps › esoji › Photos.")
        } actions: {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

/// The grid with its toolbar, select mode and actions, and the viewer. Shared by galleries and search results.
///
/// The top row is Photos' Library header: a large title with a subtitle under it at the left (the dates of the photos
/// on screen, or the screen's own line: a count, the lens), and at the right one or two glass buttons (the screen's
/// filter or lens, its … menu) and Select. Photos scroll under it, kept legible by the system's scroll edge effect;
/// at rest the first row starts below it. Nothing sits at the bottom; in select mode the selection's toolbar appears
/// there (Share, the count, the actions), as in Photos.
struct GalleryContent<Empty: View>: View {
    @Bindable var model: GalleryModel
    let title: String
    /// Under the title. nil: the dates of the photos on screen (chronological grids), or nothing.
    var subtitle: String?
    /// A glass button beside Select (Library's filter, Suggested's lens).
    var controls: AnyView?
    /// The screen's … menu in the toolbar (Find More Like This Album, Save Set…, Rename…, Delete…, Show Weaker).
    var screenMenu: [GalleryAction] = []
    @ViewBuilder var empty: () -> Empty

    @Environment(LibraryModel.self) private var library
    @State private var pickingAlbum = false
    @State private var share: ShareItems?
    @State private var busy: String?
    @State private var toast: String?
    @State private var errorMessage: String?

    var body: some View {
        GalleryGrid(model: model)
            .ignoresSafeArea()
            // Photos' header over photos: a dark gradient from the top edge, with the title and buttons in light.
            .overlay(alignment: .top) {
                if model.underHeader {
                    LinearGradient(colors: [.black.opacity(0.6), .black.opacity(0.35), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 170)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.underHeader)
            .overlay {
                if model.list.count == 0 { empty() }
            }
            .overlay {
                if let busy {
                    ProgressView(busy).padding(20).glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle(title)
            .modifier(Subtitle(text: subtitle ?? model.visibleRange))
            // Photos' header: the large title on the same row as the buttons, not in a band of its own.
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbarColorScheme(model.underHeader ? .dark : nil, for: .navigationBar)
            .navigationBarBackButtonHidden(model.selecting)
            .toolbar { toolbar }
            .toolbar(model.selecting ? .visible : .hidden, for: .bottomBar)
            .onDisappear { if model.selecting { model.selecting = false } }
            .fullScreenCover(isPresented: Binding(get: { model.viewerIndex != nil },
                                                  set: { if !$0 { model.viewerIndex = nil } }),
                             onDismiss: { model.viewerClosed() }) {
                ViewerView(model: model, actions: { ids in actions(for: ids).filter(\.inViewer) })
            }
            .onAppear {
                model.allActions = { ids in actions(for: ids) + [favoriteAction(ids)] }
                if model.hearts { model.onHeart = { asset in Task { await heart(asset) } } }
            }
            .sheet(isPresented: $pickingAlbum) {
                AlbumPicker(count: model.selected.count) { choice in Task { await addToAlbum(choice) } }
            }
            .sheet(item: $share) { ShareSheet(items: $0.urls) }
            .alert("Couldn't change the photos", isPresented: Binding(get: { errorMessage != nil },
                                                                     set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
    }

    private var selectionTitle: String {
        switch model.selected.count {
        case 0: "Select Items"
        case 1: "1 Selected"
        case let n: "\(n.formatted()) Selected"
        }
    }

    /// The screen's actions for these photos, then Find More Like These (any grid, any number of photos).
    private func actions(for ids: [String]) -> [GalleryAction] {
        (model.actions?(ids) ?? []) + [findMoreAction(ids)]
    }

    private func findMoreAction(_ ids: [String]) -> GalleryAction {
        GalleryAction(id: "more", title: ids.count == 1 ? "Find More Like This" : "Find More Like These",
                      icon: "square.stack.3d.up") { ids in findMore(ids) }
    }

    /// Favorite or Unfavorite for the long-press menu (the viewer has its own heart).
    private func favoriteAction(_ ids: [String]) -> GalleryAction {
        let assets = PhotoSource.assets(ids)
        let on = !assets.allSatisfy(\.isFavorite)
        return GalleryAction(id: "favorite", title: on ? "Favorite" : "Unfavorite", icon: on ? "heart" : "heart.slash", inViewer: false) { _ in
            Task { await setFavorite(assets, on) }
        }
    }

    private func findMore(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        // In the grid's order when they're all in a ranked list; otherwise as selected.
        let order = model.items.map(\.localIdentifier)
        let wanted = Set(ids)
        let sorted = order.filter(wanted.contains)
        let seed = sorted.count == ids.count ? sorted : ids
        LikeTheseModel.shared.start(localIds: seed, from: seed.count == 1 ? "this photo" : "these \(seed.count) photos")
        model.selecting = false
        model.viewerIndex = nil
        library.open(.likeThese)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if model.selecting {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close) { model.selecting = false }
                    .accessibilityLabel("Cancel")
            }
            // The selection's toolbar, where the tab bar was: Share, the count, then what to do with them.
            ToolbarItem(placement: .bottomBar) {
                Button { Task { await shareSelected() } } label: { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share")
                    .disabled(model.selected.isEmpty)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Text(selectionTitle)
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    // Never squeezed: when the bar is short of room, the low-priority actions overflow instead.
                    .fixedSize()
                    .padding(.horizontal, 6)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItemGroup(placement: .bottomBar) {
                // The screen's own (Not This One; Add to the Set, Not Like These), then Favorite.
                ForEach(model.actions?(Array(model.selected)) ?? []) { a in
                    Button(role: a.destructive ? .destructive : nil) { a.run(Array(model.selected)) } label: {
                        Label(a.title, systemImage: a.icon)
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityLabel(a.title)
                    .disabled(model.selected.isEmpty)
                }
                Menu {
                    Button { Task { await favorite(true) } } label: { Label("Favorite", systemImage: "heart") }
                    Button { Task { await favorite(false) } } label: { Label("Unfavorite", systemImage: "heart.slash") }
                } label: {
                    Label("Favorite", systemImage: "heart").labelStyle(.iconOnly)
                }
                .accessibilityLabel("Favorite")
                .disabled(model.selected.isEmpty)
            }
            // When the bar is short of room (a narrow phone, large text), these move into its overflow menu first.
            ToolbarItemGroup(placement: .bottomBar) {
                Button { pickingAlbum = true } label: { Label("Add to Album", systemImage: "rectangle.stack.badge.plus") }
                    .labelStyle(.iconOnly)
                    .accessibilityLabel("Add to Album")
                    .disabled(model.selected.isEmpty)
                let more = findMoreAction(Array(model.selected))
                Button { more.run(Array(model.selected)) } label: { Label(more.title, systemImage: more.icon) }
                    .labelStyle(.iconOnly)
                    .accessibilityLabel(more.title)
                    .disabled(model.selected.isEmpty)
            }
            .visibilityPriority(.low)
        } else {
            if let controls {
                ToolbarItem(placement: .topBarTrailing) { controls }
            }
            if !screenMenu.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(screenMenu) { a in
                            Button(role: a.destructive ? .destructive : nil) { a.run([]) } label: { Label(a.title, systemImage: a.icon) }
                        }
                    } label: {
                        Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("More")
                }
            }
            if model.list.count > 0 {
                // Text and a symbol are never one group (WWDC25 356): Select stands apart.
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Select") { model.selecting = true }
                }
            }
        }
    }

    // MARK: Actions (each from a tap)

    private func favorite(_ on: Bool) async {
        await setFavorite(model.selectedAssets, on)
    }

    private func setFavorite(_ assets: [PHAsset], _ on: Bool) async {
        do {
            try await PhotoActions.setFavorite(assets, on)
            model.selecting = false
            show(on ? "Favorited \(count(assets.count))" : "Unfavorited \(count(assets.count))")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// A thumbnail's heart: favorite or unfavorite that one photo, from the tap (the heart fills when Photos says so).
    private func heart(_ asset: PHAsset) async {
        do { try await PhotoActions.setFavorite([asset], !asset.isFavorite) }
        catch { errorMessage = error.localizedDescription }
    }

    private func addToAlbum(_ choice: AlbumChoice) async {
        let assets = model.selectedAssets
        do {
            switch choice {
            case .existing(let album):
                try await PhotoActions.add(assets, toAlbum: album.id)
                show("Added \(count(assets.count)) to “\(album.title)”")
            case .new(let title):
                try await PhotoActions.addToNewAlbum(assets, title: title)
                show("Added \(count(assets.count)) to the new album “\(title)”")
            }
            model.selecting = false
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func shareSelected() async {
        let assets = model.selectedAssets
        guard !assets.isEmpty, busy == nil else { return }
        busy = "Preparing \(count(assets.count))…"
        let urls = await ShareExport.files(for: assets)
        busy = nil
        if !urls.isEmpty { share = ShareItems(urls: urls) }
    }

    private func count(_ n: Int) -> String { n == 1 ? "1 item" : "\(n.formatted()) items" }

    private func show(_ message: String) {
        withAnimation { toast = message }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            withAnimation { if toast == message { toast = nil } }
        }
    }
}
