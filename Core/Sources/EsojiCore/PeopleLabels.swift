import Foundation

/// What the person taught Remove a Person about its circles, on the phone that groups them: "Same Person" (these
/// circles are one person), "This Is Me" (left out of the list by default) and "Hide from This List". A label is a
/// number on faces ("uuid#idx", which a rescan with another model finds again), read only by the grouping
/// (`Faces.people`) and the people grid. It never touches Photos and never hides or deletes a photo: a circle hidden
/// from the list is a row here, nothing else.
///
/// Tables of the phone's own (not in schema/index.sql: an index made on a Mac opens unchanged), created on first use.
public enum PeopleLabels {
    public struct Label: Sendable, Equatable {
        public var id: Int
        /// The owner ("This Is Me"): at most one label is.
        public var me: Bool
        /// Hidden from the people grid ("Hide from This List").
        public var hidden: Bool
    }

    static func ensure(_ store: IndexStore) throws {
        try store.db.exec("""
            CREATE TABLE IF NOT EXISTS face_labels (
              face  TEXT PRIMARY KEY,        -- "uuid#idx", a row of faces
              label INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS face_label_info (
              label   INTEGER PRIMARY KEY AUTOINCREMENT,
              me      INTEGER NOT NULL DEFAULT 0,
              hidden  INTEGER NOT NULL DEFAULT 0,
              created REAL NOT NULL
            );
            """)
    }

    /// Face key → label, for the grouping.
    public static func faces(_ store: IndexStore) throws -> [String: Int] {
        try ensure(store)
        var out: [String: Int] = [:]
        try store.db.each("SELECT face, label FROM face_labels") { c in
            if let f = c.string(0), let l = c.int(1) { out[f] = l }
        }
        return out
    }

    public static func all(_ store: IndexStore) throws -> [Int: Label] {
        try ensure(store)
        var out: [Int: Label] = [:]
        try store.db.each("SELECT label, me, hidden FROM face_label_info") { c in
            if let l = c.int(0) { out[l] = Label(id: l, me: (c.int(1) ?? 0) != 0, hidden: (c.int(2) ?? 0) != 0) }
        }
        return out
    }

    /// "Same Person": every face of these circles (each a list of face keys) gets one label, and so does every other
    /// face of a label they had. The lowest label they had stays (else a new one); it's the owner if any was, hidden
    /// only if all were. Returns the label.
    @discardableResult
    public static func merge(_ store: IndexStore, _ circles: [[String]], at: Double = Date().timeIntervalSince1970) throws -> Int {
        try ensure(store)
        let all = try all(store)
        let faces = Array(circles.joined())
        var target = 0
        try store.db.transaction {
            var had = Set<Int>()
            for chunk in stride(from: 0, to: faces.count, by: 500) {
                let part = Array(faces[chunk..<min(chunk + 500, faces.count)])
                let marks = part.map { _ in "?" }.joined(separator: ",")
                for r in try store.db.query("SELECT DISTINCT label FROM face_labels WHERE face IN (\(marks))", part) {
                    if let l = r.int("label") { had.insert(l) }
                }
            }
            let wasMe = had.contains { all[$0]?.me == true }
            let allHidden = !had.isEmpty && had.allSatisfy { all[$0]?.hidden == true }
            if let low = had.min() { target = low } else {
                target = Int(try store.db.run("INSERT INTO face_label_info(created) VALUES (?)", at))
            }
            for l in had where l != target {
                _ = try store.db.run("UPDATE face_labels SET label = ? WHERE label = ?", target, l)
                _ = try store.db.run("DELETE FROM face_label_info WHERE label = ?", l)
            }
            let put = try store.db.statement("INSERT OR REPLACE INTO face_labels(face, label) VALUES (?, ?)")
            for f in faces { try put.run(f, target) }
            _ = try store.db.run("UPDATE face_label_info SET me = ?, hidden = ? WHERE label = ?", wasMe ? 1 : 0, allHidden ? 1 : 0, target)
        }
        return target
    }

    /// "Forget My Changes to This Circle": its faces lose their labels (and labels left with no face go), so the
    /// numbers group them again, as if the person had never touched them.
    public static func forget(_ store: IndexStore, _ faces: [String]) throws {
        try ensure(store)
        try store.db.transaction {
            let del = try store.db.statement("DELETE FROM face_labels WHERE face = ?")
            for f in faces { try del.run(f) }
            try store.db.exec("DELETE FROM face_label_info WHERE label NOT IN (SELECT DISTINCT label FROM face_labels)")
        }
    }

    /// Every label as it is, for Undo (a few thousand rows at most).
    public struct Saved: Sendable, Equatable {
        var faces: [String: Int]
        var labels: [Int: Label]
        var created: [Int: Double]
    }

    public static func save(_ store: IndexStore) throws -> Saved {
        try ensure(store)
        var created: [Int: Double] = [:]
        try store.db.each("SELECT label, created FROM face_label_info") { c in if let l = c.int(0) { created[l] = c.double(1) ?? 0 } }
        return Saved(faces: try faces(store), labels: try all(store), created: created)
    }

    /// Undo: the labels exactly as saved.
    public static func restore(_ store: IndexStore, _ saved: Saved) throws {
        try ensure(store)
        try store.db.transaction {
            try store.db.exec("DELETE FROM face_labels")
            try store.db.exec("DELETE FROM face_label_info")
            for (l, v) in saved.labels.sorted(by: { $0.key < $1.key }) {
                _ = try store.db.run("INSERT INTO face_label_info(label, me, hidden, created) VALUES (?, ?, ?, ?)",
                                     l, v.me ? 1 : 0, v.hidden ? 1 : 0, saved.created[l] ?? 0)
            }
            let put = try store.db.statement("INSERT INTO face_labels(face, label) VALUES (?, ?)")
            for (f, l) in saved.faces { try put.run(f, l) }
        }
    }

    /// "This Is Me" (on) or "This Isn't Me" (off) for one circle's faces: one owner at a time.
    @discardableResult
    public static func setMe(_ store: IndexStore, _ faces: [String], _ on: Bool) throws -> Int {
        let l = try merge(store, [faces])
        try store.db.transaction {
            if on { _ = try store.db.run("UPDATE face_label_info SET me = 0 WHERE label != ?", l) }
            _ = try store.db.run("UPDATE face_label_info SET me = ? WHERE label = ?", on ? 1 : 0, l)
        }
        return l
    }

    /// "Hide from This List" (on) or "Show in List" (off) for one circle's faces.
    @discardableResult
    public static func setHidden(_ store: IndexStore, _ faces: [String], _ on: Bool) throws -> Int {
        let l = try merge(store, [faces])
        _ = try store.db.run("UPDATE face_label_info SET hidden = ? WHERE label = ?", on ? 1 : 0, l)
        return l
    }
}
