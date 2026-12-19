import Photos
import SwiftUI

/// The Taste Machine (This or That on the Mac; the phone's name for it): two near-identical shots, one above the other in portrait (side by side in landscape). A tap picks
/// the one you'd keep; under them, as on the Mac: "Neither is good", "Skip" and "Both are good". Answers are stored as
/// the Mac stores them: a pick in the pairs table (the ranking pass counts it three times in the keeper direction),
/// "Both are good" as two keeper examples (feedback "this-or-that"), "Neither is good" as two turn-downs (feedback
/// "hearts": never suggested again). The ranking pass runs again every 25 picks and approvals, and when you're done.
struct ThisOrThatView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var pair: LibraryIndex.PairPick?
    @State private var loading = true
    @State private var picks = 0              // all picks so far, in the index
    @State private var session = 0            // answers this time
    @State private var teaching = 0           // picks and approvals this time: what the ranking pass learns from
    @State private var error: String?
    @State private var chosen: String?        // the photo just tapped, highlighted for a moment
    @State private var saveError: String?     // an answer that couldn't be saved: the pair stays for another try

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Taste Machine")
                .navigationBarTitleDisplayMode(.inline)
                .navigationSubtitle(picks == 1 ? "1 pick so far" : "\(picks.formatted()) picks so far")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .task { await start() }
        .onDisappear { if teaching > 0 { app.tasteChanged() } }
    }

    @ViewBuilder private var content: some View {
        if let pair {
            VStack(spacing: 12) {
                Text("Which photos would you keep? Your answers help esoji rank future suggestions. Nothing changes in Apple Photos.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                ViewThatFits(in: .horizontal) {
                    // Wide (landscape): side by side. Tall (portrait): one above the other.
                    HStack(spacing: 10) { images(pair) }.frame(minWidth: 640)
                    VStack(spacing: 10) { images(pair) }
                }
                .id(pair.first + pair.second)
                .transition(.opacity)
                if let saveError {
                    Text(saveError).font(.footnote).foregroundStyle(.secondary)
                }
                HStack(alignment: .top, spacing: 8) {
                    answer("Neither is good", icon: "hand.thumbsdown", effect: "Leave both out of suggestions") {
                        Task { await rejectBoth(pair) }
                    }
                    answer("Skip", icon: "forward", effect: "Give no feedback") { Task { await next() } }
                    answer("Both are good", icon: "hand.thumbsup", effect: "Use both as examples") {
                        Task { await approveBoth(pair) }
                    }
                }
                if teaching > 0 && teaching % 25 == 0 {
                    Text("Re-learning your taste from your answers…").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
            .animation(.smooth(duration: 0.2), value: pair)
        } else if loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error {
            ContentUnavailableView {
                Label("The Taste Machine Isn't Ready", systemImage: "rectangle.on.rectangle.angled")
            } description: { Text(error) } actions: {
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }
        } else {
            ContentUnavailableView {
                Label(session > 0 ? "That's All for Now" : "No Pairs to Compare", systemImage: "rectangle.on.rectangle.angled")
            } description: {
                Text(emptyText)
            } actions: {
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }
        }
    }

    /// One of the answers under the photos: a glass button, and what it does under it (the Mac's wording).
    private func answer(_ title: String, icon: String, effect: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 4) {
            Button(action: action) {
                VStack(spacing: 4) {
                    Image(systemName: icon).font(.title3)
                    Text(title).font(.footnote.weight(.semibold))
                        .lineLimit(2, reservesSpace: true).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass).controlSize(.large)
            .disabled(chosen != nil)
            .accessibilityHint(effect)
            Text(effect)
                .font(.caption2).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyText: String {
        if app.counts.ranked == 0 {
            return "esoji finds near-identical shots once it has looked at your photos and ranked them. Try again after indexing."
        }
        let thanks = session > 0 ? "Thanks: \(session == 1 ? "1 answer" : "\(session) answers") this time. " : ""
        return thanks + "There are no more near-identical shots from the last year to compare. New bursts and retakes show up here after indexing."
    }

    @ViewBuilder private func images(_ p: LibraryIndex.PairPick) -> some View {
        PairImage(localId: p.first, chosen: chosen) { Task { await pick(p.first, over: p.second) } }
            .accessibilityLabel("Keep the first photo")
        PairImage(localId: p.second, chosen: chosen) { Task { await pick(p.second, over: p.first) } }
            .accessibilityLabel("Keep the second photo")
    }

    private func start() async {
        guard let index = app.index else { loading = false; error = "The index isn't open yet. Settings shows what's happening."; return }
        picks = await index.pairCount
        await next()
    }

    private func next() async {
        guard let index = app.index else { return }
        do {
            let p = try await index.nextPair()
            withAnimation { pair = p }
        } catch {
            self.error = error.localizedDescription
            pair = nil
        }
        chosen = nil
        loading = false
    }

    private func pick(_ winner: String, over loser: String) async {
        guard let index = app.index, chosen == nil else { return }
        chosen = winner
        await save(teaches: true) { picks = try await index.recordPair(winner: winner, loser: loser) }
    }

    /// "Both are good": two keeper examples, no winner. The ranking pass learns from them as from favorites.
    private func approveBoth(_ p: LibraryIndex.PairPick) async {
        guard let index = app.index, chosen == nil else { return }
        await save(teaches: true) { try await index.approvePair(p.first, p.second) }
    }

    /// "Neither is good": both turned down for good (out of Suggested Favorites too, as on the Mac); teaches no winner.
    private func rejectBoth(_ p: LibraryIndex.PairPick) async {
        guard let index = app.index, chosen == nil else { return }
        await save(teaches: false) {
            try await index.rejectPair(p.first, p.second)
            SuggestedModel.shared.gallery.remove([p.first, p.second])
        }
    }

    /// Saves an answer, then shows the next pair. If it can't be saved, the pair stays with a note to try again.
    private func save(teaches: Bool, _ write: () async throws -> Void) async {
        do {
            try await write()
            saveError = nil
            session += 1
            if teaches {
                teaching += 1
                if teaching % 25 == 0 { app.tasteChanged() }      // re-learn the keeper score from the new answers
            }
        } catch {
            chosen = nil
            saveError = "Couldn’t save your answer. Try again."
            return
        }
        try? await Task.sleep(for: .milliseconds(180))
        await next()
    }
}

/// One of the two shots: the whole photo, fitted, a tap picks it.
private struct PairImage: View {
    let localId: String
    let chosen: String?
    let action: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(.quaternary)
                if let image {
                    Image(uiImage: image).resizable().scaledToFit().clipShape(.rect(cornerRadius: 14))
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if chosen == localId {
                    RoundedRectangle(cornerRadius: 14).strokeBorder(.pink, lineWidth: 4)
                    Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.white, .pink)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .task(id: localId) {
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [localId], options: nil).firstObject else { return }
            image = await PhotoImage.image(a, side: 700, contentMode: .aspectFit)
        }
    }
}
