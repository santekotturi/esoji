import Photos
import SwiftUI

/// Collections (from Home's Browse menu), in the shape of Photos' Collections: a large title with indexing's status
/// under it; then rows of rounded cards that scroll sideways, each a cover photo with its name at the bottom left.
/// First Favorites and the Taste Machine; then "Sets ›" (the unsaved set and the saved ones) and "Albums ›" as cards, and
/// "Media Types ›" (Videos, Screenshots, Live Photos…) and "Utilities ›" (Duplicates, Similar Shots, Receipts &
/// Documents) as Photos' compact rows with a count. A section's header opens all of it; its chevron folds it away.
/// Empty sections and empty entries aren't shown.
struct CollectionsView: View {
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @AppStorage("CollectionsSetsOpen") private var setsOpen = true
    @AppStorage("sidebarAlbumsOpen") private var albumsOpen = true
    @AppStorage("CollectionsMediaTypesOpen") private var mediaOpen = true
    @AppStorage("CollectionsUtilitiesOpen") private var utilitiesOpen = true
    @State private var taste = TasteModel.shared
    @State private var media = MediaTypesModel.shared
    @State private var cleanup = CleanupModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                CardRow {
                    NavigationLink(value: Route.favorites) {
                        CollectionCard(title: "Favorites", cover: { Covers.latest(.favorites) })
                    }
                    Button { taste.playing = true } label: {
                        CollectionCard(title: "Taste Machine", detail: app.counts.pairs > 0 ? "\(app.counts.pairs.formatted()) picks" : nil,
                                       symbol: "rectangle.on.rectangle.angled", cover: nil)
                    }
                }
                if hasSets {
                    CollectionSection(title: "Sets", route: .sets, open: $setsOpen) {
                        CardRow { SetCards() }
                    }
                }
                if !library.albums.isEmpty {
                    CollectionSection(title: "Albums", route: .albums, open: $albumsOpen) {
                        CardRow {
                            ForEach(library.albums) { album in
                                NavigationLink(value: Route.album(album.id)) { AlbumCard(album: album) }
                            }
                        }
                    }
                }
                if !media.types.isEmpty {
                    CollectionSection(title: "Media Types", route: .mediaTypes, open: $mediaOpen) {
                        CompactShelf(entries: media.types.map { CompactEntry(route: .mediaType($0.id), title: $0.title, icon: $0.icon, count: $0.count) })
                    }
                }
                let utilities = utilityEntries(cleanup)
                let note = utilitiesNote(app, cleanup)
                if !utilities.isEmpty || note != nil {
                    CollectionSection(title: "Utilities", route: .utilities, open: $utilitiesOpen) {
                        if !utilities.isEmpty { CompactShelf(entries: utilities) }
                        if let note {
                            Text(note).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 20)
                        }
                    }
                }
            }
            .padding(.vertical, 8)
            .buttonStyle(.plain)
        }
        .navigationTitle("Collections")
        .modifier(Subtitle(text: indexStatus(app)))
        .onAppear { media.start(); cleanup.refreshIfNeeded() }
        .onChange(of: app.rankGeneration) { cleanup.refreshIfNeeded() }
        .onChange(of: app.indexGeneration) { cleanup.refreshIfNeeded() }
        .onChange(of: app.indexState) { cleanup.refreshIfNeeded() }
        .toolbarTitleDisplayMode(.inlineLarge)
    }

    private var hasSets: Bool { !taste.saved.isEmpty || !LikeTheseModel.shared.unsaved.positives.isEmpty }
}

/// The unsaved set (when there is one), then the saved sets, as cards; each set's card keeps Rename… and Delete Set…
/// in its context menu.
struct SetCards: View {
    @State private var taste = TasteModel.shared
    @State private var likeThese = LikeTheseModel.shared

    var body: some View {
        if let first = likeThese.unsaved.positives.last {
            NavigationLink(value: Route.likeThese) {
                CollectionCard(title: "Unsaved Set", detail: "\(likeThese.unsaved.positives.count.formatted())",
                               cover: { await Covers.photo(uuid: first) })
            }
        }
        ForEach(taste.saved, id: \.id) { s in
            NavigationLink(value: Route.set(s.id)) {
                CollectionCard(title: s.name, detail: s.count.formatted(), cover: { await Covers.set(s.id) })
            }
            .contextMenu {
                Button { taste.nameDraft = s.name; taste.renaming = s } label: { Label("Rename…", systemImage: "pencil") }
                Button(role: .destructive) { taste.deleting = s } label: { Label("Delete Set…", systemImage: "minus.circle") }
            }
        }
    }
}

struct AlbumCard: View {
    let album: AlbumInfo
    var body: some View {
        CollectionCard(title: album.title, detail: album.count.formatted(), cover: { Covers.album(album.id) })
    }
}

/// A section: a bold header that opens the whole section ("Albums ›"), and a chevron at the right that folds it.
struct CollectionSection<Content: View>: View {
    let title: String
    let route: Route
    @Binding var open: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                NavigationLink(value: route) {
                    HStack(spacing: 6) {
                        Text(title).font(.title2.bold())
                        Image(systemName: "chevron.right").font(.title3.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .contentShape(.rect)
                }
                .accessibilityHint("Shows every one")
                Spacer()
                Button {
                    withAnimation(.smooth(duration: 0.25)) { open.toggle() }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.bold))
                        .rotationEffect(.degrees(open ? 0 : -90))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .foregroundStyle(.tint)
                .accessibilityLabel(open ? "Hide \(title)" : "Show \(title)")
            }
            .padding(.horizontal, 20)
            if open { content() }
        }
    }
}

/// Cards in a row that scrolls sideways, lined up with the headers.
struct CardRow<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 10) { content() }
                .scrollTargetLayout()
                .padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned)
    }
}

/// A rounded card: a cover photo (loaded when the card appears), or a symbol, with the name at the bottom left over a
/// soft shade, as Photos' collection cards.
struct CollectionCard: View {
    let title: String
    var detail: String?
    var symbol: String?
    let cover: (@MainActor () async -> PHAsset?)?
    @ScaledMetric(relativeTo: .headline) private var side: CGFloat = 150
    @State private var image: UIImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle().fill(.quaternary)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
                    .frame(width: side, height: side).clipped()
                    .transition(.opacity)
            } else if let symbol {
                Image(systemName: symbol).font(.system(size: side * 0.28, weight: .regular)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            LinearGradient(colors: [.clear, .black.opacity(image == nil ? 0 : 0.5)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline).lineLimit(2)
                if let detail { Text(detail).font(.caption.weight(.semibold)).monospacedDigit().opacity(0.85) }
            }
            .foregroundStyle(image == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .multilineTextAlignment(.leading)
            .padding(12)
        }
        .frame(width: side, height: side)
        .clipShape(.rect(cornerRadius: 24, style: .continuous))
        .contentShape(.rect(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(detail ?? "")
        .accessibilityAddTraits(.isButton)
        .task {
            guard image == nil, let cover, let asset = await cover() else { return }
            let loaded = await Covers.image(asset, side: side)
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}

/// A row of Photos' Media Types or Utilities: an icon, the name and the count, opening its grid.
struct CompactEntry: Identifiable, Hashable {
    var id: Route { route }
    let route: Route
    let title: String
    let icon: String
    let count: Int
}

/// Utilities that have something in them (Photos hides nothing here, but an empty utility in esoji is just a promise).
@MainActor
func utilityEntries(_ c: CleanupModel) -> [CompactEntry] {
    var out: [CompactEntry] = []
    if !c.duplicates.isEmpty { out.append(CompactEntry(route: .duplicates, title: "Duplicates", icon: "square.on.square", count: c.duplicates.count)) }
    if !c.similar.isEmpty { out.append(CompactEntry(route: .similar, title: "Similar Shots", icon: "square.stack", count: c.similar.count)) }
    if !c.utility.isEmpty { out.append(CompactEntry(route: .receipts, title: "Receipts & Documents", icon: "doc.text.viewfinder", count: c.utility.count)) }
    return out
}

/// Why a utility isn't there yet, when it's because the index doesn't have what it needs.
@MainActor
func utilitiesNote(_ app: AppModel, _ c: CleanupModel) -> String? {
    guard app.indexState == .ready, c.loaded else { return nil }
    var notes: [String] = []
    if app.counts.embedded == 0 {
        notes.append("Duplicates and Similar Shots appear once esoji has indexed your photos.")
    } else if !c.ranked {
        notes.append("Duplicates and Similar Shots appear after esoji's ranking pass, which runs when indexing finishes.")
    }
    if !c.qualityChecked, app.counts.qualityTodo > 0 {
        notes.append("Receipts & Documents appear once esoji has checked your photos' quality.")
    }
    return notes.isEmpty ? nil : notes.joined(separator: " ")
}

/// Photos' compact shelf: two columns of rounded rows, up to three rows high, scrolling sideways when there are more.
struct CompactShelf: View {
    let entries: [CompactEntry]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Column by column, as Photos fills it: the first three down the left, the next three beside them.
        let columns = stride(from: 0, to: entries.count, by: 3).map { Array(entries[$0..<min($0 + 3, entries.count)]) }
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 10) {
                ForEach(columns, id: \.first) { column in
                    VStack(spacing: 10) {
                        ForEach(column) { e in
                            NavigationLink(value: e.route) { CompactTile(entry: e) }
                        }
                    }
                    // As wide as Photos makes them: on a phone the next column peeks in from the right edge.
                    // With accessibility text sizes, one column as wide as the screen, so names don't break mid-word.
                    .containerRelativeFrame(.horizontal) { w, _ in typeSize.isAccessibilitySize ? w - 40 : min(w - 40, max((w - 50) / 2, 240)) }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 20)
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, 0)
    }
}

struct CompactTile: View {
    let entry: CompactEntry
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 26

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.icon)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: iconWidth)
            Text(entry.title).font(.body).lineLimit(2)
            Spacer(minLength: 4)
            Text(entry.count.formatted()).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12, style: .continuous))
        .contentShape(.rect(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(entry.title)
        .accessibilityValue(entry.count == 1 ? "1 item" : "\(entry.count.formatted()) items")
        .accessibilityAddTraits(.isButton)
    }
}

/// Every media type as a list (the header of Collections' Media Types).
struct AllMediaTypesView: View {
    @State private var media = MediaTypesModel.shared

    var body: some View {
        CompactList(entries: media.types.map { CompactEntry(route: .mediaType($0.id), title: $0.title, icon: $0.icon, count: $0.count) })
            .navigationTitle("Media Types")
            .toolbarTitleDisplayMode(.inlineLarge)
            .onAppear { media.start() }
    }
}

/// Every utility as a list (the header of Collections' Utilities), with why one is missing.
struct AllUtilitiesView: View {
    @Environment(AppModel.self) private var app
    @State private var cleanup = CleanupModel.shared

    var body: some View {
        CompactList(entries: utilityEntries(cleanup), footer: utilitiesNote(app, cleanup))
            .navigationTitle("Utilities")
            .toolbarTitleDisplayMode(.inlineLarge)
            .onAppear { cleanup.refreshIfNeeded() }
    }
}

struct CompactList: View {
    let entries: [CompactEntry]
    var footer: String?

    var body: some View {
        List {
            Section {
                ForEach(entries) { e in
                    NavigationLink(value: e.route) {
                        LabeledContent {
                            Text(e.count.formatted()).monospacedDigit()
                        } label: {
                            Label(e.title, systemImage: e.icon)
                        }
                    }
                }
            } footer: {
                if let footer { Text(footer) }
            }
        }
    }
}

/// Every set, as cards in a grid (the header of Collections' Sets).
struct AllSetsView: View {
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) { SetCards() }
                .padding(16)
                .buttonStyle(.plain)
        }
        .navigationTitle("Sets")
        .toolbarTitleDisplayMode(.inlineLarge)
    }
}

/// Every album, as cards in a grid (the header of Collections' Albums).
struct AllAlbumsView: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], spacing: 12) {
                ForEach(library.albums) { album in
                    NavigationLink(value: Route.album(album.id)) { AlbumCard(album: album) }
                }
            }
            .padding(16)
            .buttonStyle(.plain)
        }
        .navigationTitle("Albums")
        .modifier(Subtitle(text: library.albums.count == 1 ? "1 Album" : "\(library.albums.count.formatted()) Albums"))
        .toolbarTitleDisplayMode(.inlineLarge)
    }
}

/// Cover photos for Collections' and Search's cards, from one shared PhotoKit cache (fast, iCloud allowed).
@MainActor
enum Covers {
    private static let manager = PHCachingImageManager()

    /// The newest photo of a library section.
    static func latest(_ source: GallerySource) -> PHAsset? {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        switch source {
        case .favorites: options.predicate = NSPredicate(format: "favorite == YES")
        case .videos: options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        default: break
        }
        return PHAsset.fetchAssets(with: options).firstObject
    }

    /// An album's key photo, as Photos shows it, else its newest.
    static func album(_ id: String) -> PHAsset? {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else { return nil }
        if let key = PHAsset.fetchKeyAssets(in: album, options: nil)?.firstObject { return key }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        return PHAsset.fetchAssets(in: album, options: options).firstObject
    }

    /// A photo in a saved set.
    static func set(_ id: Int) async -> PHAsset? {
        guard let index = AppModel.shared.index, let localId = try? await index.setCover(id) else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject
    }

    /// A photo by the index's uuid.
    static func photo(uuid: String) async -> PHAsset? {
        guard let localId = await AppModel.shared.index?.localIdentifier(uuid) else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject
    }

    /// A photo by its localIdentifier.
    static func photo(localId: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject
    }

    /// A square image about `side` points across (the final one, not the first blurry pass).
    static func image(_ asset: PHAsset, side: CGFloat) async -> UIImage? {
        await image(asset, size: CGSize(width: side, height: side), scale: UITraitCollection.current.displayScale)
    }

    /// An aspect-fill preview at the size and display scale of its destination.
    static func image(_ asset: PHAsset, size: CGSize, scale: CGFloat) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        let box = OnceBox()
        return await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
            manager.requestImage(for: asset, targetSize: CGSize(width: size.width * scale, height: size.height * scale),
                                 contentMode: .aspectFill, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                guard box.claim() else { return }
                c.resume(returning: image)
            }
        }
    }
}

/// A navigation subtitle only when there's something to say (an empty one would still take room). It's set from a
/// background view, so the content keeps its identity when the subtitle comes and goes (an if/else around the content
/// would rebuild it, and a grid would lose its scroll position).
struct Subtitle: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        content.background {
            if let text { Color.clear.navigationSubtitle(text) }
        }
    }
}
