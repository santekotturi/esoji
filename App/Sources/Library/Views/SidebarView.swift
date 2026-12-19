import SwiftUI

struct SidebarView: View {
    @Environment(AppState.self) private var state
    /// Closed by default so your album names aren't on screen (screen shares, screenshots) until you open the list.
    @AppStorage("SidebarAlbumsOpen") private var albumsOpen = false

    var body: some View {
        // Indexing status lives at the foot of the sidebar (as in Photos and Mail): always visible, whatever the
        // window width. It sits below the list, not over it, so no row ever shows under it.
        VStack(spacing: 0) {
            list
            HStack { IndexStatusPill(); Spacer(minLength: 0) }
                .padding(.horizontal, 12).padding(.bottom, 10).padding(.top, 6)
        }
    }

    private var list: some View {
        // A set a chat showed highlights its conversation in Recent Chats.
        List(selection: Binding(get: { state.chatForSource.map { Source.chat($0.session) } ?? state.source },
                                set: { if let s = $0 { state.select(s) } })) {
            Section("esoji") {
                Label("Home", systemImage: "house").tag(Source.home)
                Label("Morning esoji", systemImage: "sun.horizon")
                    .badge(state.unopenedDigests)
                    .tag(Source.digests)
                    .help("Today's and this week's digest: new photos to favorite, finished trips, new duplicates")
                Label("Suggested Favorites", systemImage: "heart").tag(Source.best)
                Label("Suggested Albums", systemImage: "rectangle.stack.badge.plus")
                    .badge(state.plans.filter { $0.kind == .album && $0.status == .proposed }.count)
                    .tag(Source.albums)
                Label("Best Videos", systemImage: "video.badge.checkmark").tag(Source.bestVideos)
                Label("Duplicates", systemImage: "square.on.square")
                    .badge(state.dupCounts["duplicate_extras"] ?? 0)
                    .tag(Source.duplicates)
                Label("Remove a Person", systemImage: "person.crop.circle.badge.minus").tag(Source.removePerson)
            }

            Section("Library") {
                Label("All Photos", systemImage: "photo.on.rectangle").tag(Source.all)
                Label("Favorites", systemImage: "heart").tag(Source.favorites)
                Label("Videos", systemImage: "video").tag(Source.videos)
            }

            if state.rules.contains(where: { $0.albumLocalID != nil && !$0.likeAlbum }) {
                Section("Living Albums") {
                    ForEach(state.rules.filter { $0.albumLocalID != nil && !$0.likeAlbum }) { r in
                        HStack {
                            Label(r.title, systemImage: r.status == "active" ? "rectangle.stack.badge.play" : "pause.rectangle")
                                .lineLimit(1)
                            Spacer()
                            if r.pendingCount > 0 {
                                Text("\(r.pendingCount) new").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                            }
                        }
                        .tag(r.pendingPlanID.map { Source.plan($0) } ?? Source.rule(r.id))
                        .contextMenu {
                            Button(r.status == "active" ? "Pause" : "Resume") { state.pauseRule(r) }
                        }
                    }
                }
            }

            if !state.like.saved.isEmpty { SetsSection() }

            let chats = Array(state.chat.recent.prefix(15))
            let owned = Set(state.chat.recent.flatMap(\.views))
            let older = state.views.filter { !owned.contains($0.id) }.prefix(10)
            let fresh = state.chat.openSession == nil && (state.newChatPending || !state.chat.messages.isEmpty)   // a new chat not started yet
            if fresh || !chats.isEmpty || !older.isEmpty {
                Section("Recent Chats") {
                    if fresh {
                        Button { state.showChat = true } label: {
                            // Recent Chats is text only: an icon on every row only repeated itself.
                            Text(state.chat.messages.first(where: { $0.role == .user })?.text ?? "New Chat").lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .help("The chat open in the side panel. It's saved here once the assistant starts on your first message.")
                    }
                    ForEach(chats, id: \.session) { c in
                        Text(c.title)
                            .lineLimit(1)
                            .badge(c.views.count > 1 ? Text("\(c.views.count) sets") : nil)
                            .tag(Source.chat(c.session))
                            .help(c.views.isEmpty ? "A conversation. Opens in the side panel." : "A conversation, and the photos it showed")
                            .contextMenu {
                                Button("Delete Chat…", role: .destructive) { state.confirmChatDeletion = .chat(session: c.session, title: c.title) }
                            }
                    }
                    ForEach(older) { v in      // results from before conversations were kept
                        Text(v.title)
                            .lineLimit(1)
                            .badge(v.uuids.count)
                            .tag(Source.view(v.id))
                            .contextMenu {
                                Button("Delete…", role: .destructive) { state.confirmChatDeletion = .view(id: v.id, title: v.title) }
                            }
                    }
                }
            }

            if !state.photosAlbums.isEmpty {
                Section("Albums", isExpanded: $albumsOpen) {
                    ForEach(state.photosAlbums) { a in albumRow(a) }
                }
            }

            if state.plans.contains(where: { $0.kind == .hearts }) {
                Section("Favorites to Review") {
                    ForEach(state.plans.filter { $0.kind == .hearts }.prefix(20)) { p in planRow(p) }
                }
            }

        }
        .listStyle(.sidebar)
        // The list's own hard edge where it meets the status below.
        .scrollEdgeEffectStyle(.hard, for: .bottom)
        .onDeleteCommand {            // ⌫ on a chat (or one of its sets) in Recent Chats
            if let c = state.chatForSource { state.confirmChatDeletion = .chat(session: c.session, title: c.title) }
            else if case .view(let id) = state.source, let v = state.views.first(where: { $0.id == id }) {
                state.confirmChatDeletion = .view(id: id, title: v.title)
            }
        }
        .confirmationDialog(deletionTitle, isPresented: Binding(get: { state.confirmChatDeletion != nil },
                                                                set: { if !$0 { state.confirmChatDeletion = nil } }),
                            titleVisibility: .visible, presenting: state.confirmChatDeletion) { d in
            Button(d == .all ? "Delete All Chats" : "Delete", role: .destructive) {
                switch d {
                case .chat(let s, _): state.deleteChat(s)
                case .view(let id, _): state.deleteView(id)
                case .all: Task { _ = await state.deleteAllChats() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { d in
            Text(d == .all ? "Every conversation, the photos each one showed, and their transcripts on this Mac. Your photos aren't touched."
                           : "The conversation, the photos it showed, and its transcript on this Mac. Your photos aren't touched.")
        }
    }
}

extension SidebarView {
    var deletionTitle: String {
        switch state.confirmChatDeletion {
        case .chat(_, let t): "Delete “\(t)”?"
        case .view(_, let t): "Delete “\(t)”?"
        case .all: "Delete all chats?"
        case nil: ""
        }
    }

    /// An album, or a folder you can open, as in Photos' My Albums.
    func albumRow(_ a: PhotosAlbum) -> AnyView {
        if let kids = a.children {
            return AnyView(DisclosureGroup {
                ForEach(kids) { k in albumRow(k) }
            } label: {
                Label(a.title, systemImage: "folder")
            })
        }
        let pending = state.rules.first { $0.albumLocalID == a.id }?.pendingCount ?? 0
        return AnyView(HStack {
            Label(a.title, systemImage: "rectangle.stack").lineLimit(1)
            Spacer()
            if pending > 0 {
                Text("\(pending) to add").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
            } else {
                Text("\(a.count)").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .tag(Source.photosAlbum(a.id)))
    }

    func planRow(_ p: Plan) -> some View {
        HStack {
            Label(p.title, systemImage: p.kind == .album ? (p.ruleID != nil ? "rectangle.stack.badge.play" : "rectangle.stack.badge.plus") : "heart.circle")
                .lineLimit(1)
            Spacer()
            StatusBadge(status: p.status)
        }
        .tag(Source.plan(p.id))
        .help(p.summary ?? p.title)
    }
}

struct StatusBadge: View {
    let status: Plan.Status
    var body: some View {
        let (text, color): (String, Color) = switch status {
        case .proposed: ("Review", .orange)
        case .applied: ("Applied", .green)
        case .undone: ("Undone", .secondary)
        case .discarded: ("", .clear)
        }
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
    }
}

/// Index status in the toolbar: a compact button (a progress ring while working, a checkmark when done, a warning
/// if something needs you). Click for the details. Fixed width: a toolbar item that resizes as its text changes
/// can send AppKit into a layout loop.
struct IndexStatusPill: View {
    @Environment(AppState.self) private var state
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 6) {
                icon.frame(width: 16, height: 16)
                Text(short).font(.caption).monospacedDigit().lineLimit(1)
            }
            .frame(width: 112, alignment: .leading)
        }
        .help("What esoji is indexing")
        .popover(isPresented: $open, arrowEdge: .bottom) { IndexPopover() }
    }

    @ViewBuilder private var icon: some View {
        switch state.phase {
        case .finished:
            Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .embedding(_, let t) where t > 0:
            ProgressView(value: IndexingBanner.fraction(state)).progressViewStyle(.circular).controlSize(.mini)
        case .faces(let d, let t) where t > 0, .quality(let d, let t) where t > 0:
            ProgressView(value: Double(d), total: Double(t)).progressViewStyle(.circular).controlSize(.mini)
        case .downloading(_, let b, let x) where x > 0:
            ProgressView(value: SetupCard.fraction(b, x)).progressViewStyle(.circular).controlSize(.mini)
        default:
            ProgressView().controlSize(.mini)
        }
    }

    private var short: String {
        switch state.phase {
        case .idle: "Starting"
        case .setup: "Setting up"
        case .downloading(_, let b, let x): "Setting up \(Int(SetupCard.fraction(b, x) * 100))%"
        case .reading: "Reading Photos"
        case .extras: "Reading labels"
        case .embedding(_, let t): t > 0 ? "Indexing \(Int(IndexingBanner.fraction(state) * 100))%" : "Indexing"
        case .ranking: "Learning taste"
        case .faces(let d, let t): t > 0 ? "Faces \(Int(Double(d) / Double(t) * 100))%" : "Finding faces"
        case .quality(let d, let t): t > 0 ? "Quality \(Int(Double(d) / Double(t) * 100))%" : "Judging quality"
        case .finished: "Up to date"
        case .failed: "Needs attention"
        }
    }
}

/// The details behind the toolbar status: each indexing step with counts, what's left, problems, and actions.
struct IndexPopover: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let s = state.stats
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(headline).font(.headline)
                Text(subline).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if case .faces(let d, let t) = state.phase, t > 0 {
                    ProgressView(value: Double(d), total: Double(t)).progressViewStyle(.linear)
                    Text("\(d.formatted()) of \(t.formatted()) photos checked for faces").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                } else if case .quality(let d, let t) = state.phase, t > 0 {
                    ProgressView(value: Double(d), total: Double(t)).progressViewStyle(.linear)
                    Text("\(d.formatted()) of \(t.formatted()) photos judged").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                } else if case .downloading(_, let b, let x) = state.phase, x > 0 {
                    ProgressView(value: SetupCard.fraction(b, x)).progressViewStyle(.linear)
                } else if case .embedding(_, let t) = state.phase, t > 0 {
                    let (done, total) = IndexingBanner.understood(state)
                    ProgressView(value: IndexingBanner.fraction(state)).progressViewStyle(.linear)
                    Text("\(done.formatted()) of \(total.formatted()) photos and videos" + (state.indexedBackTo.map { " · back to \($0.formatted(.dateTime.month(.abbreviated).year()))" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                } else if busy {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                if Paths.bundledTaste != nil {
                    row("arrow.down.circle", "Search engine and image model", done: UserDefaults.standard.bool(forKey: "LibrarySetupDone"),
                        detail: UserDefaults.standard.bool(forKey: "LibrarySetupDone") ? "Installed on this Mac" : "Downloading (one time, about 3 GB)")
                }
                row("photo.stack", "Read Photos", done: s.assets > 0,
                    detail: "\(s.assets.formatted()) items · \(s.videos.formatted()) videos · \(s.hearts.formatted()) favorites")
                row("person.2", "Names and Apple's labels", done: state.indexNote?.contains("Full Disk Access") != true && s.assets > 0,
                    detail: state.indexNote?.contains("Full Disk Access") == true ? "Optional, needs Full Disk Access" : "From Photos")
                let (understood, embeddable) = IndexingBanner.understood(state)
                row("sparkle.magnifyingglass", "Understand photos for search", done: embeddable > 0 && understood >= embeddable,
                    detail: "\(understood.formatted()) of \(embeddable.formatted())" + (embeddable > 0 ? " (\(Int(IndexingBanner.fraction(state) * 100))%)" : ""))
                row("heart.text.square", "Learn your taste", done: s.ranked > 0,
                    detail: s.ranked > 0 ? "\(s.ranked.formatted()) photos ranked from your \(s.hearts.formatted()) favorites" : (s.hearts < 5 ? "Suggestions go by photo quality until you favorite a few" : "After photos are understood"))
                row("face.smiling", "Find faces", done: s.facesChecked > 0 && s.facesChecked >= s.photos,
                    detail: "\(s.facesChecked.formatted()) of \(s.photos.formatted()) photos checked · \(s.faces.formatted()) faces")
                row("camera.aperture", "Judge photo quality", done: s.photos > 0 && s.qualityScored >= s.photos,
                    detail: "\(s.qualityScored.formatted()) of \(s.photos.formatted()) photos · sharpness, light and framing, on this Mac")
                row("text.quote", "Deeper: captions, text in photos, video moments", done: nil,
                    detail: "\(s.captions.formatted()) described · \(s.textRead.formatted()) read · \(s.videosIndexed.formatted()) of \(s.videos.formatted()) videos")
            }
            if let note = state.indexNote {
                Text(note).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if note.contains("Full Disk Access") {
                    Button("Open Full Disk Access Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                    }
                    .controlSize(.small)
                }
            }
            if case .failed(let m) = state.phase {
                Text(m).font(.caption).foregroundStyle(.red).textSelection(.enabled).lineLimit(6)
            }
            Divider()
            HStack {
                Button { state.reindex() } label: { Label("Update Index", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(busy)
                Spacer()
                Button { NSWorkspace.shared.activateFileViewerSelecting([AppLog.url]) } label: { Label("Show Log", systemImage: "doc.text") }
            }
            .controlSize(.small)
        }
        .padding(16)
        .frame(width: 360)
    }

    private var busy: Bool {
        switch state.phase { case .finished, .failed: false; default: true }
    }

    private var headline: String {
        switch state.phase {
        case .idle: "Starting"
        case .setup, .downloading: "Setting up esoji"
        case .reading: "Reading your Photos library"
        case .extras: "Reading names and labels"
        case .embedding: "Understanding your photos"
        case .ranking: "Learning your taste"
        case .faces: "Finding faces"
        case .quality: "Judging photo quality"
        case .finished: "Up to date"
        case .failed: "Indexing stopped"
        }
    }

    private var subline: String {
        switch state.phase {
        case .setup(let m): m
        case .downloading(let engine, let b, let x): SetupCard.detail(engine: engine, bytes: b, expected: x)
        case .embedding: "Newest first, so recent photos are searchable soonest. You can use esoji meanwhile."
        case .faces: "On this Mac, for Remove a Person. Only a numeric fingerprint of each face is kept."
        case .quality: "Favorites first, then newest, on this Mac. Suggestions get better as it goes; it steps aside for new photos."
        case .finished: "New photos are picked up automatically."
        case .failed: "Update Index tries again. If it keeps stopping, Show Log has the details."
        default: "This runs in the background."
        }
    }

    /// done: true = finished, false = not yet, nil = optional extra
    private func row(_ icon: String, _ title: String, done: Bool?, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout)
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 6)
            switch done {
            case .some(true): Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .some(false): Image(systemName: "circle.dotted").foregroundStyle(.secondary)
            case .none: Image(systemName: "plus.circle").foregroundStyle(.tertiary)
            }
        }
    }
}
