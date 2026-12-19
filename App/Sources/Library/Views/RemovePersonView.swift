import SwiftUI
import Vision

/// Remove a Person: pick someone (or describe them in the side panel), review every photo of them, then hide them
/// (undoable) or delete them (your mouse click on Delete, then macOS asks too). Nothing changes until you act.
struct RemovePersonView: View {
    @Environment(AppState.self) private var state
    @State private var confirmDelete = false

    var body: some View {
        Group {
            if state.removeTarget == nil { gallery } else { review }
        }
        .onAppear { HumanConfirmation.watchClicks() }
        .animation(.smooth, value: state.removeTarget)
    }

    // MARK: Who

    private var gallery: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScreenIntro(icon: "person.crop.circle.badge.minus", title: "Remove a Person",
                            detail: "Choose someone, or describe them in the panel on the right. You'll see every photo of them before anything changes, and hiding can be undone.")
                    .padding(.top, 12)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130, maximum: 170), spacing: 18)], spacing: 22) {
                    ForEach(state.removePeople) { p in
                        Button { state.choosePerson(p.name) } label: {
                            VStack(spacing: 8) {
                                FaceAvatar(uuid: p.cover).frame(width: 110, height: 110)
                                Text(p.name).font(.headline).lineLimit(1)
                                Text("\(p.count.formatted()) photos").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Button { state.describeSomeoneElse() } label: {
                        VStack(spacing: 8) {
                            Circle().fill(.quaternary).frame(width: 110, height: 110)
                                .overlay { Image(systemName: "text.bubble").font(.largeTitle).foregroundStyle(.secondary) }
                            Text("Someone else").font(.headline)
                            Text("Describe them →").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                if state.removePeople.isEmpty {
                    Text("No one in your library has a name yet. Describe the person in the panel on the right and tick a few photos they're in.")
                        .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 20)
                }
            }
        }
        .overlay(alignment: .bottom) { if let t = state.toast { ToastBar(toast: t).padding(.bottom, 18) } }
    }

    // MARK: Their photos

    private var tabs: [(String, String)] {
        state.removeBuckets["matches"] != nil ? [("matches", "Best matches")]
            : [("alone", "Just them"), ("with_you", "With you"), ("group", "Group photos"), ("maybe", "Possibly them")]
    }

    private var review: some View {
        let items = state.removeVisible
        let total = state.removeBuckets[state.removeBucket]?.count ?? 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Color.clear.frame(height: 46)
                HStack {
                    Button { state.leaveRemoveTarget() } label: { Label("People", systemImage: "chevron.left") }
                        .buttonStyle(.borderless)
                    Spacer()
                }
                .padding(.horizontal, 20)
                ScreenIntro(icon: "person.crop.circle.badge.minus", title: "Photos with \(state.removeTarget ?? "")",
                            detail: hint)
                if let m = state.removeMessage { Text(m).font(.callout).foregroundStyle(.orange).padding(.horizontal, 20) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: state.tileSize, maximum: state.tileSize * 1.6), spacing: 4)], spacing: 4) {
                    ForEach(items) { a in RemoveTile(asset: a, ticked: !state.unticked.contains(a.uuid)) }
                }
                .padding(.horizontal, 12)
                if total > items.count {
                    Button("Show \(min(25, total - items.count)) More (\(total - items.count) left)") { state.removeShown += 25 }
                        .buttonStyle(.glass)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                }
                Color.clear.frame(height: 100)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay(alignment: .top) {
            FloatingStrip {
                Picker("", selection: Binding(get: { state.removeBucket }, set: { state.setRemoveBucket($0) })) {
                    ForEach(tabs, id: \.0) { k, title in
                        Text("\(title) (\(state.removeBuckets[k]?.count ?? 0))").tag(k)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .fixedSize()
        }
        .overlay(alignment: .bottom) {
            if let t = state.toast { ToastBar(toast: t).padding(.bottom, 18) }
            else if !items.isEmpty {
                let n = state.removeActionable.count
                FloatingBar(title: "\(n) of \(items.count) selected", subtitle: "Click a photo to keep it") {
                    if state.removeBusy { ProgressView().controlSize(.small) }
                    Button { state.hideRemoveSelection() } label: { Label("Hide", systemImage: "eye.slash") }
                        .buttonStyle(.glass)
                        .disabled(n == 0 || state.removeBusy)
                        .help("Moves them to Photos' Hidden album: out of your library, Memories and widgets. You can undo.")
                    Button(role: .destructive) { confirmDelete = true } label: { Label("Delete…", systemImage: "trash") }
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                        .disabled(n == 0 || state.removeBusy)
                }
            }
        }
        .confirmationDialog("Delete \(state.removeActionable.count) photos?", isPresented: $confirmDelete, titleVisibility: .visible) {
            let us = state.removeActionable
            HumanConfirmation.deleteButton("Delete \(us.count) \(us.count == 1 ? "Photo" : "Photos")", uuids: Set(us)) { ok in
                state.deleteRemoveSelection(us, confirmation: ok)
            } refused: {
                state.removeMessage = "Deleting needs a click with the mouse on Delete. Nothing was deleted."
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They're deleted from all your devices. macOS will ask you to confirm, and they stay in Recently Deleted in Photos for 30 days. Hide instead if you might want them back.")
        }
    }

    private var hint: String {
        switch state.removeBucket {
        case "group": "Group photos start unticked, in case you want to keep shared moments. Tick the ones to remove."
        case "maybe": "Not tagged with their name, but their faces look like them. They start unticked: tick the ones that are them."
        case "matches": "Ranked by how closely each face matches the photos you picked, best first. Click any that aren't them."
        default: "Click a photo to keep it. Only ticked photos are hidden or deleted."
        }
    }
}

private struct RemoveTile: View {
    @Environment(AppState.self) private var state
    let asset: Asset
    let ticked: Bool
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 6))
            .opacity(ticked ? 1 : 0.35)
            .overlay(alignment: .topLeading) {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ticked ? Color.accentColor : .black.opacity(0.25))
                    .padding(6)
            }
            .contentShape(.rect)
            .onTapGesture(count: 2) { state.viewer = asset }
            .onTapGesture { state.toggleTick(asset.uuid) }
            .task(id: asset.uuid) { image = await ThumbCache.shared.image(asset.uuid, side: state.tileSize * 2) }
    }
}

/// A round crop of the largest face in a photo (found with Vision on this Mac).
struct FaceAvatar: View {
    let uuid: String
    @State private var image: NSImage?

    var body: some View {
        Circle().fill(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(.circle)
            .task(id: uuid) {
                guard let img = await ThumbCache.shared.image(uuid, side: 520),
                      let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
                image = Self.faceCrop(cg).map { NSImage(cgImage: $0, size: .zero) } ?? img
            }
    }

    static func faceCrop(_ cg: CGImage) -> CGImage? {
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cg).perform([req])
        guard let f = (req.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { return nil }
        let W = CGFloat(cg.width), H = CGFloat(cg.height), b = f.boundingBox
        let side = max(b.width * W, b.height * H) * 1.8
        let cx = b.midX * W, cy = (1 - b.midY) * H
        let r = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side).intersection(CGRect(x: 0, y: 0, width: W, height: H))
        return cg.cropping(to: r)
    }
}

/// The chat panel for Remove a Person: name or describe them, tick a few photos, find the rest. Stays on this Mac.
struct RemovePersonPanel: View {
    @Environment(AppState.self) private var state
    @FocusState private var askFocused: Bool
    @State private var flash = false

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 12) {
            Label("Who would you like to remove?", systemImage: "person.crop.circle.badge.minus").font(.headline)
            Text("Type their name, or describe them (\"a woman with long brown hair\"). This stays on your Mac: nothing is sent to Claude or Codex.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("Name or description", text: $state.removeAsk)
                    .textFieldStyle(.plain)
                    .focused($askFocused)
                    .onSubmit { state.askWhoToRemove() }
                if state.removeBusy { ProgressView().controlSize(.small) }
                Button { state.askWhoToRemove() } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(.glassProminent)
                    .disabled(state.removeAsk.trimmingCharacters(in: .whitespaces).isEmpty || state.removeBusy)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
            .overlay { Capsule().strokeBorder(Color.accentColor, lineWidth: 2).opacity(flash ? 1 : 0) }
            .onChange(of: state.removeAskFocus) { focusField() }
            .onAppear { if state.removeAskFocus > 0 { focusField() } }   // the panel was hidden and just opened
            if let m = state.removeMessage, state.removeTarget == nil { Text(m).font(.caption).foregroundStyle(.orange) }
            if !state.removeCandidates.isEmpty {
                Text("Tick 3 to 5 photos they're in, then find the rest.").font(.callout)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 180), spacing: 4)], spacing: 4) {
                    ForEach(state.removeCandidates) { a in
                        PickTile(asset: a, picked: state.removePicked.contains(a.uuid))
                    }
                }
                Button { state.findPickedPerson() } label: {
                    Label("Find All Their Photos (\(state.removePicked.count) picked)", systemImage: "face.smiling")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(state.removePicked.isEmpty || state.removeBusy)
            } else if let t = state.removeTarget {
                Text("Reviewing photos with \(t). Click any you want to keep, then Hide or Delete at the bottom. Hiding can be undone.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if state.stats.facesChecked < state.stats.photos {
                Text("Still finding faces: \(state.stats.facesChecked.formatted()) of \(state.stats.photos.formatted()) photos checked. Matches improve as it goes.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct PickTile: View {
    @Environment(AppState.self) private var state
    let asset: Asset
    let picked: Bool
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 6))
            .overlay { if picked { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 3) } }
            .overlay(alignment: .topLeading) {
                if picked {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor).padding(4)
                }
            }
            .contentShape(.rect)
            .onTapGesture(count: 2) { state.viewer = asset }
            .onTapGesture { state.togglePicked(asset.uuid) }
            .task(id: asset.uuid) { image = await ThumbCache.shared.image(asset.uuid, side: 300) }
    }
}


extension RemovePersonPanel {
    /// "Someone else" was clicked: cursor in the field, and a short highlight so it's clear where to type.
    fileprivate func focusField() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))      // let the panel finish opening
            askFocused = true
            withAnimation(.easeOut(duration: 0.2)) { flash = true }
            try? await Task.sleep(for: .milliseconds(900))
            withAnimation(.easeIn(duration: 0.4)) { flash = false }
        }
    }
}
