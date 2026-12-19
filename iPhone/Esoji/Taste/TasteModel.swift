import EsojiCore
import Foundation
import Observation
import Photos

/// What the taste features share: the saved sets (Collections' Sets section), what Suggested Favorites is based on,
/// and This or That. Sets, feedback and picks live in the index (the Mac's tables); nothing here changes Photos.
@MainActor @Observable
final class TasteModel {
    static let shared = TasteModel()

    private(set) var saved: [Sets.Saved] = []
    /// This or That is open (a sheet over whatever is on screen, as on the Mac).
    var playing = false

    /// Suggested Favorites' "Based on": "hearts" (your favorites, the default), "set:<id>" or "album:<localIdentifier>".
    var basedOn = UserDefaults.standard.string(forKey: "SuggestBasedOn") ?? "hearts" {
        didSet { UserDefaults.standard.set(basedOn, forKey: "SuggestBasedOn") }
    }

    /// Dialogs, shared by the sidebar and the set screen: Rename… and Delete… a saved set.
    var renaming: Sets.Saved?
    var deleting: Sets.Saved?
    var nameDraft = ""
    var errorMessage: String?

    private var index: LibraryIndex? { AppModel.shared.index }

    func refreshSets() async {
        guard let index else { saved = []; return }
        do { saved = try await index.savedSets() } catch { saved = [] }
        // A set or album that's gone: back to your favorites.
        if basedOn.hasPrefix("set:"), !saved.contains(where: { "set:\($0.id)" == basedOn }) { basedOn = "hearts" }
    }

    func createSet(name: String, positives: [String], negatives: [String]) async -> Int? {
        guard let index else { return nil }
        do {
            let id = try await index.createSet(name: name, positives: positives, negatives: negatives)
            await refreshSets()
            return id
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func rename(_ s: Sets.Saved, to name: String) async {
        guard let index else { return }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != s.name else { return }
        do { try await index.renameSet(s.id, name: n) } catch { errorMessage = error.localizedDescription }
        await refreshSets()
    }

    /// Deletes esoji's record of the set (its name and what it learned). Photos aren't touched.
    func delete(_ s: Sets.Saved) async {
        guard let index else { return }
        do { try await index.deleteSet(s.id) } catch { errorMessage = error.localizedDescription }
        if basedOn == "set:\(s.id)" { basedOn = "hearts" }
        LibraryModel.shared.close(.set(s.id))
        await refreshSets()
    }

    // MARK: Based on

    /// What Suggested Favorites is ranked by, in words: nil for your favorites (or a set or album that's gone).
    var basedOnTitle: String? {
        if basedOn.hasPrefix("set:"), let id = Int(basedOn.dropFirst(4)) {
            return saved.first { $0.id == id }.map { "“\($0.name)”" }
        }
        if basedOn.hasPrefix("album:") {
            let id = String(basedOn.dropFirst(6))
            return LibraryModel.shared.albums.first { $0.id == id }.map { "“\($0.title)”" }
        }
        return nil
    }

    /// The effective basis: "hearts" when the chosen set or album is gone.
    var basis: String { basedOnTitle == nil ? "hearts" : basedOn }
}
