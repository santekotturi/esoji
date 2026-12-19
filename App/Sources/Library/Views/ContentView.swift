import SwiftUI

struct ContentView: View {
    @State private var searchPresented = false
    @State private var sidebarVisible = true
    @FocusState private var searchFocused: Bool
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        HSplitView {
            if sidebarVisible {
                SidebarView()
                    .safeAreaInset(edge: .top, spacing: 0) {
                        PaneHeader {
                            Spacer(minLength: 0)
                            Button("Hide Sidebar", systemImage: "sidebar.left") { sidebarVisible = false }
                                .labelStyle(.iconOnly)
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .help("Hide sidebar")
                        }
                    }
                    .frame(minWidth: 210, idealWidth: 240, maxWidth: 320)
                    .background(.regularMaterial)
                    .ignoresSafeArea(.container, edges: .top)
            }
            VStack(spacing: 0) {
                galleryHeader
                galleryContent
                    .overlay(alignment: .top) {
                        if searchPresented { searchPalette(text: $state.searchText) }
                    }
            }
            .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            .ignoresSafeArea(.container, edges: .top)
            .onChange(of: state.findRequested) { openSearch() }
            .onChange(of: state.searchText) { state.typed() }
            .sheet(isPresented: Binding(get: { state.showPairs }, set: { if !$0 { state.endThisOrThat() } })) {
                ThisOrThatView()
            }
            .sheet(isPresented: $state.showCloudConsent) { CloudConsentView() }
            .modifier(SetDialogs())
            .confirmationDialog("Delete \(state.deleteNoun(state.pendingDelete ?? []))?",
                                isPresented: Binding(get: { state.pendingDelete != nil }, set: { if !$0 { state.pendingDelete = nil } }),
                                titleVisibility: .visible) {
                let us = state.pendingDelete ?? []
                HumanConfirmation.deleteButton("Delete", uuids: Set(us)) { ok in
                    state.deletePhotos(us, confirmation: ok)
                } refused: {
                    state.toast = AppState.Toast(text: "Deleting needs a click with the mouse on Delete. Nothing was deleted.", planID: nil)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("It's deleted from all your devices. macOS will ask you to confirm, and it stays in Recently Deleted in Photos for 30 days.")
            }
            .onAppear { HumanConfirmation.watchClicks() }
            .onChange(of: state.cloudOn) { _, on in if on && state.searchPlanner == "off" && state.assistantInstalled { state.searchPlanner = "assistant" } }
            // The assistant needs Photos access; the person's open/closed choice is kept for when it's back.
            if state.showChat && !HomeView.accessOff(state) {
                ChatPanel(searchPresented: searchPresented)
                    .frame(minWidth: 320, idealWidth: 380, maxWidth: 1000, maxHeight: .infinity)
                    .background(.regularMaterial)
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var galleryContent: some View {
        ZStack {
            if state.source == .home {
                HomeView()          // Home says itself when Photos access is off
            } else if !state.authorized {
                AccessView()
            } else if state.source == .duplicates {
                DuplicatesView()
            } else if state.source == .digests {
                DigestView()
            } else if state.source == .albums {
                AlbumsGallery()
            } else if state.source == .removePerson {
                RemovePersonView()
            } else {
                GridView()
            }
            if let a = state.viewer {
                ViewerView(asset: a)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(2)
            }
        }
        .animation(.smooth(duration: 0.25), value: state.viewer)
    }

    private var galleryTitle: String {
        if case .photosAlbum = state.source { return state.albumTitle ?? "Album" }
        if let set = state.openSavedSet { return set.name }
        if let chat = state.chatForSource {
            if case .view(let id) = state.source, let view = state.views.first(where: { $0.id == id }) { return view.title }
            return chat.title
        }
        return state.source.title
    }

    private var galleryHeader: some View {
        PaneHeader {
            if !sidebarVisible {
                // The window's traffic lights sit over the leading pane.
                Button("Show Sidebar", systemImage: "sidebar.left") {
                    sidebarVisible = true
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("Show sidebar")
                .padding(.leading, 66)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(galleryTitle).font(.headline).accessibilityAddTraits(.isHeader)
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)

            if state.source == .home {
                // Home: the two ways to ask, named (Search, and the assistant while its panel is closed). Neither
                // while Photos access is off: there's nothing to search or ask about yet.
                if !HomeView.accessOff(state) {
                    // Full-strength labels: the glass alone reads as disabled on dark paper.
                    Button {
                        if searchPresented { closeSearch() } else { openSearch() }
                    } label: {
                        Label("Search", systemImage: "magnifyingglass").foregroundStyle(.primary)
                    }
                    .help("Search photos (⌘F)")
                    if !state.showChat {
                        Button { state.showChat = true } label: {
                            Label("Assistant", systemImage: "bubble.left.and.text.bubble.right").foregroundStyle(.primary)
                        }
                        .help("Show the assistant (⌘K)")
                    }
                }
            } else if state.authorized {
                if state.source == .best {
                    Button {
                        state.startThisOrThat()
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            Text("Improve Suggestions")
                            Image(systemName: "rectangle.on.rectangle.angled")
                        }
                    }
                    .accessibilityLabel("Improve Suggestions")
                    .help("Open This or That to teach esoji which photos you’d keep")
                }
                if state.source == .best || state.source == .bestVideos {
                    RankingButton().id(state.source)
                }
                sortAndSearchMenu
                Slider(value: Binding(get: { state.tileSize }, set: { state.tileSize = $0 }), in: 90...360) {
                    Text("Thumbnail Size")
                }
                .labelsHidden()
                .frame(minWidth: 44, idealWidth: 82, maxWidth: 96)
                .padding(.horizontal, 10)
                .frame(height: 34)
                .glassEffect(.regular, in: .capsule)
                .help("Thumbnail size")
                if state.canFindMoreLikeThese {
                    Button("Find More Like These", systemImage: "square.stack.3d.up") {
                        state.findMoreLikeThese()
                    }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .help("Find more like these (⌘L)")
                }
                Button("Search Photos", systemImage: "magnifyingglass") {
                    if searchPresented { closeSearch() } else { openSearch() }
                }
                .labelStyle(.iconOnly)
                .buttonBorderShape(.circle)
                .help("Search photos (⌘F)")
            }
            if !state.showChat && state.source != .home {
                Button("Show Assistant", systemImage: "sidebar.right") { state.showChat = true }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .help("Show assistant (⌘K)")
            }
        }
        .controlSize(.large)
        .buttonStyle(.glass)
        .background(state.source == .home ? Color.homePaper : Color(nsColor: .controlBackgroundColor))
    }

    private func openSearch() {
        searchPresented = true
        searchFocused = true
    }

    private func closeSearch() {
        searchFocused = false
        searchPresented = false
    }

    private func searchPalette(text: Binding<String>) -> some View {
        ZStack(alignment: .top) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: closeSearch)
                .accessibilityHidden(true)

            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search photos, e.g. the dog on a summit", text: text)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
                    .onKeyPress(.escape) {
                        closeSearch()
                        return .handled
                    }
                    .onSubmit {
                        state.submitSearch()
                        closeSearch()
                    }
                Button("Close Search", systemImage: "xmark", action: closeSearch)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Close search (Esc)")
            }
            .padding(12)
            .background(.regularMaterial, in: .rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary) }
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .frame(maxWidth: 500)
            .padding(12)
        }
        .onExitCommand(perform: closeSearch)
    }

    private var sortAndSearchMenu: some View {
        Menu {
            Picker("Sort", selection: Binding(get: { state.sort }, set: { state.sort = $0 })) {
                ForEach(AppState.SortMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)

            Picker("Search understanding", selection: Binding(get: { state.effectivePlanner }, set: { new in
                if new == "assistant" && !state.cloudOn { state.showCloudConsent = true } else { state.searchPlanner = new }
            })) {
                Text(OnDeviceSearch.available ? "Apple Intelligence (on this Mac, private)" : "Apple Intelligence (not available)").tag("apple")
                    .disabled(!OnDeviceSearch.available)
                Text(!state.assistant.isCloud ? "Smarter, with Claude Code or Codex (asks first)"
                     : !state.assistantInstalled ? "\(state.assistant.short) (install \(state.assistant.title) first)"
                     : state.cloudNames ? "\(state.assistant.short), smarter (sends search text and names)" : "\(state.assistant.short), smarter (sends search text)").tag("assistant")
                Text("Off (instant only)").tag("off")
            }
            .pickerStyle(.inline)
            if let why = OnDeviceSearch.unavailableReason {
                Text("Instant results only: \(why)")
            }
        } label: {
            Label("Sort and Search", systemImage: "arrow.up.arrow.down").labelStyle(.iconOnly)
        }
        .menuStyle(.button)
        .buttonStyle(.glass)
        .fixedSize()
        .help("Sort and search options")
    }

    private var subtitle: String {
        if state.source == .home { return HomeView.subtitle(state) }
        if state.searching { return "Searching…" }
        if state.refining { return "Refining…" }
        if state.authorized && (state.source == .best || state.source == .bestVideos) {
            if state.suggesting { return "Ranking…" }
            let choice = state.basedOnTitle.flatMap { title in
                state.source == .best ? "Similar to \(title)" : nil
            } ?? (state.lensPrompt.isEmpty ? state.lensTitle : "Custom subject")
            let summary = choice.count > 34 ? String(choice.prefix(33)) + "…" : choice
            return state.source == .best ? "Last 6 months · \(summary)" : summary
        }
        let n = state.assets.count
        return n == 0 ? "" : "\(n.formatted()) \(n == 1 ? "item" : "items")"
    }
}

/// The same header baseline and drag area for each full-height pane.
struct PaneHeader<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) { content }
                .padding(.horizontal, 14)
                .frame(height: 52)
                .background {
                    Rectangle().fill(.clear)
                        .contentShape(Rectangle())
                        .gesture(WindowDragGesture())
                        .accessibilityHidden(true)
                }
            Divider()
        }
    }
}

/// Opens ranking options from the gallery header.
private struct RankingButton: View {
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "slider.horizontal.3")
                Text("Ranking")
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
        }
        .fixedSize()
        .accessibilityLabel("Ranking")
        .help("Choose what rises to the top")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            RankingPanel { isPresented = false }
        }
    }
}

private struct RankingPanel: View {
    @Environment(AppState.self) private var state
    @FocusState private var descriptionFocused: Bool
    @State private var describing = false
    @State private var description = ""
    let dismiss: () -> Void

    private var isFavorites: Bool { state.source == .best }
    private var showsSubjects: Bool { !isFavorites || state.basedOnTitle == nil }
    private var trimmedDescription: String { description.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(isFavorites ? "Rank suggested favorites" : "Rank videos")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(isFavorites
                     ? "Choose what rises to the top among recent photos you haven’t favorited."
                     : "Choose what rises to the top among your videos.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            if isFavorites { RankingReferencePicker() }
            if showsSubjects {
                Picker("Prioritize", selection: subject) {
                    ForEach(AppState.lenses, id: \.id) { lens in
                        Label(lens.title, systemImage: lens.icon).tag(lens.id)
                    }
                    Divider()
                    Label("Something specific…", systemImage: "text.bubble").tag("")
                }
                .pickerStyle(.menu)

                if describing {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("What should esoji look for?").font(.subheadline.weight(.medium))
                        TextField(isFavorites ? "e.g. dogs swimming in lakes" : "e.g. dogs running on the beach", text: $description)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("What should esoji look for?")
                            .focused($descriptionFocused)
                            .onSubmit(applyDescription)
                        Button("Update Ranking", action: applyDescription)
                            .buttonStyle(.borderedProminent)
                            .disabled(trimmedDescription.isEmpty)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } else {
                Text("Photos that look like the selected set or album rise to the top.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(width: 320)
        .onAppear {
            description = state.lensPrompt
            describing = !description.isEmpty
        }
    }

    private var subject: Binding<String> {
        Binding(get: { describing ? "" : state.lens }, set: { choice in
            describing = choice.isEmpty
            if describing {
                descriptionFocused = true
            } else {
                state.setLens(choice)
            }
        })
    }

    private func applyDescription() {
        guard !trimmedDescription.isEmpty else { return }
        state.lensPrompt = trimmedDescription
        state.reload()
        dismiss()
    }
}

struct AccessView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ContentUnavailableView {
            Label("esoji needs access to Photos", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text("Choose Full Access so esoji can index your whole library. It changes a photo only when you click to.")
        } actions: {
            Button("Open Privacy Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
            }
            .buttonStyle(.glassProminent)
        }
        // Back from System Settings with access turned on: start, instead of waiting for a relaunch.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.recheckPhotosAccess()
        }
    }
}
