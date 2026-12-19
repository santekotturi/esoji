import EsojiCore
import Photos
import SwiftUI

/// Hidden by esoji, from Remove a Person: each batch its Hide put in Photos' Hidden album (esoji's own record, the
/// index's hidden_batches), newest first, with Unhide (PhotoActions.unhide). While Photos keeps its Hidden album
/// locked, no app can reach hidden photos, so Unhide says to show them in Photos › Hidden instead.
struct HiddenByEsojiScreen: View {
    @Environment(AppModel.self) private var app
    @State private var batches: [HiddenBatches.Batch] = []
    @State private var loaded = false
    @State private var working: Int64?
    @State private var message: String?

    var body: some View {
        List {
            let hidden = batches.filter { $0.unhidden == nil && !$0.ids.isEmpty }
            if !hidden.isEmpty {
                Section {
                    ForEach(hidden) { b in row(b) }
                } footer: {
                    Text("These are in Hidden in Photos. Unhide brings a batch back to your library when Photos lets esoji reach its Hidden album; while that album is locked (Use Passcode in Photos' settings), show them again in Photos › Hidden.")
                }
            }
            let shown = batches.filter { $0.unhidden != nil }
            if !shown.isEmpty {
                Section("Shown Again") {
                    ForEach(shown) { b in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Date(timeIntervalSince1970: b.created).formatted(date: .abbreviated, time: .shortened))
                            Text("\(DeleteConfirmationDialog.things(photos: b.photos, videos: b.videos)) · back in your library")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44, alignment: .leading)
                    }
                }
            }
        }
        .navigationTitle("Hidden by esoji")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if loaded, batches.isEmpty {
                ContentUnavailableView("Nothing Hidden", systemImage: "eye",
                                       description: Text("Photos you hide from Remove a Person are listed here, so you can bring them back."))
            }
        }
        .overlay(alignment: .bottom) {
            if let message {
                Text(message).font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 16)
                    .task(id: message) { try? await Task.sleep(for: .seconds(4)); withAnimation { self.message = nil } }
            }
        }
        .task { await load() }
    }

    private func row(_ b: HiddenBatches.Batch) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Date(timeIntervalSince1970: b.created).formatted(date: .abbreviated, time: .shortened))
                Text(b.ids.count == b.photos + b.videos ? DeleteConfirmationDialog.things(photos: b.photos, videos: b.videos) + " hidden"
                     : "\(b.ids.count.formatted()) of \(DeleteConfirmationDialog.things(photos: b.photos, videos: b.videos)) still hidden")
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 8)
            if working == b.id {
                ProgressView()
            } else {
                Button("Unhide") { Task { await unhide(b) } }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .frame(minHeight: 44)
                    .disabled(working != nil)
                    .accessibilityHint("Brings these photos back to your library")
            }
        }
    }

    private func load() async {
        batches = (try? await app.index?.hiddenBatches()) ?? []
        loaded = true
    }

    /// The row's Unhide: this batch's photos come back from Photos' Hidden album.
    private func unhide(_ b: HiddenBatches.Batch) async {
        working = b.id
        defer { working = nil }
        do {
            let shown = try await PhotoActions.unhide(b.ids)
            try? await app.index?.recordShown(shown)
            message = shown.count == 1 ? "1 photo is back in your library" : "\(shown.count.formatted()) photos are back in your library"
        } catch {
            message = "Photos didn't show them again: \(error.localizedDescription)"
        }
        await load()
    }
}
