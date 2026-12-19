import SwiftUI

/// Over Find More Like These results: what the set is, with a few of its photos.
struct LikeHeader: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let like = state.like
        let name = state.openSavedSet?.name
        VStack(alignment: .leading, spacing: 8) {
            ScreenIntro(icon: "square.stack.3d.up", title: name.map { "More like “\($0)”" } ?? "More like \(like.from)",
                        detail: "Ranked by how much each looks like the photos in the set · thumbs up adds a photo to the set, thumbs down sends its look-alikes down")
            if !like.positives.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(like.positives.prefix(40), id: \.self) { u in MiniThumb(uuid: u) }
                    }
                    .padding(.horizontal, 20)
                }
            }
            if let note = state.searchNote {
                Text(note).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20)
            }
        }
        .onDisappear { like.rankedFor = nil }        // coming back later ranks afresh, never over another screen's photos
    }
}

/// A small thumbnail of a photo in the set.
struct MiniThumb: View {
    let uuid: String
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .frame(width: 44, height: 44)
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 4))
            .task(id: uuid) { for await img in ThumbCache.shared.images(uuid, side: 88) { image = img } }
    }
}

/// The bottom bar on Find More Like These: how many, what the set has learned, and Save as Set… or Rename….
struct LikeBar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let like = state.like
        let n = state.assets.count
        let learned = [like.positives.count == 1 ? "1 photo in the set" : "\(like.positives.count) in the set",
                       like.negatives.isEmpty ? nil : "\(like.negatives.count) turned down"].compactMap { $0 }
        GridActionBar(title: "\(n.formatted()) like \(like.positives.count == 1 ? "this" : "these")",
                    subtitle: learned.joined(separator: " · ")) {
            if let s = state.openSavedSet {
                Button("Rename…") { like.nameDraft = s.name; like.renaming = s }.buttonStyle(.bordered)
            } else {
                Button { like.nameDraft = ""; like.naming = true } label: { Label("Save as Set…", systemImage: "square.stack.3d.up") }
                    .buttonStyle(.borderedProminent)
                    .disabled(like.positives.isEmpty)
                    .help("Keep these photos, and what you've taught, as a set in the sidebar. Nothing changes in Photos.")
            }
        }
    }
}

/// Thumbs up and down on a result tile, while you hover it.
struct TeachButtons: View {
    @Environment(AppState.self) private var state
    let asset: Asset

    var body: some View {
        let targets = state.selection.contains(asset.uuid) ? Array(state.selection) : [asset.uuid]
        HStack(spacing: 4) {
            Button { state.teach(targets, good: true) } label: { Image(systemName: "hand.thumbsup.fill") }
                .help(targets.count > 1 ? "Add these \(targets.count) to the set" : "More like this one: add it to the set")
            Button { state.teach(targets, good: false) } label: { Image(systemName: "hand.thumbsdown.fill") }
                .help(targets.count > 1 ? "Not like these: photos like them go down" : "Not like this: photos like it go down")
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .padding(6)
    }
}

/// The Sets section of the sidebar: your saved sets, each opening its more-like-these results.
struct SetsSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let like = state.like
        Section("Sets") {
            ForEach(like.saved) { s in
                Label(s.name, systemImage: "square.stack.3d.up")
                    .lineLimit(1)
                    .badge(s.count)
                    .tag(Source.savedSet(s.id))
                    .help("Photos like the \(s.count) in this set. Teach it with thumbs up and down.")
                    .contextMenu {
                        Button("Rename…") { like.nameDraft = s.name; like.renaming = s }
                        Button("Delete…", role: .destructive) { like.deleting = s }
                    }
            }
        }
    }
}

/// Save as Set…, Rename… and Delete… for sets.
struct SetDialogs: ViewModifier {
    @Environment(AppState.self) private var state

    func body(content: Content) -> some View {
        @Bindable var like = state.like
        content
            .alert("Save as Set", isPresented: $like.naming) {
                TextField("Name", text: $like.nameDraft)
                Button("Save") { state.saveSet(like.nameDraft) }
                    .disabled(like.nameDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The \(like.positives.count) photos in this set, and what you turned down, stay on this Mac as a set in the sidebar. Nothing changes in Photos.")
            }
            .alert("Rename Set", isPresented: Binding(get: { like.renaming != nil }, set: { if !$0 { like.renaming = nil } }),
                   presenting: like.renaming) { s in
                TextField("Name", text: $like.nameDraft)
                Button("Rename") { state.renameSet(s, to: like.nameDraft) }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete “\(like.deleting?.name ?? "")”?",
                                isPresented: Binding(get: { like.deleting != nil }, set: { if !$0 { like.deleting = nil } }),
                                titleVisibility: .visible, presenting: like.deleting) { s in
                Button("Delete Set", role: .destructive) { state.deleteSet(s) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The set and what it learned. Your photos aren't touched.")
            }
    }
}

/// Select the reference photos used to rank Suggested Favorites.
struct RankingReferencePicker: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Picker("Compare with", selection: Binding(get: { state.basedOnTitle == nil ? "hearts" : state.like.basedOn },
                                                 set: { state.setBasedOn($0) })) {
            Label("Your Favorites", systemImage: "heart").tag("hearts")
            if !state.like.saved.isEmpty {
                Section("Saved Sets") {
                    ForEach(state.like.saved) { set in Text(set.name).tag("set:\(set.id)") }
                }
            }
            let albums = state.flatPhotosAlbums
            if !albums.isEmpty {
                Section("Albums") {
                    ForEach(albums) { album in Text(album.title).tag("album:\(album.id)") }
                }
            }
        }
        .pickerStyle(.menu)
    }
}
