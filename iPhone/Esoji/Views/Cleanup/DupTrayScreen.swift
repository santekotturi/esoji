import Photos
import SwiftUI

/// The Duplicates deck's tray: the photos marked with a right swipe, group by group with the photo each group keeps
/// beside what goes. Un-mark a photo (it stays with its group) or a whole group (it goes back to the deck). Deleting
/// happens here and only here, from the one Delete button: it checks the marks against the groups as they are now
/// (DupMarks.validated), works out the plan from Photos as it is now (CleanupModel.askToMerge → ConfirmedDelete.plan),
/// shows esoji's confirmation with the exact counts, and only that dialog's Delete button can make the confirmation
/// ConfirmedDelete.perform needs; then iOS asks again, and deleted photos stay in Recently Deleted for 30 days.
struct DupTrayScreen: View {
    let kind: String
    @Environment(AppModel.self) private var app
    @State private var cleanup = CleanupModel.shared
    @State private var marks = DupMarks.shared
    @State private var facts = PhotoFacts.shared

    private var title: String { "Tray" }
    private var noun: (one: String, many: String) { kind == "duplicates" ? ("copy", "copies") : ("shot", "shots") }
    private var checked: (groups: [DupGroup], stale: [DupMark]) { marks.validated(kind, groups: cleanup.groups(kind)) }
    private var goes: [String] { checked.groups.flatMap(\.toDelete) }

    var body: some View {
        let c = checked
        let n = c.groups.reduce(0) { $0 + $1.toDelete.count }
        List {
            if !c.groups.isEmpty {
                Section {
                    Text("Each group keeps the photo you chose. Un-mark a photo to keep it too, or a group to see it in the deck again. Nothing is deleted until you tap Delete and confirm.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
            }
            ForEach(c.groups) { g in
                Section {
                    TrayRow(id: DupDeck.keeper(g), fact: facts[DupDeck.keeper(g)], kept: true, unmark: nil)
                    ForEach(g.toDelete, id: \.self) { id in
                        TrayRow(id: id, fact: facts[id], kept: false) { unmark(photo: id, in: g) }
                    }
                } header: {
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            if let d = g.created { Text(d.formatted(date: .abbreviated, time: .omitted)).font(.headline).foregroundStyle(.primary) }
                            Text(groupLine(g)).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Un-mark Group") { unmark(group: g.id) }
                            .font(.subheadline.weight(.semibold))
                            .textCase(nil)
                            .frame(minHeight: 44)
                            .accessibilityHint("Nothing in this group will be deleted; it goes back to the deck")
                    }
                }
            }
            if !c.stale.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(c.stale.count == 1 ? "1 group changed in Photos since you marked it" : "\(c.stale.count) groups changed in Photos since you marked them")
                            .font(.subheadline.weight(.semibold))
                        Text("Their marks no longer match a group (a photo was deleted or the group changed), so nothing in them will be deleted.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Clear These Marks") { clear(c.stale) }.frame(minHeight: 44)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(title)
        .modifier(Subtitle(text: subtitle(n)))
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if c.groups.isEmpty, c.stale.isEmpty {
                ContentUnavailableView {
                    Label("The Tray Is Empty", systemImage: "tray")
                } description: {
                    Text("Swipe right on a group in the deck to keep one photo and mark the other \(noun.many) here. Nothing is deleted until you confirm here.")
                }
            }
        }
        // A bar of its own at the bottom, with the system's scroll edge effect, so the list scrolls clear of it.
        .safeAreaBar(edge: .bottom) {
            if n > 0 { deleteBar(n) }
        }
        .scrollEdgeEffectStyle(.hard, for: .bottom)
        .overlay {
            if cleanup.preparing || cleanup.busy {
                ProgressView(cleanup.preparing ? "Checking the photos…" : "Waiting for Photos…")
                    .padding(20).glassEffect(.regular, in: .rect(cornerRadius: 16))
            }
        }
        .overlay(alignment: .bottom) { CleanupMessage() }
        .modifier(DeleteConfirmationDialog(plan: cleanup.confirmation(for: "tray"),
                                           confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) },
                                           refused: { cleanup.refused() }))
        .onAppear { cleanup.message = nil; cleanup.refreshIfNeeded() }
        .onChange(of: app.indexGeneration) { cleanup.refreshIfNeeded() }
        .task(id: marks.marks(kind)) {
            await facts.load(marks.marks(kind).flatMap { [$0.keep] + $0.marked })
        }
    }

    private func subtitle(_ n: Int) -> String? {
        guard n > 0 else { return nil }
        if let b = facts.bytes(goes) { return "\(n.formatted()) marked · \(PhotoFacts.size(b))" }
        return "\(n.formatted()) marked"
    }

    private func groupLine(_ g: DupGroup) -> String {
        let n = g.toDelete.count
        var s = "Keeps \(g.ids.count - n) · \(n) marked"
        if let b = facts.bytes(g.toDelete) { s += " · \(PhotoFacts.size(b))" }
        return s
    }

    /// The one Delete button (the only red on these screens, as in Photos): esoji's confirmation for exactly the marked
    /// photos that are still valid, then iOS's prompt.
    private func deleteBar(_ n: Int) -> some View {
        VStack(spacing: 8) {
            Button(role: .destructive) {
                let c = marks.validated(kind, groups: cleanup.groups(kind))
                cleanup.askToMerge(c.groups, kind: kind, from: "tray")
            } label: {
                Label("Delete \(n.formatted()) Marked \(n == 1 ? "Photo" : "Photos")…", systemImage: "trash")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.glassProminent)
            .tint(.red)
            .disabled(cleanup.busy || cleanup.preparing)
            Text("esoji shows exactly what goes and asks you to confirm, then iOS asks too. Deleted photos stay in Recently Deleted for 30 days.")
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private func unmark(photo id: String, in g: DupGroup) {
        withAnimation(.smooth) { marks.unmark(photo: id, groupID: g.id, kind: kind) }
        // Kept in the list's choice too, so See All and Merge All… keep it as well.
        if let shared = cleanup.group(kind, g.id), !shared.kept(id), !shared.keepsNone { cleanup.choose(shared, id, adding: true) }
        if !marks.isMarked(g.id, kind: kind) { DupDeck.of(kind).trayUnmarked(g.id) }
    }

    private func unmark(group id: String) {
        withAnimation(.smooth) { marks.unmark(id, kind: kind) }
        DupDeck.of(kind).trayUnmarked(id)
    }

    private func clear(_ stale: [DupMark]) {
        withAnimation(.smooth) { marks.drop(stale) }
        for m in stale { DupDeck.of(kind).trayUnmarked(m.groupID) }
    }
}

/// One photo in the tray: a thumbnail, KEEP or Marked, its facts, and Un-mark for a marked one.
private struct TrayRow: View {
    let id: String
    let fact: PhotoFacts.Fact?
    let kept: Bool
    let unmark: (() -> Void)?
    @State private var image: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Rectangle().fill(.quaternary)
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .frame(width: 64, height: 64)
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(kept ? Color.green : .clear, lineWidth: 2.5)
            }
            .opacity(kept ? 1 : 0.8)
            VStack(alignment: .leading, spacing: 3) {
                Text(kept ? "Keep" : "Marked")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(kept ? Color.green : Color.primary)
                if let fact {
                    HStack(spacing: 4) {
                        if fact.favorite { Image(systemName: "heart.fill").accessibilityLabel("Favorite") }
                        Text(DupCardView.factLine(fact, compact: false)).monospacedDigit()
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            if let unmark {
                Button("Un-mark", action: unmark)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .frame(minHeight: 44)
                    .accessibilityHint("Keeps this photo; it won't be deleted")
            }
        }
        .accessibilityElement(children: .combine)
        .task(id: id) {
            if let a = Covers.photo(localId: id) { image = await Covers.image(a, side: 64) }
        }
    }

    init(id: String, fact: PhotoFacts.Fact?, kept: Bool, unmark: (() -> Void)?) {
        self.id = id; self.fact = fact; self.kept = kept; self.unmark = unmark
    }
}
