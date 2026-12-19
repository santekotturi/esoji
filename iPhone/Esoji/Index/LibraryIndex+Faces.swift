import EsojiCore
import Foundation

/// Remove a Person's index side: the face scan's to-do and its rows (Core's Faces, the Mac's tables), the people
/// esoji tells apart (Core's grouping for the faces' fingerprint, with what the person taught it: Core's PeopleLabels,
/// cached until either changes), someone's photos for review, and the record of what was hidden (Core's
/// HiddenBatches). Index rows only: nothing here reads or changes Photos.
extension LibraryIndex {
    /// Photos still to look at, newest first, as localIdentifiers.
    func faceTodo() throws -> [String] { try Faces.todo(store).map(localIdentifier) }

    /// The fingerprint the scan makes now; another one in the table clears the faces (and so the to-do is every photo).
    func useFaceModel(_ tag: String) throws {
        guard store.meta(Faces.modelKey) != tag else { return }
        try Faces.useModel(store, tag)
        faceCache = nil
    }

    /// What the scan found for a batch. `tag` names the fingerprint; a new one clears faces made with another first.
    func saveFaces(_ rows: [(localId: String, faces: [Faces.Found])], tag: String?) throws {
        if let tag { try Faces.useModel(store, tag) }
        try Faces.write(store, rows.map { (AssetReader.uuid($0.localId), $0.faces) })
    }

    func faceProgress() -> (checked: Int, total: Int, withFaces: Int) { Faces.progress(store) }

    struct PersonCard: Sendable, Identifiable, Hashable {
        let id: String
        let count: Int
        /// The avatar: a photo (localIdentifier) and the face's box in it (0..1, top-left origin).
        let cover: String
        let box: [Double]
        /// "This Is Me": the owner, left out of the list unless they ask.
        let me: Bool
        /// "Hide from This List": out of the list (no photo is hidden).
        let hidden: Bool
        /// The person changed this circle (any of the three), so it can be forgotten.
        let taught: Bool
    }

    /// Everyone esoji tells apart, most photographed first. Grouping runs again only when the faces or the labels
    /// changed.
    func people() throws -> [PersonCard] {
        let g = try groups()
        return g.people.map { p in
            let l = p.labels.first.flatMap { g.labels[$0] }
            return PersonCard(id: p.id, count: p.photos.count, cover: localIdentifier(p.cover), box: p.coverBox,
                              me: l?.me == true, hidden: l?.hidden == true, taught: !p.labels.isEmpty)
        }
    }

    /// Someone's photos, as localIdentifiers, in the review's three sections; nil when the group is gone.
    func review(_ personID: String) throws -> (alone: [String], withOthers: [String], maybe: [String])? {
        let g = try groups()
        guard let p = g.people.first(where: { $0.id == personID }) else { return nil }
        let r = Faces.review(g.faces, p)
        return (r.alone.map(localIdentifier), r.withOthers.map(localIdentifier), r.maybe.map(localIdentifier))
    }

    // MARK: What the person teaches (labels on faces; never Photos)

    /// "Same Person": these circles are one person from now on, through rescans and regrouping. Returns the labels
    /// as they were, for Undo.
    func samePerson(_ ids: [String]) throws -> PeopleLabels.Saved? {
        let g = try groups()
        let circles = ids.compactMap { id in g.people.first { $0.id == id } }.map { $0.faces.map { Faces.key(g.faces, $0) } }
        guard circles.count >= 2 else { return nil }
        let before = try PeopleLabels.save(store)
        try PeopleLabels.merge(store, circles)
        faceCache = nil
        return before
    }

    /// Undo of Same Person: the labels as they were.
    func restoreLabels(_ saved: PeopleLabels.Saved) throws {
        try PeopleLabels.restore(store, saved)
        faceCache = nil
    }

    /// "This Is Me" / "This Isn't Me".
    func setMe(_ id: String, _ on: Bool) throws {
        let g = try groups()
        guard let p = g.people.first(where: { $0.id == id }) else { return }
        try PeopleLabels.setMe(store, p.faces.map { Faces.key(g.faces, $0) }, on)
        faceCache = nil
    }

    /// "Hide from This List" / "Show in List": the circle only, in esoji's list.
    func hideFromList(_ id: String, _ on: Bool) throws {
        let g = try groups()
        guard let p = g.people.first(where: { $0.id == id }) else { return }
        try PeopleLabels.setHidden(store, p.faces.map { Faces.key(g.faces, $0) }, on)
        faceCache = nil
    }

    /// "Forget My Changes to This Circle": its faces regroup by the numbers alone.
    func forgetLabels(_ id: String) throws {
        let g = try groups()
        guard let p = g.people.first(where: { $0.id == id }) else { return }
        try PeopleLabels.forget(store, p.faces.map { Faces.key(g.faces, $0) })
        faceCache = nil
    }

    private func groups() throws -> FaceGroups {
        let key = Faces.generation(store)
        if let c = faceCache, c.key == key { return c }
        let F = try Faces.load(store)
        var info: [String: Faces.PhotoInfo] = [:]
        try store.db.each("SELECT uuid, created, moment FROM assets WHERE kind = 0") { c in
            if let u = c.string(0) { info[u] = Faces.PhotoInfo(created: c.double(1) ?? 0, moment: c.int(2)) }
        }
        let grouping = Faces.grouping(for: store.meta(Faces.modelKey))
        let people = Faces.people(F, info: info, grouping: grouping, labels: try PeopleLabels.faces(store))
        let g = FaceGroups(key: key, faces: F, people: people, labels: try PeopleLabels.all(store))
        faceCache = g
        return g
    }

    // MARK: Hidden by esoji

    func recordHidden(_ localIds: [String], photos: Int, videos: Int) throws {
        try HiddenBatches.record(store, ids: localIds, photos: photos, videos: videos)
    }

    func recordShown(_ localIds: Set<String>) throws { try HiddenBatches.shown(store, localIds) }

    func hiddenBatches() throws -> [HiddenBatches.Batch] { try HiddenBatches.all(store) }
}

/// The grouped faces for one state of the faces table and the person's labels.
struct FaceGroups: Sendable {
    let key: String
    let faces: Faces.Index
    let people: [Faces.Person]
    let labels: [Int: PeopleLabels.Label]
}
