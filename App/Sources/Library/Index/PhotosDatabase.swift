import UniformTypeIdentifiers
import Foundation

/// Reads Apple's extras from a temporary copy of Photos' database: per-photo scores, People names,
/// and the scene/activity/place words from the search index. The originals are never opened.
/// Undocumented and may change between macOS versions; every part is optional.
struct PhotosDatabase {
    struct Extras {
        var scores: [String: [String: Double]] = [:]   // uuid -> score name -> value
        var aesthetic: [String: Double] = [:]
        var people: [String: [String]] = [:]           // uuid -> named people
        var labels: [String: [String]] = [:]           // uuid -> scene, activity, meaning words
        var places: [String: [String]] = [:]           // uuid -> place names
        var fileType: [String: String] = [:]            // uuid -> "raw" or the original's type (public.jpeg, public.heic, ...)
        var notes: [String] = []
    }

    /// noAccess: macOS refused (no Full Disk Access, or it was turned off). unreadable: anything else (no library at
    /// the usual place, a copy failed); stored data is kept then, since nothing says the person withdrew permission.
    enum Failure: Error { case noAccess, unreadable }
    /// Temporary copies live in a folder with this prefix; LocalData.sweepTemporary removes any a crash left behind.
    static let tempPrefix = "esoji-db-"

    let library: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Pictures/Photos Library.photoslibrary")

    /// Columns Photos raises when you heart a photo; they would leak the answer into the taste model.
    static let leaky: Set<String> = ["ZCURATIONSCORE", "ZHIGHLIGHTVISIBILITYSCORE", "ZPROMOTIONSCORE"]

    func read() throws -> Extras {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(Self.tempPrefix)\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = library.appendingPathComponent("database/Photos.sqlite")
        guard let main = copy("database/Photos.sqlite", to: tmp) else {
            throw Self.refused(src) ? Failure.noAccess : Failure.unreadable
        }
        let db = try SQLite(path: main.path, readOnly: true)
        var x = Extras()
        readScores(db, into: &x)
        readPeople(db, into: &x)
        readFileTypes(db, into: &x)
        if let leo = copy("database/search/leo.sqlite", to: tmp.appendingPathComponent("search")),
           let s = try? SQLite(path: leo.path, readOnly: true) {
            readLabels(s, into: &x)
        } else {
            x.notes.append("search index (leo.sqlite) not readable: no Apple scene or place words")
        }
        return x
    }

    /// macOS privacy protection refuses with EPERM ("Operation not permitted"); plain permissions with EACCES.
    private static func refused(_ url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 { close(fd); return false }
        return errno == EPERM || errno == EACCES
    }

    private func copy(_ rel: String, to dir: URL) -> URL? {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let src = library.appendingPathComponent(rel)
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        guard (try? FileManager.default.copyItem(at: src, to: dst)) != nil else { return nil }
        for ext in ["-wal", "-shm"] {
            try? FileManager.default.copyItem(at: URL(fileURLWithPath: src.path + ext), to: URL(fileURLWithPath: dst.path + ext))
        }
        return dst
    }

    /// The original file's type, so a RAW and a JPEG of the same shot are never treated as duplicates.
    private func readFileTypes(_ db: SQLite, into x: inout Extras) {
        for r in (try? db.query("SELECT ZUUID AS uuid, ZUNIFORMTYPEIDENTIFIER AS uti FROM ZASSET WHERE ZTRASHEDSTATE = 0")) ?? [] {
            guard let u = r.string("uuid"), let t = r.string("uti") else { continue }
            x.fileType[u] = UTType(t)?.conforms(to: .rawImage) == true ? "raw" : t
        }
    }

    private func readScores(_ db: SQLite, into x: inout Extras) {
        let tables = [("ZASSET", "asset"), ("ZCOMPUTEDASSETATTRIBUTES", "computed"), ("ZMEDIAANALYSISASSETATTRIBUTES", "media")]
        var select = ["a.ZUUID AS uuid"], joins: [String] = [], names: [String] = []
        for (i, (t, prefix)) in tables.enumerated() {
            let cols = db.columns(t).filter { c in
                let u = c.uppercased()
                return (u.contains("SCORE") || u.contains("AESTHETIC")) && !u.contains("STICKER") && !Self.leaky.contains(u)
            }
            guard !cols.isEmpty else { continue }
            let alias = t == "ZASSET" ? "a" : "t\(i)"
            if t != "ZASSET" {
                guard db.columns(t).contains("ZASSET") else { continue }
                joins.append("LEFT JOIN \(t) \(alias) ON \(alias).ZASSET = a.Z_PK")
            }
            for c in cols {
                let n = "\(prefix)_\(c.dropFirst().lowercased())"
                select.append("\(alias).\(c) AS \"\(n)\""); names.append(n)
            }
        }
        let sql = "SELECT \(select.joined(separator: ", ")) FROM ZASSET a \(joins.joined(separator: " ")) WHERE a.ZTRASHEDSTATE = 0"
        guard let rows = try? db.query(sql) else { x.notes.append("scores query failed: \(db.errorMessage)"); return }
        for r in rows {
            guard let u = r.string("uuid") else { continue }
            var s: [String: Double] = [:]
            for n in names { if let v = r.double(n) { s[n] = v } }
            x.scores[u] = s
            if let a = s["asset_overallaestheticscore"] { x.aesthetic[u] = a }
        }
    }

    private func readPeople(_ db: SQLite, into x: inout Extras) {
        let face = db.columns("ZDETECTEDFACE"), person = db.columns("ZPERSON")
        guard face.contains("ZASSETFORFACE"), face.contains("ZPERSONFORFACE"), person.contains("ZFULLNAME") else {
            x.notes.append("People: face/person columns not found on this macOS"); return
        }
        let sql = """
        SELECT DISTINCT a.ZUUID AS uuid, p.ZFULLNAME AS name FROM ZDETECTEDFACE f
        JOIN ZPERSON p ON p.Z_PK = f.ZPERSONFORFACE JOIN ZASSET a ON a.Z_PK = f.ZASSETFORFACE
        WHERE p.ZFULLNAME IS NOT NULL AND p.ZFULLNAME != ''
        """
        for r in (try? db.query(sql)) ?? [] {
            if let u = r.string("uuid"), let n = r.string("name") { x.people[u, default: []].append(n) }
        }
    }

    /// leo.sqlite: items(identifier = asset uuid, lexeme_ids = little-endian UInt32 array) → lexicon(lexeme_id, category, content).
    private func readLabels(_ db: SQLite, into x: inout Extras) {
        guard db.tables().contains("lexicon"), db.tables().contains("items") else { x.notes.append("search index layout changed"); return }
        var words: [Int: (String, Int?)] = [:]  // lexeme id -> (word, place rank or nil for labels)
        for r in (try? db.query("SELECT lexeme_id, category, content FROM lexicon WHERE type = 1 AND content IS NOT NULL AND content != ''")) ?? [] {
            guard let id = r.int("lexeme_id"), let cat = r.int("category"), let w = r.string("content") else { continue }
            if Self.labelCategories.contains(cat) { words[id] = (w, nil) }
            else if let rank = Self.placeOrder.firstIndex(of: cat) { words[id] = (w, rank) }
        }
        for r in (try? db.query("SELECT identifier, lexeme_ids FROM items WHERE type = 1")) ?? [] {
            guard let u = r.string("identifier"), let blob = r.data("lexeme_ids") else { continue }
            var labels: [String] = [], places: [(String, Int)] = []
            blob.withUnsafeBytes { raw in
                let n = raw.count / 4
                for i in 0..<n {
                    let id = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)))
                    if let (w, rank) = words[id] {
                        if let rank { if !places.contains(where: { $0.0 == w }) { places.append((w, rank)) } }
                        else if !labels.contains(w) { labels.append(w) }
                    }
                }
            }
            let ordered = places.sorted { $0.1 < $1.1 }.map(\.0)
            if !labels.isEmpty { x.labels[u] = labels }
            if !ordered.isEmpty { x.places[u] = ordered }
        }
    }

    /// Scene (4000), species (4010), landmark (4020), sound (4050), human action (4060), meaning (4090),
    /// business type (2230), "my pet" (3010).
    /// Place categories, most specific first: point of interest, park, business, water, street,
    /// neighbourhood, district, city, county, state. Broad regions ("Americas") are dropped.
    static let placeOrder: [Int] = [2060, 2130, 2220, 2210, 2050, 2070, 2100, 2090, 2110, 2140]

    static let labelCategories: Set<Int> = [4000, 4010, 4020, 4050, 4060, 4090, 2230, 3010]
}
