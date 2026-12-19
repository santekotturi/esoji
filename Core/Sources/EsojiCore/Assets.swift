import Foundation

/// One photo or video as PhotoKit describes it: what fills an `assets` row (the Mac's Indexer.write, layer 1).
/// Apple's extras from Photos' database (labels, places, people, aesthetic, scores) aren't here: only a Mac with Full
/// Disk Access can read them, so on the phone they stay NULL.
public struct AssetRecord: Sendable, Equatable {
    public var uuid: String
    public var created: Double          // unix seconds; 0 when Photos has no date
    public var kind: Int                // 0 photo, 1 video
    public var isScreenshot: Bool
    public var favorite: Bool
    public var width: Int
    public var height: Int
    public var duration: Double
    public var lat: Double?
    public var lon: Double?
    public var burst: String?
    public var fileType: String?        // nil keeps what the row has

    public init(uuid: String, created: Double, kind: Int, isScreenshot: Bool, favorite: Bool, width: Int, height: Int,
                duration: Double, lat: Double? = nil, lon: Double? = nil, burst: String? = nil, fileType: String? = nil) {
        self.uuid = uuid; self.created = created; self.kind = kind; self.isScreenshot = isScreenshot
        self.favorite = favorite; self.width = width; self.height = height; self.duration = duration
        self.lat = lat; self.lon = lon; self.burst = burst; self.fileType = fileType
    }
}

/// Photo quality from Apple Vision (the Mac's PhotoQuality.Score): assets.vision_aesthetic and assets.utility.
public struct QualityScore: Sendable, Equatable {
    public var overall: Double
    public var utility: Bool
    public init(overall: Double, utility: Bool) { self.overall = overall; self.utility = utility }
}

extension IndexStore {
    public static let momentGap = 30.0 * 60     // consecutive photos with no gap longer than this share a moment

    public struct Reconciled: Sendable, Equatable {
        public var total = 0          // rows after the reconcile
        public var inserted = 0
        public var updated = 0        // rows whose PhotoKit fields or moment changed
        public var removed = 0        // rows of photos no longer in the library
        public var removedEmbeddings = 0
        public var keptEmbeddings = 0 // embeddings of missing photos kept (removal not allowed, or too many at once)
    }

    /// What a reconcile may do with photos the library no longer shows.
    public enum Missing: Sendable, Equatable {
        /// Leave every row (the library is only partly visible, e.g. limited Photos access).
        case keep
        /// Remove their asset rows and embeddings, unless more than `maxEmbeddings` embeddings would go at once, which
        /// looks like a library that is still loading or briefly unreadable rather than deleted photos: then rows and
        /// embeddings all stay, and the next reconcile decides again.
        case remove(maxEmbeddings: Int)
    }

    /// Brings `assets` in line with the whole library (`records`: every photo and video PhotoKit shows), as the Mac's
    /// Indexer.write does for PhotoKit's fields: moments recomputed over the timeline, `first_seen` set for photos new
    /// since the first read, only changed rows written, one transaction. Apple's extras (labels, places, people,
    /// aesthetic, scores) and esoji's own scores are never touched.
    @discardableResult
    public func reconcileAssets(_ records: [AssetRecord], missing: Missing, now: Double = Date().timeIntervalSince1970) throws -> Reconciled {
        struct Old: Equatable {
            var created: Double?, kind: Int?, shot: Int?, fav: Int?, w: Int?, h: Int?, dur: Double?, lat: Double?, lon: Double?
            var burst: String?, moment: Int?, fileType: String?
        }
        var old: [String: Old] = [:]
        old.reserveCapacity(records.count)
        try db.each("SELECT uuid, created, kind, is_screenshot, favorite, width, height, duration, lat, lon, burst, moment, file_type FROM assets") { c in
            guard let u = c.string(0) else { return }
            old[u] = Old(created: c.double(1), kind: c.int(2), shot: c.int(3), fav: c.int(4), w: c.int(5), h: c.int(6),
                         dur: c.double(7), lat: c.double(8), lon: c.double(9), burst: c.string(10), moment: c.int(11),
                         fileType: c.string(12))
        }
        // Time order (stable: PhotoKit's order breaks ties), as the Mac numbers moments.
        let order = records.indices.sorted { records[$0].created != records[$1].created ? records[$0].created < records[$1].created : $0 < $1 }
        var out = Reconciled()
        let initial = old.isEmpty
        var moment = -1, last = -Double.infinity
        var visible = Set<String>()
        visible.reserveCapacity(records.count)
        try db.transaction {
            let upsert = try db.statement("""
                INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, width, height, duration, lat, lon, burst, moment,
                                   updated, file_type, first_seen)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(uuid) DO UPDATE SET created=excluded.created, kind=excluded.kind, is_screenshot=excluded.is_screenshot,
                  favorite=excluded.favorite, width=excluded.width, height=excluded.height, duration=excluded.duration,
                  lat=excluded.lat, lon=excluded.lon, burst=excluded.burst, moment=excluded.moment, updated=excluded.updated,
                  file_type=COALESCE(excluded.file_type, assets.file_type)
                """)
            for i in order {
                let r = records[i]
                if r.created - last > Self.momentGap { moment += 1 }
                last = r.created
                guard visible.insert(r.uuid).inserted else { continue }   // the same photo twice: the first one
                let new = Old(created: r.created, kind: r.kind, shot: r.isScreenshot ? 1 : 0, fav: r.favorite ? 1 : 0,
                              w: r.width, h: r.height, dur: r.duration, lat: r.lat, lon: r.lon, burst: r.burst,
                              moment: moment, fileType: r.fileType ?? old[r.uuid]?.fileType)
                if let o = old[r.uuid] {
                    if o == new { continue }
                    out.updated += 1
                } else {
                    out.inserted += 1
                }
                try upsert.run([r.uuid, r.created, r.kind, r.isScreenshot, r.favorite, r.width, r.height, r.duration,
                                r.lat, r.lon, r.burst, moment, now, r.fileType, old[r.uuid] == nil && !initial ? now : nil] as [SQLBindable])
            }
            // Rows and embeddings of photos the library no longer shows (deleted or hidden since, including ones
            // embedded before their row existed, as after converting an older index).
            let goneRows = old.keys.filter { !visible.contains($0) }
            var goneEmbeddings: [String] = []
            try db.each("SELECT uuid FROM embeddings") { c in if let u = c.string(0), !visible.contains(u) { goneEmbeddings.append(u) } }
            guard case .remove(let maxEmbeddings) = missing, goneEmbeddings.count <= maxEmbeddings else {
                out.keptEmbeddings = goneEmbeddings.count
                return
            }
            let a = try db.statement("DELETE FROM assets WHERE uuid = ?")
            let e = try db.statement("DELETE FROM embeddings WHERE uuid = ?")
            // Their face fingerprints go with them, as the Mac's index.prune does (hidden photos' faces too).
            let f = try db.statement("DELETE FROM faces WHERE uuid = ?")
            let s = try db.statement("DELETE FROM faces_scanned WHERE uuid = ?")
            for u in goneRows { try a.run(u); try f.run(u); try s.run(u) }
            for u in goneEmbeddings { try e.run(u) }
            out.removed = goneRows.count
            out.removedEmbeddings = goneEmbeddings.count
        }
        out.total = db.scalarInt("SELECT COUNT(*) FROM assets")
        return out
    }

    /// Writes Vision's scores (the Mac's IndexStore.saveQuality), and the file type where one is known and the row
    /// has none. Photos that left the index meanwhile are simply not updated.
    public func saveQuality(_ rows: [(uuid: String, score: QualityScore?, fileType: String?)]) throws {
        guard !rows.isEmpty else { return }
        try db.transaction {
            let q = try db.statement("UPDATE assets SET vision_aesthetic = ?, utility = ? WHERE uuid = ?")
            let f = try db.statement("UPDATE assets SET file_type = ? WHERE uuid = ? AND file_type IS NULL")
            for r in rows {
                if let s = r.score { try q.run(s.overall, s.utility, r.uuid) }
                if let t = r.fileType { try f.run(t, r.uuid) }
            }
        }
    }

    /// Photos (not screenshots, not videos) without Vision's score yet, favorites first, then newest first: the
    /// quality backfill's order (the Mac's Indexer.scoreQuality).
    public func qualityBackfill() throws -> [String] {
        var out: [String] = []
        try db.each("SELECT uuid FROM assets WHERE kind = 0 AND is_screenshot = 0 AND vision_aesthetic IS NULL "
                    + "ORDER BY favorite DESC, created DESC") { c in if let u = c.string(0) { out.append(u) } }
        return out
    }
}
