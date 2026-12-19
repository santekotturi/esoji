import SwiftUI

enum AlbumChoice {
    case existing(AlbumInfo)
    case new(String)
}

/// Add to Album: one of the person's own albums, or a new one.
struct AlbumPicker: View {
    let count: Int
    let onPick: (AlbumChoice) -> Void
    @Environment(LibraryModel.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var newTitle = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { naming = true } label: { Label("New Album…", systemImage: "plus.rectangle.on.rectangle") }
                }
                let albums = library.albums.filter(\.canAdd)
                if !albums.isEmpty {
                    Section("My Albums") {
                        ForEach(albums) { album in
                            Button {
                                dismiss()
                                onPick(.existing(album))
                            } label: {
                                HStack {
                                    Label(album.title, systemImage: "rectangle.stack").foregroundStyle(.primary)
                                    Spacer()
                                    Text(album.count.formatted()).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(count == 1 ? "Add 1 Item to Album" : "Add \(count.formatted()) Items to Album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("New Album", isPresented: $naming) {
                TextField("Title", text: $newTitle)
                Button("Cancel", role: .cancel) { newTitle = "" }
                Button("Save") {
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { return }
                    dismiss()
                    onPick(.new(title))
                }
            } message: {
                Text("Enter a name for this album.")
            }
        }
        .presentationDetents([.medium, .large])
    }
}
