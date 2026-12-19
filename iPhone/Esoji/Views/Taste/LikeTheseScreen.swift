import EsojiCore
import Photos
import SwiftUI

/// Find More Like These (LikeTheseModel), for the photos you chose (route .likeThese) or a saved set (route .set): the
/// library ranked by how much each photo looks like the set. The header is the set's name with its counts under it; a
/// glass card under the header shows the set's first photos and opens the whole set; Save Set…, Rename…, Delete… and
/// the weaker matches are in the … menu.
struct LikeTheseScreen: View {
    /// nil: the unsaved set.
    let savedID: Int?
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @State private var model = LikeTheseModel.shared
    @State private var taste = TasteModel.shared
    @State private var naming = false
    @State private var nameDraft = ""
    @State private var showingSet = false

    private var savedSet: Sets.Saved? { savedID.flatMap { id in taste.saved.first { $0.id == id } } }

    var body: some View {
        GalleryContent(model: model.gallery, title: title, subtitle: counts, screenMenu: menu) { emptyState }
            .floatingStatus(inset: { model.gallery.topInset = $0 }) { status }
            .sheet(isPresented: $showingSet) { SetSheet(title: heading, state: model.current) }
            .onAppear { if app.indexState == .ready { model.show(savedID: savedID) } }
            .onChange(of: app.indexState) { _, s in if s == .ready { model.show(savedID: savedID) } }
            .alert("Save Set", isPresented: $naming) {
                TextField("Name", text: $nameDraft)
                Button("Save") { Task { await save() } }
                    .disabled(nameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: {
                let s = model.current
                Text("The \(s.positives.count == 1 ? "photo" : "\(s.positives.count) photos") in this set\(s.negatives.isEmpty ? "" : ", and the ones you turned down,") stay in esoji on this device as a set. Nothing changes in Photos.")
            }
    }

    private var title: String { savedSet?.name ?? (savedID == nil ? "Like These" : "Set") }

    /// "Like these 12 photos", "Like “Beach days”".
    private var heading: String { savedSet.map { "Like “\($0.name)”" } ?? "Like \(model.current.from)" }

    private var counts: String {
        let s = model.current
        return [s.positives.count == 1 ? "1 photo in the set" : "\(s.positives.count) in the set",
                s.negatives.isEmpty ? nil : "\(s.negatives.count) turned down"].compactMap { $0 }.joined(separator: " · ")
    }

    private var menu: [GalleryAction] {
        var out: [GalleryAction] = []
        if let s = savedSet {
            out = [
                GalleryAction(id: "rename", title: "Rename Set…", icon: "pencil") { _ in
                    taste.nameDraft = s.name; taste.renaming = s
                },
                GalleryAction(id: "delete", title: "Delete Set…", icon: "minus.circle", destructive: true) { _ in taste.deleting = s },
            ]
        } else if savedID == nil, !model.unsaved.positives.isEmpty {
            out = [GalleryAction(id: "save", title: "Save Set…", icon: "square.and.arrow.down") { _ in askName() }]
        }
        if !model.current.positives.isEmpty {
            out.insert(GalleryAction(id: "show-set", title: "Show the Set", icon: "square.stack.3d.up") { _ in showingSet = true }, at: 0)
        }
        if model.strong > 0, model.weaker > 0 {
            out.append(GalleryAction(id: "weaker", title: model.showWeaker ? "Hide \(model.weaker.formatted()) Weaker Matches"
                                                                          : "Show \(model.weaker.formatted()) Weaker Matches",
                                     icon: model.showWeaker ? "eye.slash" : "eye") { _ in model.showWeaker.toggle() })
        }
        return out
    }

    private func askName() { nameDraft = ""; naming = true }

    private func save() async {
        if let id = await model.save(name: nameDraft) { library.replace(.likeThese, with: .set(id)) }
    }

    // MARK: Floating over the grid

    /// The set at a glance (its newest photos, "Like these 12 photos"), which opens the whole set; then what to know
    /// about the results (a note, nothing close, the weaker matches folded away). Plain buttons on the glass.
    @ViewBuilder private var status: some View {
        let s = model.current
        if !s.positives.isEmpty || model.note != nil {
            FloatingStatus {
                VStack(alignment: .leading, spacing: 6) {
                    if !s.positives.isEmpty {
                        Button { showingSet = true } label: {
                            HStack(spacing: 10) {
                                ThumbStack(uuids: Array(s.positives.suffix(3).reversed()))
                                Text(heading).fontWeight(.semibold).foregroundStyle(.primary).lineLimit(1)
                                Spacer(minLength: 4)
                                if model.loading { ProgressView().controlSize(.small) }
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 32)
                            .contentShape(.rect)
                        }
                        .accessibilityLabel(heading)
                        .accessibilityValue(counts)
                        .accessibilityHint("Shows the photos in the set")
                    }
                    if let n = model.note {
                        Text(n).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if model.strong == 0, !model.all.isEmpty, !model.loading {
                        Text("Nothing looks very much like these. Closest \(model.all.count.formatted()):").foregroundStyle(.secondary)
                    } else if model.weaker > 0 {
                        Button { model.showWeaker.toggle() } label: {
                            Label(model.showWeaker ? "Hide \(model.weaker.formatted()) weaker matches"
                                                   : "\(model.strong.formatted()) strong · show \(model.weaker.formatted()) weaker",
                                  systemImage: model.showWeaker ? "chevron.down" : "chevron.right")
                                .fontWeight(.medium)
                                .frame(minHeight: 28)
                                .contentShape(.rect)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Empty states

    @ViewBuilder private var emptyState: some View {
        if model.loading {
            ProgressView("Looking for more like these…")
        } else if app.indexState != .ready {
            ContentUnavailableView {
                Label("The Index Isn't Open", systemImage: "hourglass")
            } description: {
                Text("Find More Like These works once the index is open. Settings shows what's happening.")
            } actions: {
                Button("Open Settings") { library.showingSettings = true }.buttonStyle(.borderedProminent)
            }
        } else if savedID == nil, model.unsaved.positives.isEmpty {
            ContentUnavailableView {
                Label("Find More Like These", systemImage: "square.stack.3d.up")
            } description: {
                Text("Select photos in any grid, or open one, and choose Find More Like These. esoji finds more of each kind.")
            } actions: {
                Button("Choose Photos") { library.showLibrary() }.buttonStyle(.borderedProminent)
            }
        } else if let n = model.note {
            ContentUnavailableView("Nothing Found", systemImage: "square.stack.3d.up", description: Text(n))
        } else {
            ContentUnavailableView("Nothing Else Looks Like These", systemImage: "square.stack.3d.up",
                                   description: Text("Every photo like these is in the set or turned down."))
        }
    }
}

/// The whole set (it used to be a strip over the grid): the photos in it, the ones turned down, and how thumbs teach it.
struct SetSheet: View {
    let title: String
    let state: LikeTheseModel.SetState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("\(Image(systemName: "hand.thumbsup")) adds a photo to the set · \(Image(systemName: "hand.thumbsdown")) sends its look-alikes down. Touch and hold a photo, or Select.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    section(state.positives.count == 1 ? "1 Photo in the Set" : "\(state.positives.count) Photos in the Set",
                            state.positives)
                    if !state.negatives.isEmpty {
                        section("\(state.negatives.count) Turned Down", state.negatives)
                    }
                }
                .padding(16)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(role: .confirm) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func section(_ heading: String, _ uuids: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heading).font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 3)], spacing: 3) {
                ForEach(uuids.reversed(), id: \.self) { u in MiniThumb(uuid: u, side: 72) }
            }
        }
    }
}

/// Up to three of the set's photos, overlapping, for the capsule over the grid.
struct ThumbStack: View {
    let uuids: [String]

    var body: some View {
        HStack(spacing: -14) {
            ForEach(uuids, id: \.self) { u in
                MiniThumb(uuid: u, side: 28)
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.background, lineWidth: 1.5) }
            }
        }
        .accessibilityHidden(true)
    }
}

/// A small thumbnail of a photo in the set.
struct MiniThumb: View {
    let uuid: String
    var side: CGFloat = 40
    @State private var image: UIImage?

    var body: some View {
        Color.clear
            .frame(width: side, height: side)
            .background(.quaternary)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: side > 40 ? 6 : 5))
            .task(id: uuid) { image = await Self.load(uuid, side: side) }
    }

    static func load(_ uuid: String, side: CGFloat) async -> UIImage? {
        guard let localId = await AppModel.shared.index?.localIdentifier(uuid),
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject else { return nil }
        return await PhotoImage.image(asset, side: max(side, 40) * 2)
    }
}

/// A thumbnail at about `side` points, from PhotoKit (iCloud allowed), best quality only.
enum PhotoImage {
    @MainActor
    static func image(_ asset: PHAsset, side: CGFloat, contentMode: PHImageContentMode = .aspectFill) async -> UIImage? {
        let scale = UITraitCollection.current.displayScale
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        let box = OnceBox()
        return await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side * scale, height: side * scale),
                                                  contentMode: contentMode, options: options) { image, info in
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                guard box.claim() else { return }
                c.resume(returning: image)
            }
        }
    }
}
