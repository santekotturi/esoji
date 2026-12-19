import Foundation

/// esoji's index (schema/index.sql): the same SQLite file format as the Mac's, so a Mac index opens as is.
/// Holds photo ids and what was derived from them; nothing here reads or changes Photos.
public final class IndexStore {
    public let db: SQLite
    public let path: URL

    /// Columns added after the first schema, with ALTER TABLE, by both the app (IndexStore.swift) and the worker
    /// (taste/index.py ADDED_COLUMNS, taste/living.py ensure_columns). Older indexes lack them.
    public static let addedColumns: [(table: String, column: String, type: String)] = [
        ("assets", "beauty", "REAL"), ("assets", "suggest", "REAL"), ("assets", "suggest_pct", "REAL"),
        ("assets", "dup_group", "INTEGER"), ("assets", "file_type", "TEXT"), ("assets", "first_seen", "REAL"),
        ("assets", "vision_aesthetic", "REAL"), ("assets", "utility", "INTEGER"),
        ("plans", "rule_id", "INTEGER"), ("plans", "search", "TEXT"),
    ]

    /// The bundled copy of schema/index.sql (a test fails when the two differ).
    public static var schema: String {
        get throws {
            guard let url = Bundle.module.url(forResource: "index", withExtension: "sql") else {
                throw SQLError(description: "index.sql missing from the bundle")
            }
            return try String(contentsOf: url, encoding: .utf8)
        }
    }

    /// Opens (or creates) the index and brings its schema up to date. readOnly opens someone else's index (the Mac's)
    /// without running the schema or writing anything.
    public init(path: URL, readOnly: Bool = false) throws {
        self.path = path
        if !readOnly {
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        db = try SQLite(path: path.path, readOnly: readOnly)
        guard !readOnly else { return }
        try db.exec(Self.schema)
        var have: [String: Set<String>] = [:]
        for (table, column, type) in Self.addedColumns {
            if have[table] == nil { have[table] = Set(db.columns(table)) }
            if !have[table]!.contains(column) {
                try db.exec("ALTER TABLE \(table) ADD COLUMN \(column) \(type)")
                have[table]!.insert(column)
            }
        }
    }

    // MARK: Vectors

    /// (ids, matrix) for every embedded asset, or only the given ones, as taste/index.py load_vectors reads them:
    /// the same queries in the same 900-id chunks, so rows come back in the same order as the Python's.
    public func loadVectors(_ uuids: [String]? = nil, table: String = "embeddings") throws -> Vectors {
        var out = Vectors(dim: Vectors.defaultDim)
        // Sized up front: growing a 38k x 768 matrix row by row would briefly hold it twice (the phone has no memory to spare).
        out.reserveCapacity(uuids?.count ?? db.scalarInt("SELECT COUNT(*) FROM \(table)"))
        let add: (Cursor) throws -> Void = { c in
            guard let u = c.string(0), let b = c.blob(1) else { return }
            out.appendFloat16(id: u, b)
        }
        guard let uuids else {
            try db.each("SELECT uuid, vec FROM \(table)", [], add)
            return out
        }
        for i in stride(from: 0, to: uuids.count, by: 900) {
            let chunk = Array(uuids[i..<min(i + 900, uuids.count)])
            let q = "SELECT uuid, vec FROM \(table) WHERE uuid IN (\(chunk.map { _ in "?" }.joined(separator: ",")))"
            try db.each(q, chunk, add)
        }
        return out
    }

    /// Stores unit-length embeddings as float16 rows (INSERT OR REPLACE), in one transaction.
    public func writeEmbeddings(_ rows: [(uuid: String, vector: [Float])], model: String) throws {
        try db.transaction {
            let st = try db.statement("INSERT OR REPLACE INTO embeddings(uuid, model, vec) VALUES (?, ?, ?)")
            for r in rows { try st.run(r.uuid, model, Vectors.float16Data(r.vector)) }
        }
    }

    /// Index data of these photos only (never Photos): their embeddings, asset rows and face fingerprints.
    public func removeEmbeddings(_ uuids: [String]) throws {
        guard !uuids.isEmpty else { return }
        try db.transaction {
            let e = try db.statement("DELETE FROM embeddings WHERE uuid = ?")
            let a = try db.statement("DELETE FROM assets WHERE uuid = ?")
            let f = try db.statement("DELETE FROM faces WHERE uuid = ?")
            let s = try db.statement("DELETE FROM faces_scanned WHERE uuid = ?")
            for u in uuids { try e.run(u); try a.run(u); try f.run(u); try s.run(u) }
        }
    }

    /// The `model` tags in `embeddings` (one, for an index that never mixed embedders).
    public func embeddingModels() -> [String] {
        ((try? db.query("SELECT DISTINCT model FROM embeddings")) ?? []).compactMap { $0.string("model") }
    }

    // MARK: Feedback

    /// (kept, rejected) for one context; the latest signal for a photo wins (living._feedback).
    public func feedback(_ context: String) throws -> (positive: Set<String>, negative: Set<String>) {
        var pos = Set<String>(), neg = Set<String>()
        try db.each("SELECT uuid, signal FROM feedback WHERE context = ? ORDER BY id", [context]) { c in
            guard let u = c.string(0) else { return }
            if (c.int(1) ?? 0) > 0 { pos.insert(u); neg.remove(u) } else { neg.insert(u); pos.remove(u) }
        }
        return (pos, neg)
    }

    /// Photos turned down in any of these contexts (living.negatives): the latest signal across them wins.
    public func negatives(_ contexts: [String]) throws -> Set<String> {
        guard !contexts.isEmpty else { return [] }
        var pos = Set<String>(), neg = Set<String>()
        let q = "SELECT uuid, signal FROM feedback WHERE context IN (\(contexts.map { _ in "?" }.joined(separator: ","))) ORDER BY id"
        try db.each(q, contexts) { c in
            guard let u = c.string(0) else { return }
            if (c.int(1) ?? 0) < 0 { neg.insert(u); pos.remove(u) } else { pos.insert(u); neg.remove(u) }
        }
        return neg
    }

    /// Every lens context someone said "Not this one" in (suggest.py, sets.suggest_like).
    func lensContexts() throws -> [String] {
        var out: [String] = []
        try db.each("SELECT DISTINCT context FROM feedback WHERE context LIKE 'lens:%'") { c in if let s = c.string(0) { out.append(s) } }
        return out
    }

    /// This-or-that picks, oldest first.
    public func pairs() throws -> [(winner: String, loser: String)] {
        var out: [(String, String)] = []
        guard db.tables().contains("pairs") else { return [] }
        try db.each("SELECT winner, loser FROM pairs") { c in
            if let w = c.string(0), let l = c.string(1) { out.append((w, l)) }
        }
        return out
    }

    public func meta(_ key: String) -> String? {
        var out: String?
        try? db.each("SELECT v FROM meta WHERE k = ?", [key]) { out = $0.string(0) }
        return out
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try db.run("INSERT OR REPLACE INTO meta(k, v) VALUES (?, ?)", key, value)
    }

    /// uuid -> moment for these photos (900 at a time).
    func moments(_ uuids: [String]) throws -> [String: Int?] {
        var out: [String: Int?] = [:]
        for i in stride(from: 0, to: uuids.count, by: 900) {
            let chunk = Array(uuids[i..<min(i + 900, uuids.count)])
            try db.each("SELECT uuid, moment FROM assets WHERE uuid IN (\(chunk.map { _ in "?" }.joined(separator: ",")))", chunk) { c in
                if let u = c.string(0) { out[u] = c.int(1) }
            }
        }
        return out
    }
}
