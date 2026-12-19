import Foundation
import SQLite3

/// Minimal read-only SQLite handle.
final class DB {
    private var h: OpaquePointer?
    init?(path: String) {
        guard sqlite3_open_v2(path, &h, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
    }
    deinit { sqlite3_close(h) }

    func rows(_ sql: String) -> [[String?]]? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        var out: [[String?]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            out.append((0..<sqlite3_column_count(st)).map { i in
                sqlite3_column_text(st, i).map { String(cString: $0) }
            })
        }
        return out
    }
    var lastError: String { String(cString: sqlite3_errmsg(h)) }
    func columnNames(_ sql: String) -> [String]? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        return (0..<sqlite3_column_count(st)).map { String(cString: sqlite3_column_name(st, $0)) }
    }
    func int(_ sql: String) -> Int? { rows(sql)?.first?.first.flatMap { $0 }.flatMap { Int($0) } }
    func tables() -> [String] { (rows("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name") ?? []).compactMap { $0[0] } }
    func columns(_ table: String) -> [String] { (rows("PRAGMA table_info(\(table))") ?? []).compactMap { $0[1] } }
}

/// Copies Photos' database to a temp folder and reads the copy. The original is never opened.
struct DatabaseProbe {
    let report: Report
    let libraryURL: URL

    func run(sampleUUIDs: [String]) {
        report.h2("Photos' own database (read-only copy)")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("library-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        guard let main = copy(["database/Photos.sqlite", "database/Photos.sqlite-wal", "database/Photos.sqlite-shm"], to: tmp),
              let db = DB(path: main.path) else {
            report.line("Could not copy `database/Photos.sqlite` from \(libraryURL.path). macOS blocks this unless the probe app has **Full Disk Access** (System Settings → Privacy & Security → Full Disk Access → add LibraryProbe.app), then run it again.")
            for item in ["People names readable from Photos' database", "Apple's scene labels readable from Photos' database", "PhotoKit ids match database rows"] {
                report.verify(item, .blocked, "needs Full Disk Access for LibraryProbe.app")
            }
            return
        }

        let tables = db.tables()
        let interesting = tables.filter { t in
            ["PERSON", "FACE", "SCENE", "LABEL", "KEYWORD", "MOMENT", "HIGHLIGHT", "COMPUTED", "ANALYSIS", "ATTRIBUTES"].contains { t.uppercased().contains($0) }
        }
        report.line("\(tables.count) tables. The ones that matter here:")
        report.line("")
        report.table(["Table", "Rows"], interesting.map { [$0, "\(db.int("SELECT COUNT(*) FROM \($0)") ?? -1)"] })

        people(db)
        scenes(db)
        idMatch(db, sampleUUIDs: sampleUUIDs)
        scoreColumns(db, tables: tables)
        searchIndex(tmp: tmp)
    }

    private func people(_ db: DB) {
        report.line("")
        report.line("**People**")
        report.line("")
        guard db.tables().contains("ZPERSON") else {
            report.line("No ZPERSON table.")
            report.verify("People names readable from Photos' database", .no, "ZPERSON table missing; use Library's own face clusters")
            return
        }
        let cols = db.columns("ZPERSON")
        let nameCol = cols.contains("ZFULLNAME") ? "ZFULLNAME" : (cols.contains("ZDISPLAYNAME") ? "ZDISPLAYNAME" : nil)
        guard let nameCol else {
            report.verify("People names readable from Photos' database", .no, "no name column on ZPERSON (\(cols.prefix(12).joined(separator: ", "))…)")
            return
        }
        let total = db.int("SELECT COUNT(*) FROM ZPERSON") ?? 0
        let named = db.int("SELECT COUNT(*) FROM ZPERSON WHERE \(nameCol) IS NOT NULL AND \(nameCol) != ''") ?? 0
        report.bullet("\(total) people records, \(named) with a name.")

        // Faces → people → assets. Column names move between macOS versions, so find them.
        let faceCols = db.columns("ZDETECTEDFACE")
        // Known names first (osxphotos uses these); never guess "first column starting with ZPERSON".
        let personFK = ["ZPERSONFORFACE", "ZPERSON"].first { faceCols.contains($0) }
        let assetFK = ["ZASSETFORFACE", "ZASSET"].first { faceCols.contains($0) }
        report.bullet("ZDETECTEDFACE columns with PERSON/ASSET: " + faceCols.filter { $0.contains("PERSON") || $0.contains("ASSET") }.joined(separator: ", "))
        var linked = false
        if let personFK, let assetFK {
            let sql = """
            SELECT p.\(nameCol), COUNT(DISTINCT f.\(assetFK)) n
            FROM ZDETECTEDFACE f JOIN ZPERSON p ON p.Z_PK = f.\(personFK)
            WHERE p.\(nameCol) IS NOT NULL AND p.\(nameCol) != ''
            GROUP BY p.Z_PK ORDER BY n DESC LIMIT 12
            """
            if let rows = db.rows(sql), !rows.isEmpty {
                linked = true
                report.bullet("Faces link to photos through ZDETECTEDFACE.\(personFK) and .\(assetFK). Most-photographed named people:")
                report.line("")
                report.table(["Name", "Photos"], rows.map { [$0[0] ?? "?", $0[1] ?? "?"] })
            }
        }
        let verdict: Report.Verdict = named > 0 && linked ? .yes : (named > 0 ? .partial : .no)
        report.verify("People names readable from Photos' database", verdict,
                      "\(named) named people" + (linked ? ", linked to photos via faces" : ", but could not link faces to photos"))
    }

    private func scenes(_ db: DB) {
        report.line("")
        report.line("**Scene labels**")
        report.line("")
        let t = db.tables()
        guard t.contains("ZSCENECLASSIFICATION") else {
            report.verify("Apple's scene labels readable from Photos' database", .no, "no ZSCENECLASSIFICATION table; use Apple Vision labels")
            return
        }
        let cols = db.columns("ZSCENECLASSIFICATION")
        let rows = db.int("SELECT COUNT(*) FROM ZSCENECLASSIFICATION") ?? 0
        let distinct = cols.contains("ZSCENEIDENTIFIER") ? (db.int("SELECT COUNT(DISTINCT ZSCENEIDENTIFIER) FROM ZSCENECLASSIFICATION") ?? 0) : 0
        report.bullet("ZSCENECLASSIFICATION: \(rows) rows, \(distinct) distinct scene ids. Columns: \(cols.joined(separator: ", ")).")
        report.bullet("Scene id names come from database/search/leo.sqlite (`lexicon`: identifier `scene/<id>` → word), see below.")
        let names = searchHasSceneNames()
        report.verify("Apple's scene labels readable from Photos' database", rows > 0 && names ? .yes : (rows > 0 ? .partial : .no),
                      rows > 0 && names ? "\(rows) labels; names, activities, places and POIs in leo.sqlite" : "\(rows) labels as numeric ids; no name table found")
    }

    private func idMatch(_ db: DB, sampleUUIDs: [String]) {
        guard !sampleUUIDs.isEmpty, db.columns("ZASSET").contains("ZUUID") else { return }
        let list = sampleUUIDs.map { "'\($0)'" }.joined(separator: ",")
        let found = db.int("SELECT COUNT(*) FROM ZASSET WHERE ZUUID IN (\(list))") ?? 0
        report.line("")
        report.bullet("PhotoKit ids → database: \(found) of \(sampleUUIDs.count) sample photos found by ZASSET.ZUUID.")
        report.verify("PhotoKit ids match database rows", found == sampleUUIDs.count ? .yes : (found > 0 ? .partial : .no),
                      "\(found)/\(sampleUUIDs.count) matched on ZUUID")
    }

    private func scoreColumns(_ db: DB, tables: [String]) {
        var found: [[String]] = []
        for t in tables where t.hasPrefix("Z") {
            let c = db.columns(t).filter { $0.uppercased().contains("SCORE") || $0.uppercased().contains("AESTHETIC") }
            if !c.isEmpty { found.append([t, c.prefix(8).joined(separator: ", ") + (c.count > 8 ? " … (\(c.count))" : "")]) }
        }
        report.line("")
        report.line("**Apple's quality scores stored per asset** (usable as taste-model features without recomputing):")
        report.line("")
        report.table(["Table", "Score columns"], found)
    }

    private func searchIndex(tmp: URL) {
        report.line("")
        report.line("**Search index** (where Photos keeps label names):")
        report.line("")
        let dir = libraryURL.appendingPathComponent("database/search")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        report.bullet("database/search: " + (files.isEmpty ? "empty or unreadable" : files.sorted().joined(separator: ", ")))
        for name in ["psi.sqlite", "leo.sqlite"] where files.contains(name) {
            guard let path = copy(["database/search/\(name)", "database/search/\(name)-wal", "database/search/\(name)-shm"], to: tmp.appendingPathComponent("search-\(name)")),
                  let db = DB(path: path.path) else { report.bullet("\(name): could not copy"); continue }
            report.line("")
            report.line("`\(name)`:")
            report.line("")
            var rows: [[String]] = []
            for t in db.tables() {
                let cols = db.columns(t)
                let n = db.int("SELECT COUNT(*) FROM \"\(t)\"") ?? -1
                // A few text values from the first text-looking column, to see if label words live here.
                var sample = ""
                if let c = cols.first(where: { ["string", "text", "lexeme", "label", "name", "word"].contains(where: $0.lowercased().contains) }) {
                    let vals = (db.rows("SELECT DISTINCT \"\(c)\" FROM \"\(t)\" WHERE typeof(\"\(c)\")='text' LIMIT 12") ?? []).compactMap { $0[0] }
                    sample = "\(c): " + vals.map { String($0.prefix(30)) }.joined(separator: ", ")
                }
                rows.append([t, "\(n)", cols.prefix(10).joined(separator: ", "), sample.replacingOccurrences(of: "|", with: "/")])
            }
            report.table(["Table", "Rows", "Columns", "Sample text"], rows)
            if db.tables().contains("lexicon") {
                let cats = db.rows("SELECT category, type, COUNT(*), (SELECT group_concat(c, ', ') FROM (SELECT content c FROM lexicon l2 WHERE l2.category = l.category AND l2.type = l.type ORDER BY score DESC LIMIT 10)) FROM lexicon l GROUP BY category, type ORDER BY COUNT(*) DESC LIMIT 40") ?? []
                report.line("")
                report.line("`lexicon` by category and type (top words by score):")
                report.line("")
                report.table(["Category", "Type", "Rows", "Examples"], cats.map { r in r.map { ($0 ?? "").replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "\n", with: " ") } })
                let hike = db.rows("SELECT category, type, content, identifier FROM lexicon WHERE content IN ('Hiking','hiking','Mountain','Dog','Beach','Running','Trail') LIMIT 20") ?? []
                report.line("")
                report.line("Lookups for hiking / mountain / dog / beach / running / trail:")
                report.line("")
                report.table(["Category", "Type", "Content", "Identifier"], hike.map { $0.map { $0 ?? "" } })
                let items = db.rows("SELECT identifier, type, substr(hex(lexeme_ids),1,40), typeof(lexeme_ids), length(lexeme_ids) FROM items LIMIT 3") ?? []
                report.line("")
                report.line("`items` sample (identifier should be the asset UUID):")
                report.line("")
                report.table(["identifier", "type", "lexeme_ids hex", "typeof", "bytes"], items.map { $0.map { $0 ?? "" } })
            }
        }
    }

    private func searchHasSceneNames() -> Bool {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("leo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let p = copy(["database/search/leo.sqlite", "database/search/leo.sqlite-wal", "database/search/leo.sqlite-shm"], to: tmp),
              let db = DB(path: p.path) else { return false }
        return (db.int("SELECT COUNT(*) FROM lexicon WHERE identifier LIKE 'scene/%'") ?? 0) > 0
    }

    /// Copies the listed files (first one required) into `dir`. Returns the first copy's URL.
    private func copy(_ rel: [String], to dir: URL) -> URL? {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var first: URL?
        for (i, r) in rel.enumerated() {
            let src = libraryURL.appendingPathComponent(r)
            let dst = dir.appendingPathComponent(src.lastPathComponent)
            do { try FileManager.default.copyItem(at: src, to: dst); if i == 0 { first = dst } }
            catch { if i == 0 { return nil } }
        }
        return first
    }
}
