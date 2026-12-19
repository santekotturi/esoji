import Photos
import SwiftUI

/// What Search shows before a search, in the shape of Photos' Search tab: "Recents" as cards (each the search's top
/// result, with the words in quotes) with Clear, then a few searches to try as glass capsules. Tapping one runs it.
struct SearchHome: View {
    /// Runs a search (puts the words in the field and submits them).
    let run: (String) -> Void
    @State private var recents = RecentSearches.shared
    @State private var suggestions: [String] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if !recents.items.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Recents").font(.title2.bold())
                            Spacer()
                            Button("Clear") { withAnimation { recents.clear() } }
                                .buttonStyle(.glass)
                                .fontWeight(.semibold)
                                .foregroundStyle(.tint)
                        }
                        .padding(.horizontal, 20)
                        CardRow {
                            ForEach(recents.items) { r in
                                Button { run(r.query) } label: {
                                    CollectionCard(title: "“\(r.query)”", cover: r.cover.map { id in { Covers.photo(localId: id) } })
                                }
                                .contextMenu {
                                    Button(role: .destructive) { withAnimation { recents.remove(r) } } label: {
                                        Label("Remove from Recents", systemImage: "minus.circle")
                                    }
                                }
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(suggestions, id: \.self) { s in
                        Button { run(s) } label: {
                            Text(s).padding(.horizontal, 8).frame(minHeight: 36)
                        }
                        .buttonStyle(.glass)
                        .accessibilityHint("Searches for this")
                    }
                }
                .padding(.horizontal, 20)
            }
            // The full width, so the capsules start at the leading edge (a ScrollView centers narrower content).
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .buttonStyle(.plain)
        }
        .scrollDismissesKeyboard(.immediately)
        .task { suggestions = Self.suggestions() }
    }

    /// Searches that work on this iPhone today, from the photos it has: no people or place names (people come from
    /// Photos' names only on the Mac, and place search is opt-in). Each is only offered when it can return something.
    static func suggestions(now: Date = Date()) -> [String] {
        let cal = Calendar.current
        var out = ["Sunsets"]
        let yearStart = cal.date(from: cal.dateComponents([.year], from: now))!
        out.append(has(from: yearStart, to: now, video: false) ? "Best photos this year" : "Best photos last year")
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now))!
        let lastMonth = cal.date(byAdding: .month, value: -1, to: monthStart)!
        if has(from: lastMonth, to: monthStart, video: true) {
            out.append("Videos from last month")
        } else if has(from: yearStart, to: now, video: true) {
            out.append("Videos from this year")
        }
        return out
    }

    private static func has(from: Date, to: Date, video: Bool) -> Bool {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@ AND mediaType == %d", from as NSDate,
                                        to as NSDate, (video ? PHAssetMediaType.video : .image).rawValue)
        options.fetchLimit = 1
        return PHAsset.fetchAssets(with: options).count > 0
    }
}

/// The last searches, newest first, with their top result for the card: kept on this iPhone only (UserDefaults).
@MainActor @Observable
final class RecentSearches {
    static let shared = RecentSearches()

    struct Item: Codable, Identifiable, Equatable {
        var query: String
        /// The top result's localIdentifier.
        var cover: String?
        var id: String { query.lowercased() }
    }

    private(set) var items: [Item] = []
    private let key = "RecentSearches"

    private init() {
        if let data = UserDefaults.standard.data(forKey: key), let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved
        }
    }

    func add(_ query: String, cover: String?) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        let item = Item(query: q, cover: cover)
        guard items.first != item else { return }
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        items = Array(items.prefix(12))
        save()
    }

    func remove(_ item: Item) { items.removeAll { $0.id == item.id }; save() }

    func clear() { items = []; save() }

    private func save() {
        if let data = try? JSONEncoder().encode(items) { UserDefaults.standard.set(data, forKey: key) }
    }
}
