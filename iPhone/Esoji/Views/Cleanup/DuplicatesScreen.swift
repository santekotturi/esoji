import Photos
import SwiftUI

/// Duplicates (the same picture saved more than once) or Similar Shots (bursts and retakes), as the Mac's Duplicates
/// view and Photos' Duplicates utility: one row per group, its date and count, the photos side by side with the one
/// to keep ticked, and Merge. Tap a photo to see the group full size (swipe and zoom to compare, with each one's size,
/// dimensions, date and whether it's a favorite); tap a photo's badge to keep it too, or not. Each group's … menu has
/// Keep None and Not Duplicates (Not Similar). Merge All merges every group as ticked.
///
/// Deleting needs esoji's confirmation, with the counts, and then iOS's own prompt (DeleteConfirmationDialog,
/// ConfirmedDelete). Groups load lazily (thousands of similar shots), thumbnails come through the shared cache, and
/// the keepers you chose and your place in the list last the session.
struct DuplicatesScreen: View {
    let kind: String
    @Environment(AppModel.self) private var app
    @State private var cleanup = CleanupModel.shared
    @State private var compare: CompareTarget?

    private var groups: [DupGroup] { cleanup.groups(kind) }
    private var title: String { kind == "duplicates" ? "Duplicates" : "Similar Shots" }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !groups.isEmpty {
                    Text(intro)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 8)
                        .id("intro")
                }
                ForEach(groups) { g in
                    DupGroupView(group: g, busy: cleanup.busy || cleanup.preparing) { i in
                        compare = CompareTarget(groupID: g.id, index: i)
                    }
                    .id(g.id)
                    Divider().padding(.leading, 20)
                }
            }
            .scrollTargetLayout()
            .padding(.top, 4)
            .padding(.bottom, 100)
        }
        .scrollPosition(id: Binding(get: { cleanup.anchor[kind] }, set: { cleanup.anchor[kind] = $0 }), anchor: .top)
        .navigationTitle(title)
        .modifier(Subtitle(text: groups.isEmpty ? nil : subtitle))
        .toolbarTitleDisplayMode(.inlineLarge)
        .toolbar {
            // Merge All is for true copies only. Similar shots are different pictures (thousands of groups on a real
            // library): each group is decided on its own, never all at once.
            if !groups.isEmpty, kind == "duplicates" {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { cleanup.askToMerge(groups, kind: kind) } label: {
                            Label("Merge All…", systemImage: "arrow.triangle.merge")
                        }
                        .disabled(cleanup.busy || cleanup.preparing || cleanup.removable(groups) == 0)
                    } label: {
                        Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("More")
                }
            }
        }
        .overlay {
            if !cleanup.loaded {
                ProgressView(kind == "duplicates" ? "Finding duplicates…" : "Finding similar shots…")
            } else if groups.isEmpty {
                ContentUnavailableView(kind == "duplicates" ? "No Duplicates" : "No Similar Shots", systemImage: "checkmark.circle",
                                       description: Text("Nothing left to clean up here."))
            }
        }
        .overlay {
            if cleanup.preparing || cleanup.busy {
                ProgressView(cleanup.preparing ? "Checking the photos…" : "Waiting for Photos…")
                    .padding(20).glassEffect(.regular, in: .rect(cornerRadius: 16))
            }
        }
        .overlay(alignment: .bottom) {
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
        .modifier(DeleteConfirmationDialog(plan: cleanup.confirmation(for: "list"),
                                           confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) },
                                           refused: { cleanup.refused() }))
        .fullScreenCover(item: $compare) { t in
            DupCompareView(kind: kind, groupID: t.groupID, start: t.index)
        }
        .onAppear { cleanup.message = nil; cleanup.refreshIfNeeded() }
        .onChange(of: app.indexGeneration) { cleanup.refreshIfNeeded() }
        .onChange(of: app.rankGeneration) { cleanup.refreshIfNeeded() }
    }

    private var subtitle: String {
        let n = groups.count, r = cleanup.removable(groups)
        return "\(n.formatted()) \(n == 1 ? "group" : "groups") · \(r.formatted()) can go"
    }

    private var intro: String {
        kind == "duplicates"
            ? "The same picture saved more than once. The ticked one is kept: favorites first, then the largest. Tap a copy to see it full size; tap its badge to keep it too, or none. RAW and JPEG are never mixed. Favorites and albums move to the photo you keep."
            : "Bursts and retakes of the same moment. The first, ticked one is your best shot: favorites first, then esoji's pick. Tap a shot to see them full size; tap its badge to keep several, or none. Favorites and albums move to the photo you keep."
    }
}

struct CompareTarget: Identifiable, Hashable {
    var id: String { "\(groupID)#\(index)" }
    let groupID: String
    let index: Int
}

/// One group: its date and count, Merge (or Delete All… when none is kept) and a … menu, then the photos side by side.
struct DupGroupView: View {
    let group: DupGroup
    let busy: Bool
    let open: (Int) -> Void
    @State private var cleanup = CleanupModel.shared
    @State private var assets: [String: PHAsset] = [:]
    @Environment(\.dynamicTypeSize) private var typeSize

    private var noun: (String, String) { group.kind == "duplicates" ? ("copy", "copies") : ("shot", "shots") }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // With accessibility text sizes the buttons go under the date and count, which then have the full width.
            let header = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                                      : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
            header {
                VStack(alignment: .leading, spacing: 2) {
                    if let d = group.created {
                        Text(d.formatted(date: .abbreviated, time: .omitted)).font(.headline)
                    }
                    Text(summary).font(.subheadline).foregroundStyle(group.keepsNone ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                HStack(spacing: 10) {
                Menu {
                    if group.keep != group.suggested || !group.alsoKeep.isEmpty {
                        Button { cleanup.resetKeeper(group) } label: { Label("Keep the Suggested One", systemImage: "arrow.uturn.backward") }
                    }
                    Button { cleanup.keepNone(group) } label: { Label("Keep None of These", systemImage: "circle.slash") }
                        .disabled(group.keepsNone)
                    Button { cleanup.dismiss(group) } label: {
                        Label(group.kind == "duplicates" ? "Not Duplicates" : "Not Similar", systemImage: "xmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.body.weight(.semibold)).frame(width: 22, height: 22)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .accessibilityLabel("More for this group")
                Button(role: group.keepsNone ? .destructive : nil) {
                    cleanup.askToMerge([group], kind: group.kind)
                } label: {
                    Text(group.keepsNone ? "Delete All…" : "Merge").font(.subheadline.weight(.semibold)).padding(.horizontal, 4)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(group.keepsNone ? .red : nil)
                .disabled(busy || group.toDelete.isEmpty)
                }
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(group.ids.enumerated()), id: \.element) { i, id in
                        DupThumb(asset: assets[id], index: i, count: group.ids.count, noun: noun.0, kept: group.kept(id),
                                 open: { open(i) }, toggle: { cleanup.choose(group, id, adding: true) })
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollIndicators(.hidden)
            .padding(.horizontal, -20)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .task(id: group.ids) {
            var byId: [String: PHAsset] = [:]
            for a in PhotoSource.assets(group.ids) { byId[a.localIdentifier] = a }
            assets = byId
        }
    }

    private var summary: String {
        let n = group.ids.count, d = group.toDelete.count, k = n - d
        let all = "\(n) \(n == 1 ? noun.0 : noun.1)"
        if group.keepsNone { return "\(all) · keeps none: all will be deleted" }
        return "\(all) · keeps \(k), deletes \(d)"
    }
}

/// A photo in a group: ticked and outlined when kept, dimmed with a red badge when it will be deleted. A tap opens the
/// group full size; a tap on the badge keeps it too, or not.
struct DupThumb: View {
    let asset: PHAsset?
    let index: Int
    let count: Int
    let noun: String
    let kept: Bool
    let open: () -> Void
    let toggle: () -> Void
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 112
    @State private var image: UIImage?

    var body: some View {
        let s = min(side, 200)
        Button(action: open) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let image { Image(uiImage: image).resizable().scaledToFill().frame(width: s, height: s).clipped() }
            }
            .frame(width: s, height: s)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .opacity(kept ? 1 : 0.55)
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(kept ? Color.accentColor : .clear, lineWidth: 3)
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    if asset?.isFavorite == true { Image(systemName: "heart.fill") }
                    Spacer(minLength: 0)
                    if let a = asset, a.mediaType == .video { Text(AssetCell.format(a.duration)).monospacedDigit() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .padding(7)
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            Button(action: toggle) {
                Image(systemName: kept ? "checkmark.circle.fill" : "trash.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, kept ? Color.accentColor : Color.red.opacity(0.85))
                    .shadow(radius: 2)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(kept ? "Don't keep" : "Keep this too")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(noun.capitalized) \(index + 1) of \(count), \(kept ? "kept" : "will be deleted")\(asset?.isFavorite == true ? ", favorite" : "")")
        .task(id: asset?.localIdentifier) {
            guard let asset else { return }
            image = await Covers.image(asset, side: s)
        }
    }
}

/// The group full size, to compare: swipe between the photos and zoom (the viewer's pager), with each one's size,
/// dimensions, date and favorite, a strip of the group to jump between them, and the keep buttons.
struct DupCompareView: View {
    let kind: String
    let groupID: String
    @State private var gallery: GalleryModel
    @State private var cleanup = CleanupModel.shared
    @State private var chrome = true
    @State private var pull: CGFloat = 0
    @State private var detail = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize

    init(kind: String, groupID: String, start: Int) {
        self.kind = kind
        self.groupID = groupID
        let ids = CleanupModel.shared.group(kind, groupID)?.ids ?? []
        let m = GalleryModel(source: .results, items: PhotoSource.assets(ids))
        m.viewerIndex = min(start, max(0, m.list.count - 1))
        _gallery = State(initialValue: m)
    }

    private var group: DupGroup? { cleanup.group(kind, groupID) }

    private var asset: PHAsset? {
        _ = gallery.version
        guard let i = gallery.viewerIndex, i < gallery.list.count else { return nil }
        return gallery.list[i]
    }

    var body: some View {
        ZStack {
            Color.black.opacity(1 - pull).ignoresSafeArea()
            AssetPager(model: gallery,
                       onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } },
                       onPull: { pull = $0 },
                       onClose: { dismiss() })
                .ignoresSafeArea()
        }
        .overlay(alignment: .top) { if chrome, pull == 0 { topBar.transition(.opacity) } }
        .overlay(alignment: .bottom) { if chrome, pull == 0, let group, let asset { panel(group, asset).transition(.opacity) } }
        .statusBarHidden(!chrome)
        .environment(\.colorScheme, .dark)
        .onChange(of: group == nil) { _, gone in if gone { dismiss() } }
        .task(id: asset?.localIdentifier) { detail = asset.map(Self.details) ?? "" }
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Close")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func panel(_ g: DupGroup, _ a: PHAsset) -> some View {
        let id = a.localIdentifier
        let i = g.ids.firstIndex(of: id) ?? 0
        let kept = g.kept(id)
        return VStack(spacing: 10) {
            VStack(spacing: 3) {
                Text("\(kind == "duplicates" ? "Copy" : "Shot") \(i + 1) of \(g.ids.count) · \(kept ? "Kept" : "Will be deleted")\(id == g.suggested ? " · Suggested" : "")")
                    .font(.headline)
                    .foregroundStyle(kept ? Color.primary : Color.red)
                if !detail.isEmpty {
                    Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            // Landscape has little height: the strip and the buttons share one row there.
            let layout = verticalSize == .compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 10))
            layout {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(g.ids.enumerated()), id: \.element) { j, other in
                        StripThumb(id: other, kept: g.kept(other), current: other == id) {
                            if let k = gallery.list.index(of: other) { gallery.viewerIndex = k }
                        }
                        .accessibilityLabel("\(kind == "duplicates" ? "Copy" : "Shot") \(j + 1)")
                    }
                }
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.hidden)
            .frame(height: 52)
            HStack(spacing: 8) {
                Button { cleanup.choose(g, id, adding: false) } label: {
                    Label(kind == "duplicates" ? "Keep Only This" : "Keep This One", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(g.keep == id && g.alsoKeep.isEmpty)
                Button { cleanup.choose(g, id, adding: true) } label: {
                    Label(kept ? "Don't Keep" : "Keep This Too", systemImage: kept ? "minus.circle" : "plus.circle")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            }
        }
        .padding(verticalSize == .compact ? 10 : 14)
        .frame(maxWidth: 680)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    /// "4032 × 3024 · 2.1 MB · Nov 3, 2026 at 4:11 PM · Favorite · IMG_0042.HEIC"
    static func details(_ a: PHAsset) -> String {
        var parts = ["\(a.pixelWidth) × \(a.pixelHeight)"]
        let resources = PHAssetResource.assetResources(for: a)
        let original = resources.first { $0.type == .photo || $0.type == .video } ?? resources.first
        if let size = original?.dataSize, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        if let d = a.creationDate { parts.append(d.formatted(date: .abbreviated, time: .shortened)) }
        if a.isFavorite { parts.append("Favorite") }
        if let name = original?.filename { parts.append(name) }
        return parts.joined(separator: " · ")
    }
}

private struct StripThumb: View {
    let id: String
    let kept: Bool
    let current: Bool
    let tap: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Button(action: tap) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .frame(width: 48, height: 48)
            .clipShape(.rect(cornerRadius: 8, style: .continuous))
            .opacity(kept ? 1 : 0.5)
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(current ? Color.white : (kept ? Color.accentColor : .clear), lineWidth: current ? 2.5 : 2)
            }
        }
        .buttonStyle(.plain)
        .task(id: id) {
            if let a = Covers.photo(localId: id) { image = await Covers.image(a, side: 48) }
        }
    }
}
