import EsojiCore
import Foundation

/// The taste features on EsojiCore: Suggested Favorites, Find More Like These and saved sets, This or That, and
/// "Not this one". Everything here reads or writes the index only (feedback, sets, pairs: the Mac's tables and
/// contexts, so sync can carry them later). Ids in and out are PhotoKit localIdentifiers unless named uuids.
extension LibraryIndex {

    // MARK: Suggested Favorites

    /// Suggest.suggest under a lens (or your own words). Without Apple's scene labels on the phone, the Pets lens ranks
    /// by its descriptions instead of filtering on the labels. The Everything lens needs no model.
    func suggest(lens: String, prompt: String?, embedder: QueryEmbedder?) async throws -> [String] {
        let texts = Suggest.textsNeeded(lens: lens, prompt: prompt)
        var v = TextVectors()
        if !texts.isEmpty {
            guard let embedder else { throw TasteError.modelNotLoaded }
            v = try await TextVectors.fetch(texts, with: embedder, into: textCache)
            textCache = v.byText.count > 300 ? TextVectors() : v
        }
        // The phone's deck is swiped one photo at a time for as long as the person likes, so it gets the whole ranking:
        // every photo of every year, best first, with no two-a-moment cap and no top-half cut (the Mac's grid keeps
        // those). One of each near-identical group, and no look-alike of a favorite in its moment, still hold.
        let r = try Suggest.suggest(store, lens: lens, prompt: prompt, days: 36_500, perMoment: .max, keepFraction: 1,
                                    limit: .max, useLabels: Suggest.hasLabels(store), vectors: v)
        // Only the top of the ranking is offered: "12,000 to favorite" reads as no judgment at all. The bar is the best
        // 2.5% of what's left, never fewer than 40 (a small library still gets a deck) and never more than 300. As
        // photos are favorited or turned down the next ones move up, so finishing a deck deals a fresh one.
        return r.uuids.prefix(Self.offered(of: r.uuids.count)).map(localIdentifier)
    }

    /// How many of `ranked` suggestions to offer (see suggest).
    static func offered(of ranked: Int) -> Int {
        min(ranked, max(40, min(300, Int((Double(ranked) * 0.025).rounded()))))
    }

    /// Sets.suggestLike: recent photos ranked by how much each looks like a saved set or an album's photos.
    func suggestLike(setID: Int?, albumLocalIds: [String]) throws -> [String] {
        let lib = try library()
        let shots = try screenshotUUIDs()
        return try Sets.suggestLike(store, lib, positives: albumLocalIds.map(AssetReader.uuid), setID: setID)
            .filter { !shots.contains($0) }.map(localIdentifier)
    }

    /// "Not this one" (feedback context lens:<lens>, as the Mac): never suggested again, look-alikes pushed down.
    func reject(_ localIds: [String], context: String) throws {
        try Feedback.reject(store, localIds.map(AssetReader.uuid), context: context)
    }

    func undoReject(_ localIds: [String], context: String) throws {
        try Feedback.undoReject(store, localIds.map(AssetReader.uuid), context: context)
    }

    // MARK: Suggested Favorites' deck: passes

    /// The deck's "Not this one" the first time: not now, the photo goes to the back of the queue. A feedback row in a
    /// context of its own, which Suggest, This or That and the keeper never read (they read "hearts", "lens:…",
    /// "this-or-that", "set:…"), so it is not a rejection and the Mac's ranking is unchanged by it. Passing the same
    /// photo again records the real "Not this one" (reject, context lens:<lens>). Append-only, as the table is: Undo
    /// adds a +1 row, and a photo's passes are the net count.
    static let passContext = "suggested-pass"

    func recordPass(_ localId: String) throws {
        _ = try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, -1, ?)",
                             AssetReader.uuid(localId), Self.passContext, Date().timeIntervalSince1970)
    }

    func undoPass(_ localId: String) throws {
        _ = try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, ?)",
                             AssetReader.uuid(localId), Self.passContext, Date().timeIntervalSince1970)
    }

    /// How many times each of these photos was passed in the deck (only photos passed at least once are returned).
    func passCounts(_ localIds: [String]) throws -> [String: Int] {
        var byUUID: [String: Int] = [:]
        try store.db.each("SELECT uuid, -SUM(signal) FROM feedback WHERE context = ? GROUP BY uuid", [Self.passContext]) { c in
            if let u = c.string(0), let n = c.int(1), n > 0 { byUUID[u] = n }
        }
        guard !byUUID.isEmpty else { return [:] }
        var out: [String: Int] = [:]
        for id in localIds { if let n = byUUID[AssetReader.uuid(id)] { out[id] = n } }
        return out
    }

    /// Each photo's moment and how many photos could be suggested from it (photos, not screenshots, receipts or
    /// favorites: what Suggest chose among), for See This Moment.
    func momentSizes(_ localIds: [String]) throws -> [String: (moment: Int, size: Int)] {
        let wanted = Dictionary(localIds.map { (AssetReader.uuid($0), $0) }, uniquingKeysWith: { a, _ in a })
        var momentOf: [String: Int] = [:]
        try store.db.each("SELECT uuid, moment FROM assets WHERE moment IS NOT NULL AND favorite = 0 AND kind = 0") { c in
            if let u = c.string(0), let id = wanted[u], let m = c.int(1) { momentOf[id] = m }
        }
        let moments = Set(momentOf.values)
        var size: [Int: Int] = [:]
        try store.db.each("""
            SELECT moment, COUNT(*) FROM assets WHERE moment IS NOT NULL AND kind = 0 AND is_screenshot = 0
              AND COALESCE(utility, 0) = 0 AND favorite = 0 GROUP BY moment
            """) { c in
            if let m = c.int(0), moments.contains(m), let n = c.int(1) { size[m] = n }
        }
        return momentOf.mapValues { (moment: $0, size: size[$0] ?? 1) }
    }

    // MARK: Suggested Favorites' deck: a moment

    /// The Moment screen's "Skip This Moment": a "Not this one" per photo, in a lens context no lens is named after.
    /// Every reader of "Not this one" (Core's and the Python's Suggest, sets.suggest_like, digest hearts, the Mac's
    /// suggestedHearts) takes any "lens:%" context as never suggest again, and pushes look-alikes down only under the
    /// lens being ranked ("lens:<lens>"), which this never is: the skipped photos stop being suggested and nothing else
    /// ranks differently. Rows are per photo (moment numbers change when the index is rebuilt), and Undo writes the +1
    /// rows that cancel them (reject / undoReject).
    static let skippedMomentContext = "lens:skipped-moment"

    struct MomentPhotos: Sendable {
        /// localIdentifiers in the order they were taken: what Suggest chooses among (photos, not screenshots or
        /// receipts), and the moment's favorites.
        var ids: [String]
        /// Of those, the ones esoji already doesn't suggest ("Not this one" in a lens or in "hearts", by latest signal).
        var notSuggested: Set<String>
    }

    /// The moment a photo belongs to, nil when it has none.
    func momentPhotos(of localId: String) throws -> MomentPhotos? {
        var moment: Int?
        try store.db.each("SELECT moment FROM assets WHERE uuid = ?", [AssetReader.uuid(localId)]) { c in moment = c.int(0) }
        guard let moment else { return nil }
        var uuids: [String] = []
        try store.db.each("""
            SELECT uuid FROM assets WHERE moment = ? AND kind = 0
              AND (favorite = 1 OR (is_screenshot = 0 AND COALESCE(utility, 0) = 0)) ORDER BY created, uuid
            """, [moment]) { c in if let u = c.string(0) { uuids.append(u) } }
        var lenses: [String] = []
        try store.db.each("SELECT DISTINCT context FROM feedback WHERE context LIKE 'lens:%'") { c in
            if let s = c.string(0) { lenses.append(s) }
        }
        let never = try store.negatives(["hearts"] + lenses)
        return MomentPhotos(ids: uuids.map(localIdentifier), notSuggested: Set(uuids.filter(never.contains).map(localIdentifier)))
    }

    // MARK: Find More Like These

    struct Like: Sendable {
        var localIds: [String]
        var strong: Int
        var error: String?
    }

    /// Sets.moreLike, best first (positives and negatives are uuids, as sets keep them). The phone's search library holds screenshots too (searched by picture); they're left
    /// out of the results unless the set has one, as on the Mac, where screenshots aren't in the library at all.
    func moreLike(positives: [String], negatives: [String]) throws -> Like {
        let lib = try library()
        let r = Sets.moreLike(lib, positives: positives, negatives: negatives)
        return try like(r, positives: positives)
    }

    func moreLikeSaved(_ id: Int) throws -> (like: Like, positives: [String], negatives: [String]) {
        let (pos, neg) = try Sets.members(store, id)
        let r = Sets.moreLike(try library(), positives: pos, negatives: neg)
        return (try like(r, positives: pos), pos, neg)
    }

    private func like(_ r: Sets.Result, positives: [String]) throws -> Like {
        let shots = try screenshotUUIDs()
        guard !shots.isEmpty, !positives.contains(where: shots.contains) else {
            return Like(localIds: r.uuids.map(localIdentifier), strong: r.strong, error: r.error)
        }
        let strongShots = r.uuids.prefix(r.strong).filter(shots.contains).count
        return Like(localIds: r.uuids.filter { !shots.contains($0) }.map(localIdentifier), strong: r.strong - strongShots, error: r.error)
    }

    private func screenshotUUIDs() throws -> Set<String> {
        var out = Set<String>()
        try store.db.each("SELECT uuid FROM assets WHERE is_screenshot = 1") { c in if let u = c.string(0) { out.insert(u) } }
        return out
    }

    // MARK: Saved sets (index rows only: a set's photos are feedback rows "set:<id>"; nothing in Photos)

    func savedSets() throws -> [Sets.Saved] { try Sets.list(store) }

    /// A photo in a saved set, for its card in Collections (a read; nothing changes), as a localIdentifier.
    func setCover(_ id: Int) throws -> String? {
        try Sets.members(store, id).positive.last.map(localIdentifier)
    }

    func createSet(name: String, positives: [String], negatives: [String]) throws -> Int {
        try Sets.create(store, name: name, positives: positives, negatives: negatives)
    }

    func renameSet(_ id: Int, name: String) throws { try Sets.rename(store, id, name: name) }

    /// esoji's record of the set: its name and its feedback rows. Never a photo.
    func deleteSet(_ id: Int) throws { try Sets.delete(store, id) }

    func teachSet(_ id: Int, uuids: [String], good: Bool) throws {
        try Sets.teach(store, id, uuids: uuids, signal: good ? 1 : -1)
    }

    // MARK: This or That

    struct PairPick: Sendable, Equatable {
        var first: String, second: String          // localIdentifiers
        var remaining: Int
    }

    func nextPair() throws -> PairPick? {
        guard let p = try ThisOrThat.next(store) else { return nil }
        return PairPick(first: localIdentifier(p.first), second: localIdentifier(p.second), remaining: p.remaining)
    }

    /// Stores a pick; the next ranking pass counts it three times in the keeper direction. Returns the picks so far.
    func recordPair(winner: String, loser: String) throws -> Int {
        try ThisOrThat.record(store, winner: AssetReader.uuid(winner), loser: AssetReader.uuid(loser))
    }

    /// "Both are good": both photos become examples the keeper learns from (feedback "this-or-that", as the Mac), with
    /// no winner and no favorite. They're not offered here again.
    func approvePair(_ first: String, _ second: String) throws {
        guard try ThisOrThat.approve(store, [AssetReader.uuid(first), AssetReader.uuid(second)]) else {
            throw TasteError.notAPair
        }
    }

    /// "Neither is good": both turned down in context "hearts", as the Mac: never suggested again, and not offered
    /// here again.
    func rejectPair(_ first: String, _ second: String) throws {
        try Feedback.reject(store, [first, second].map(AssetReader.uuid), context: "hearts")
    }

    var pairCount: Int { ThisOrThat.count(store) }
}

enum TasteError: LocalizedError {
    case modelNotLoaded
    case notAPair
    var errorDescription: String? {
        switch self {
        case .modelNotLoaded: "The image model isn't loaded yet."
        case .notAPair: "Expected two different photos."
        }
    }
}
