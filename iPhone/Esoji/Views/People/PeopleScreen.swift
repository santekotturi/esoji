import Photos
import SwiftUI

/// Remove a Person, from Home's card: everyone esoji tells apart by face on this iPhone, as round avatars with how
/// many photos each is in, most photographed first. No names (the phone can't read Photos' People). Choosing someone
/// opens the review, where nothing changes until the person acts. The faces are found on the phone and kept only as
/// numbers in the index; nothing leaves it.
///
/// The person can correct the list, and esoji remembers it (labels on faces in the index; never a change to Photos):
/// Select, tick circles of one person, Same Person; long-press a circle for This Is Me (the owner is left out of the
/// list, with Show Me to bring them back) and Hide from This List. Small groups wait behind "Show 12 Smaller Groups".
struct PeopleScreen: View {
    @Environment(AppModel.self) private var app
    @State private var people = PeopleModel.shared
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 92
    @State private var selecting = false
    @State private var ticked = Set<String>()
    @State private var showMe = false
    @State private var showSmaller = false
    @State private var showHidden = false
    @State private var notice: String?
    /// The notice is Same Person's, with Undo.
    @State private var undoable = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(selecting ? "Tick the circles that are one person, then Same Person. Only esoji's list changes."
                     : "Choose someone. You'll see every photo esoji thinks they're in before anything changes, and hiding can be undone.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let line = scanLine {
                    Label(line, systemImage: app.counts.facesTodo > 0 ? "faceid" : "checkmark.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let me = people.me {
                    meRow(me)
                }
                grid(people.listed, startingAt: 0)
                if !people.smaller.isEmpty {
                    quietButton(showSmaller ? "Collapse Smaller Groups"
                                : "Show \(people.smaller.count == 1 ? "1 Smaller Group" : "\(people.smaller.count.formatted()) Smaller Groups")") {
                        withAnimation { showSmaller.toggle() }
                    }
                    if showSmaller {
                        Text("Fewer than \(people.minimum) photos each: often strangers, or someone esoji split in two.")
                            .font(.footnote).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        grid(people.smaller, startingAt: people.listed.count)
                    }
                }
                if !people.hidden.isEmpty {
                    quietButton(showHidden ? "Collapse Hidden Circles"
                                : "\(people.hidden.count.formatted()) Hidden from This List") {
                        withAnimation { showHidden.toggle() }
                    }
                    if showHidden { grid(people.hidden, startingAt: people.listed.count + people.smaller.count) }
                }
                Text("Faces are found on this device and kept only as numbers in esoji's index. Face data stays on this device.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .overlay { empty }
        .overlay(alignment: .bottom) {
            if let notice {
                HStack(spacing: 12) {
                    Text(notice).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    if undoable {
                        Button("Undo") {
                            undoable = false
                            withAnimation { self.notice = nil }
                            Task { await people.undoSamePerson() }
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                    }
                }
                    .padding(.horizontal, 16).padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, selecting ? 64 : 16)
                    .transition(.opacity)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(undoable ? 10 : 4))
                        withAnimation { self.notice = nil; undoable = false }
                    }
            }
        }
        .navigationTitle("Remove a Person")
        .toolbar { toolbar }
        .onAppear { people.refreshIfNeeded() }
        .onChange(of: app.counts.facesFound) { people.refreshIfNeeded() }
        .onChange(of: app.indexGeneration) { people.refreshIfNeeded() }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .close) { endSelecting() }
                    .accessibilityLabel("Cancel")
            }
            ToolbarItem(placement: .bottomBar) {
                Text(ticked.isEmpty ? "Tick 2 or more" : ticked.count == 1 ? "1 circle ticked" : "\(ticked.count) circles ticked")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                    .lineLimit(1).fixedSize()
                    .padding(.horizontal, 6)
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button {
                    let ids = ticked
                    endSelecting()
                    Task {
                        await people.samePerson(ids)
                        withAnimation {
                            undoable = true
                            notice = "Joined \(ids.count) circles. esoji keeps them together from now on."
                        }
                    }
                } label: {
                    Text("Same Person").font(.headline)
                }
                .buttonStyle(.glassProminent)
                .disabled(ticked.count < 2)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Route.hiddenByEsoji) { Label("Hidden by esoji", systemImage: "eye.slash") }
                    .accessibilityLabel("Hidden by esoji")
            }
            if people.people.count > 1 {
                // Text and a symbol are never one group (WWDC25 356): Select stands apart.
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Select") { selecting = true }
                }
            }
        }
    }

    private func endSelecting() {
        selecting = false
        ticked = []
    }

    /// The owner, out of the list unless they ask: one quiet line, and their circle under it when shown.
    @ViewBuilder private func meRow(_ me: LibraryIndex.PersonCard) -> some View {
        HStack {
            Label("You're left out of this list", systemImage: "person.crop.circle.badge.checkmark")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Button(showMe ? "Hide Me" : "Show Me") { withAnimation { showMe.toggle() } }
                .font(.footnote.weight(.semibold))
                .frame(minHeight: 44)
        }
        if showMe { grid([me], startingAt: -1) }
    }

    private func quietButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
    }

    private func grid(_ cards: [LibraryIndex.PersonCard], startingAt first: Int) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: side + 8, maximum: side + 40), spacing: 16)], spacing: 20) {
            ForEach(Array(cards.enumerated()), id: \.element.id) { i, p in
                circle(p, number: first + i + 1)
            }
        }
    }

    @ViewBuilder private func circle(_ p: LibraryIndex.PersonCard, number: Int) -> some View {
        let label = VStack(spacing: 6) {
            FaceAvatar(localId: p.cover, box: p.box)
                .frame(width: side, height: side)
                .opacity(p.hidden ? 0.5 : 1)
                .overlay(alignment: .bottomTrailing) {
                    if selecting {
                        Image(systemName: ticked.contains(p.id) ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, ticked.contains(p.id) ? Color.accentColor : Color.black.opacity(0.25))
                            .shadow(radius: 1)
                    }
                }
            Text(p.me ? "You · \(photos(p.count))" : photos(p.count))
                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(.rect)
        Group {
            if selecting {
                Button {
                    if ticked.contains(p.id) { ticked.remove(p.id) } else { ticked.insert(p.id) }
                } label: { label }
                .accessibilityAddTraits(ticked.contains(p.id) ? .isSelected : [])
            } else {
                NavigationLink(value: Route.person(p.id)) { label }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(p.me ? "You" : "Person \(number)")
        .accessibilityValue(photos(p.count))
        .contextMenu { if !selecting { teach(p) } }
    }

    /// A circle's long-press menu: what esoji should know about it. Each changes only esoji's list.
    @ViewBuilder private func teach(_ p: LibraryIndex.PersonCard) -> some View {
        Section("Changes only esoji's list") {
            if p.me {
                Button { Task { await people.setMe(p.id, false) } } label: { Label("This Isn't Me", systemImage: "person.crop.circle.badge.xmark") }
            } else {
                Button {
                    Task {
                        await people.setMe(p.id, true)
                        withAnimation { notice = "You're left out of the list now. Show Me brings you back." }
                    }
                } label: { Label("This Is Me", systemImage: "person.crop.circle.badge.checkmark") }
            }
            if p.hidden {
                Button { Task { await people.hideFromList(p.id, false) } } label: { Label("Show in List", systemImage: "eye") }
            } else {
                Button {
                    Task {
                        await people.hideFromList(p.id, true)
                        withAnimation { notice = "Hidden from this list. Their photos aren't changed." }
                    }
                } label: { Label("Hide from This List", systemImage: "person.crop.circle.badge.minus") }
            }
            Button {
                selecting = true
                ticked = [p.id]
            } label: { Label("Same Person As…", systemImage: "person.2.badge.plus") }
            if p.taught {
                Button {
                    Task {
                        await people.forget(p.id)
                        withAnimation { notice = "esoji groups these faces by itself again." }
                    }
                } label: { Label("Forget My Changes to This Circle", systemImage: "arrow.uturn.backward") }
            }
        }
    }

    private func photos(_ n: Int) -> String { n == 1 ? "1 photo" : "\(n.formatted()) photos" }

    private var scanLine: String? {
        guard let s = PeopleModel.scanLine(app.counts) else { return nil }
        return app.counts.facesTodo > 0 ? s + ". People show up as it goes." : s
    }

    @ViewBuilder private var empty: some View {
        if people.people.isEmpty {
            if !people.loaded || people.loading {
                ProgressView()
            } else if app.counts.facesChecked == 0 {
                ContentUnavailableView {
                    Label("Looking for Faces", systemImage: "faceid")
                } description: {
                    Text("esoji looks for faces after indexing: overnight while your device charges, or now with Process Now in Settings. People show up here as it goes.")
                }
            } else {
                ContentUnavailableView {
                    Label("No One Yet", systemImage: "person.crop.circle")
                } description: {
                    Text(app.counts.facesTodo > 0
                         ? "Someone shows up here once esoji finds them in 3 photos taken on different occasions. It's still looking."
                         : "No one is in 3 photos taken on different occasions.")
                }
            }
        }
    }
}

/// A round crop of one face, cut from the photo when it's shown (never stored): the face's box from the scan, widened
/// as the Mac's avatar is, in the same 512 px picture the scan looked at.
struct FaceAvatar: View {
    let localId: String
    let box: [Double]
    @State private var image: UIImage?

    var body: some View {
        Circle().fill(.quaternary)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill().transition(.opacity) } }
            .clipShape(.circle)
            .accessibilityHidden(true)
            .task(id: localId) {
                guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject,
                      let cg = await PhotoSource.thumbnail(a) else { return }
                let cut = Self.crop(cg, box) ?? cg
                withAnimation(.easeOut(duration: 0.2)) { image = UIImage(cgImage: cut) }
            }
    }

    static func crop(_ cg: CGImage, _ box: [Double]) -> CGImage? {
        guard box.count == 4, box[2] > 0, box[3] > 0 else { return nil }
        let W = Double(cg.width), H = Double(cg.height)
        let side = max(box[2] * W, box[3] * H) * 1.8
        let cx = (box[0] + box[2] / 2) * W, cy = (box[1] + box[3] / 2) * H
        let r = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side).intersection(CGRect(x: 0, y: 0, width: W, height: H))
        return cg.cropping(to: r)
    }
}
