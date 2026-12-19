import SwiftUI

/// Suggested Albums as a gallery of cards: a cover mosaic, the name, what it is, and Create / Discard right on the
/// card. Click a card to review it photo by photo. New suggestions are made from the side panel (AlbumIdeasCard and
/// its message box); placeholder cards shimmer while they're being made.
struct AlbumsGallery: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Color.clear.frame(height: 40)                          // room under the floating switch
                if let e = state.planError { Text(e).font(.callout).foregroundStyle(.red) }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 340), spacing: 20)], spacing: 24) {
                    if state.albumFilter == "review" {
                        ForEach(0..<state.pendingSuggestions, id: \.self) { _ in SkeletonCard() }
                    }
                    ForEach(state.albumPlans) { p in AlbumCard(plan: p) }
                }
                Color.clear.frame(height: 60)                          // room under the toast
            }
            .padding(20)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay {
            if state.albumPlans.isEmpty && state.pendingSuggestions == 0 {
                ContentUnavailableView {
                    Label(state.albumFilter == "review" ? "No suggestions to review" : "No albums created yet", systemImage: "rectangle.stack.badge.plus")
                } description: {
                    Text(state.albumFilter == "review" ? "Describe an album in the side panel, or pick More Trips, Best Of or Places You Love." : "Albums you create from suggestions appear here.")
                } actions: {
                    if state.albumFilter == "review" && !state.showChat {
                        Button("Show Album Ideas") { state.showChat = true }.buttonStyle(.glass)
                    }
                }
            }
        }
        .overlay(alignment: .top) {
            FloatingStrip {
                Picker("", selection: $state.albumFilter) {
                    Text("To Review").tag("review")
                    Text("Created").tag("created")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Text("\(state.albumPlans.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).padding(.trailing, 6)
            }
            .fixedSize()
        }
        .overlay(alignment: .bottom) {
            if let t = state.toast {
                ToastBar(toast: t)
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
            }
        }
        .animation(.smooth, value: state.albumPlans.map(\.id))
        .animation(.smooth, value: state.pendingSuggestions)
        .animation(.smooth, value: state.toast)
    }
}

/// The side panel's top card on Suggested Albums: batches made on this Mac, and the assistant when it's on.
struct AlbumIdeasCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let busy = state.suggestingAlbums
        let ai = state.chatOn && state.assistantInstalled
        VStack(alignment: .leading, spacing: 12) {
            Label("Album ideas", systemImage: "rectangle.stack.badge.plus").font(.headline)
            Text("Pick a kind to get a batch, or describe one album below. They're made on this Mac and wait in To Review until you create them.")
                .font(.callout).foregroundStyle(.secondary)
            GlassEffectContainer(spacing: 8) {
                VStack(alignment: .leading, spacing: 8) {
                    idea("More Trips", "airplane.departure") { state.suggestMoreAlbums("trips") }
                    idea("Best of Years and Seasons", "calendar") { state.suggestMoreAlbums("best_of") }
                    idea("Places You Love", "mappin.and.ellipse") { state.suggestMoreAlbums("themes") }
                    if ai {
                        idea("Ask \(state.assistant.short) for Ideas", "sparkles") { state.askForAlbumIdeas() }
                            .disabled(state.chat.busy)
                    }
                }
            }
            .disabled(busy)
            if busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Making suggestions…").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !ai {
                Text("Choose an assistant in Settings > Assistant to brainstorm albums with it too.").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.top, 6)
    }

    private func idea(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.glass)
    }
}

/// One suggestion: a cover of its best photos, the name, what kind of album it is, and quick actions.
struct AlbumCard: View {
    @Environment(AppState.self) private var state
    let plan: Plan
    @State private var hovering = false

    private var cover: [String] {
        Array(plan.items.sorted { $0.confidence > $1.confidence }.prefix(4).map(\.uuid))
    }

    private var kind: (String, String) {
        if state.targetAlbum(plan) != nil { return ("Add to album", "plus.rectangle.on.rectangle") }
        if plan.ruleID != nil { return ("Living album", "rectangle.stack.badge.play") }
        if plan.title.hasPrefix("Best of") || ["Winter", "Spring", "Summer", "Fall"].contains(where: { plan.title.hasPrefix($0 + " ") }) {
            return ("Best of", "calendar")
        }
        if plan.summary?.contains("Trip highlights") == true { return ("Trip", "airplane") }
        return ("Album", "rectangle.stack")
    }

    private var dates: String? {
        guard let s = plan.summary, let dot = s.range(of: ". "), s.first?.isLetter == true,
              s[..<dot.lowerBound].contains(where: \.isNumber) else { return nil }
        return String(s[..<dot.lowerBound])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Mosaic(uuids: cover)
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(.rect(cornerRadius: 12))
                .overlay(alignment: .topTrailing) {
                    if hovering && plan.status == .proposed {
                        Button { state.discard(plan) } label: { Image(systemName: "xmark") }
                            .buttonStyle(.glass).controlSize(.small)
                            .help("Discard this suggestion")
                            .padding(8)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Label(kind.0, systemImage: kind.1)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .glassEffect(.regular, in: .capsule)
                        .padding(8)
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(state.planTitle(plan)).font(.headline).lineLimit(1)
                Text([dates, "\(plan.items.count) photos"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 4).padding(.top, 10)
            HStack(spacing: 8) {
                Button("Review") { state.select(.plan(plan.id)) }
                    .buttonStyle(.glass)
                Spacer()
                if plan.status == .proposed {
                    Button { state.createFromCard(plan) } label: { Label(state.targetAlbum(plan) != nil ? "Add" : "Create", systemImage: "plus") }
                        .buttonStyle(.glassProminent)
                        .disabled(state.applying)
                        .help("Create this album in Photos (in the esoji folder). Undo removes it.")
                } else {
                    Label("In Photos", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 4).padding(.top, 10)
        }
        .contentShape(.rect)
        .onTapGesture { state.select(.plan(plan.id)) }
        .onHover { hovering = $0 }
        .help(plan.summary ?? "")
    }
}

/// One big photo and three small ones, like an album cover.
private struct Mosaic: View {
    let uuids: [String]
    var body: some View {
        GeometryReader { g in
            HStack(spacing: 3) {
                Thumb(uuid: uuids.first).frame(width: uuids.count > 1 ? g.size.width * 0.66 : g.size.width)
                if uuids.count > 1 {
                    VStack(spacing: 3) {
                        ForEach(uuids.dropFirst().prefix(3), id: \.self) { Thumb(uuid: $0) }
                    }
                }
            }
        }
    }
}

private struct Thumb: View {
    let uuid: String?
    @State private var image: NSImage?
    var body: some View {
        Color.clear
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipped()
            .task(id: uuid) { if let uuid { image = await ThumbCache.shared.image(uuid, side: 300) } }
    }
}

/// A placeholder card while a suggestion is being made, with a soft shimmer.
struct SkeletonCard: View {
    @State private var phase = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 12).fill(.quaternary).aspectRatio(4 / 3, contentMode: .fit)
            RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 160, height: 14)
            RoundedRectangle(cornerRadius: 4).fill(.quaternary).frame(width: 110, height: 10)
            HStack {
                Capsule().fill(.quaternary).frame(width: 64, height: 22)
                Spacer()
                Capsule().fill(.quaternary).frame(width: 74, height: 22)
            }
        }
        .opacity(phase ? 0.45 : 1)
        .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: phase)
        .onAppear { phase = true }
        .accessibilityLabel("Making a suggestion")
    }
}
