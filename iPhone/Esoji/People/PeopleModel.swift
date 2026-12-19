import EsojiCore
import Observation
import Photos

/// Remove a Person: the people esoji tells apart from the faces it found on this iPhone (Core's grouping, no names),
/// and one person's photos for review. Reads the index and Photos; hiding and deleting are the review screen's
/// buttons (Views/People/PersonReviewScreen.swift), each after its confirmation. What the person teaches the list
/// ("Same Person", "This Is Me", "Hide from This List") is stored as labels on faces in the index (Core's
/// PeopleLabels): it regroups the circles and nothing else; it never reaches Photos, a hide or a delete. Ticks live in
/// the review's grids for as long as the screen is open, so no saved group or tick can become a hide or a delete.
@MainActor @Observable
final class PeopleModel {
    static let shared = PeopleModel()

    /// Everyone, most photographed first (the owner and hidden circles too: the sections below split them).
    private(set) var people: [LibraryIndex.PersonCard] = []
    private(set) var loaded = false
    private(set) var loading = false
    private var loadedKey: String?

    /// The faces or the library changed since the last grouping.
    private var key: String { "\(AppModel.shared.counts.facesFound)|\(AppModel.shared.indexGeneration)" }

    func refreshIfNeeded() {
        guard AppModel.shared.index != nil, !loading, loadedKey != key else { return }
        Task { await load() }
    }

    func load() async {
        guard let index = AppModel.shared.index, !loading else { return }
        loading = true
        defer { loading = false }
        let k = key
        people = (try? await index.people()) ?? []
        loaded = true
        loadedKey = k
    }

    // MARK: The list's sections

    /// The owner's circle ("This Is Me"): nobody opens Remove a Person to remove themselves.
    var me: LibraryIndex.PersonCard? { people.first { $0.me } }
    /// Circles the person hid from the list.
    var hidden: [LibraryIndex.PersonCard] { people.filter { $0.hidden && !$0.me } }
    private var others: [LibraryIndex.PersonCard] { people.filter { !$0.hidden && !$0.me } }
    /// Groups of `Faces.listedMinimum` photos or more, shown first; the rest behind "Show 12 smaller groups".
    var minimum: Int { Faces.listedMinimum(others.map(\.count)) }
    var listed: [LibraryIndex.PersonCard] { others.filter { $0.count >= minimum } }
    var smaller: [LibraryIndex.PersonCard] { others.filter { $0.count < minimum } }

    // MARK: What the person teaches (index rows: never a photo)

    /// The labels before the last Same Person, for its Undo.
    private(set) var undoSame: PeopleLabels.Saved?

    func samePerson(_ ids: Set<String>) async {
        guard let index = AppModel.shared.index, ids.count >= 2 else { return }
        // In the list's order, so the merged circle keeps the biggest one's place.
        undoSame = (try? await index.samePerson(people.map(\.id).filter(ids.contains))) ?? nil
        await reload()
    }

    func undoSamePerson() async {
        guard let index = AppModel.shared.index, let saved = undoSame else { return }
        undoSame = nil
        try? await index.restoreLabels(saved)
        await reload()
    }

    func setMe(_ id: String, _ on: Bool) async {
        guard let index = AppModel.shared.index else { return }
        try? await index.setMe(id, on)
        await reload()
    }

    func hideFromList(_ id: String, _ on: Bool) async {
        guard let index = AppModel.shared.index else { return }
        try? await index.hideFromList(id, on)
        await reload()
    }

    func forget(_ id: String) async {
        guard let index = AppModel.shared.index else { return }
        try? await index.forgetLabels(id)
        await reload()
    }

    /// The list again after a change, once a grouping already running has finished.
    private func reload() async {
        while loading { try? await Task.sleep(for: .milliseconds(50)) }
        await load()
    }

    /// The scan's state in words: "Looked for faces in 12,300 of 38,000 photos". nil before the index has counts.
    static func scanLine(_ c: LibraryIndex.Counts) -> String? {
        guard c.facesTotal > 0 else { return nil }
        if c.facesTodo == 0 { return "Looked for faces in all \(c.facesTotal.formatted()) photos" }
        return "Looked for faces in \(c.facesChecked.formatted()) of \(c.facesTotal.formatted()) photos"
    }
}

/// One person's review: three grids (just them, with others, may also be them), each in select mode so a tap ticks or
/// unticks and a drag ticks many; the ticks are each grid's selection. Just them starts ticked; with others and may
/// also be them start unticked (the Mac starts group photos unticked, in case you want to keep shared moments).
@MainActor @Observable
final class PersonReview {
    struct Section: Identifiable {
        let id: Int
        let title: String
        let hint: String
        let model: GalleryModel
    }

    let personID: String
    private(set) var sections: [Section] = []
    private(set) var loaded = false
    private(set) var gone = false

    init(personID: String) { self.personID = personID }

    func load() async {
        guard let index = AppModel.shared.index, !loaded else { return }
        guard let r = try? await index.review(personID) else { gone = true; loaded = true; return }
        func grid(_ ids: [String], ticked: Bool) -> GalleryModel {
            let m = GalleryModel(source: .results, items: PhotoSource.assets(ids))
            m.selecting = true
            if ticked { m.selected = Set(ids) }
            return m
        }
        sections = [
            Section(id: 0, title: "Just Them", hint: "Photos with no one else in them. Tap any that aren't them to untick it.",
                    model: grid(r.alone, ticked: true)),
            Section(id: 1, title: "With Others", hint: "Group photos start unticked, in case you want to keep shared moments. Tick the ones to remove.",
                    model: grid(r.withOthers, ticked: false)),
            Section(id: 2, title: "Maybe", hint: "May also be them: esoji wasn't sure, but their faces look like this person's, best match first. They start unticked; tick the ones that are them.",
                    model: grid(r.maybe, ticked: false)),
        ]
        loaded = true
    }

    /// Every ticked photo, in the sections' order.
    var ticked: [String] {
        var seen = Set<String>(), out: [String] = []
        for s in sections {
            for i in 0..<s.model.list.count {
                let id = s.model.list[i].localIdentifier
                if s.model.selected.contains(id), seen.insert(id).inserted { out.append(id) }
            }
        }
        return out
    }

    /// (photos, videos) among the ticked.
    var tickedCounts: (photos: Int, videos: Int) {
        var p = 0, v = 0
        for s in sections {
            for i in 0..<s.model.list.count {
                let a = s.model.list[i]
                guard s.model.selected.contains(a.localIdentifier) else { continue }
                if a.mediaType == .video { v += 1 } else { p += 1 }
            }
        }
        return (p, v)
    }

    var total: Int { sections.reduce(0) { $0 + $1.model.list.count } }

    /// What the grids held before a hide, so Undo can put them back as they were.
    struct Snapshot { let ids: [[String]]; let selected: [Set<String>] }

    /// After a hide: the hidden photos leave the grids (Photos still lists them, as hidden).
    func take(_ ids: Set<String>) -> Snapshot {
        let snap = Snapshot(ids: sections.map { s in (0..<s.model.list.count).map { s.model.list[$0].localIdentifier } },
                            selected: sections.map(\.model.selected))
        for s in sections { s.model.remove(ids) }
        return snap
    }

    /// After Undo: the grids as they were, ticks too (fetched again: the photos are back in the library).
    func restore(_ snap: Snapshot) {
        for (s, (ids, sel)) in zip(sections, zip(snap.ids, snap.selected)) {
            s.model.setItems(PhotoSource.assets(ids))
            s.model.selected = sel
        }
    }
}
