import Foundation

/// Writes one CSV row per visible asset with Apple's own per-asset scores, for the taste model.
/// Reads a temporary copy of Photos' database. Hidden and trashed assets are filtered out in SQL and never exported.
struct ScoreExport {
    let libraryURL: URL
    let outURL: URL

    /// Tables keyed to ZASSET whose score columns we export, with the column prefix used in the CSV.
    static let scoreTables = [
        ("ZASSET", "asset"),
        ("ZCOMPUTEDASSETATTRIBUTES", "computed"),
        ("ZMEDIAANALYSISASSETATTRIBUTES", "media"),
        ("ZADDITIONALASSETATTRIBUTES", "additional"),
    ]

    /// Only assets PhotoKit returns (Hidden excluded) are written. PhotoKit is the source of truth for what you can see.
    func run(visible: Set<String>) throws -> (written: Int, dropped: Int) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("library-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        for f in ["Photos.sqlite", "Photos.sqlite-wal", "Photos.sqlite-shm"] {
            let src = libraryURL.appendingPathComponent("database/\(f)")
            if FileManager.default.fileExists(atPath: src.path) {
                try FileManager.default.copyItem(at: src, to: tmp.appendingPathComponent(f))
            }
        }
        guard let db = DB(path: tmp.appendingPathComponent("Photos.sqlite").path) else {
            throw NSError(domain: "export", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open database copy"])
        }

        // Base columns from ZASSET. ZDATECREATED is seconds since 2001-01-01.
        let assetCols = Set(db.columns("ZASSET"))
        var select = [
            "a.ZUUID AS uuid", "a.ZFAVORITE AS favorite", "a.ZKIND AS kind", "a.ZKINDSUBTYPE AS kind_subtype",
            "a.ZDATECREATED + 978307200 AS created_unix", "a.ZWIDTH AS width", "a.ZHEIGHT AS height",
            "a.ZDURATION AS duration", "a.ZLATITUDE AS latitude", "a.ZLONGITUDE AS longitude",
            "a.ZAVALANCHEUUID AS burst_uuid",
            "(SELECT COUNT(*) FROM ZDETECTEDFACE f WHERE f.ZASSETFORFACE = a.Z_PK) AS face_count",
            "(SELECT COUNT(*) FROM ZDETECTEDFACE f JOIN ZPERSON p ON p.Z_PK = f.ZPERSONFORFACE WHERE f.ZASSETFORFACE = a.Z_PK AND p.ZFULLNAME != '') AS named_face_count",
        ]
        var joins: [String] = []
        for (i, (table, prefix)) in Self.scoreTables.enumerated() {
            let cols = db.columns(table).filter { c in
                let u = c.uppercased()
                return (u.contains("SCORE") || u.contains("AESTHETIC")) && !u.contains("STICKER") && !u.contains("VERSION")
            }
            guard !cols.isEmpty else { continue }
            let alias = table == "ZASSET" ? "a" : "t\(i)"
            if table != "ZASSET" {
                guard db.columns(table).contains("ZASSET") else { continue }
                joins.append("LEFT JOIN \(table) \(alias) ON \(alias).ZASSET = a.Z_PK")
            }
            for c in cols { select.append("\(alias).\(c) AS \(prefix)_\(c.dropFirst().lowercased())") }
        }

        var filters = ["a.ZTRASHEDSTATE = 0"]
        if assetCols.contains("ZHIDDEN") { filters.append("a.ZHIDDEN = 0") }  // anti-goal: never read Hidden
        let sql = "SELECT \(select.joined(separator: ", ")) FROM ZASSET a \(joins.joined(separator: " ")) WHERE \(filters.joined(separator: " AND "))"

        guard let header = db.columnNames(sql), let rows = db.rows(sql) else {
            throw NSError(domain: "export", code: 2, userInfo: [NSLocalizedDescriptionKey: "query failed: \(db.lastError)"])
        }
        var out = header.joined(separator: ",") + "\n"
        var seen = Set<String>(), dropped = 0
        for r in rows {
            guard let id = r[0], visible.contains(id), seen.insert(id).inserted else { dropped += 1; continue }
            out += r.map { $0 ?? "" }.joined(separator: ",") + "\n"
        }
        try out.write(to: outURL, atomically: true, encoding: .utf8)
        return (seen.count, dropped)
    }
}
