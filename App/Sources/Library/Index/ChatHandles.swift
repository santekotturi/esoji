import Foundation

/// The app's side of taste/handles.py: what Claude sees in place of private things, per chat conversation.
/// People names become aliases (PERSON_A) in what you type and in the context esoji adds, and an open album is
/// ALBUM_1, not its id. The same table (chat_handles) is used by the chat's tool server, so an alias means the same
/// person in your message and in a tool's answer. Claude's replies are shown with the names (`names(conv:)`).
extension IndexStore {
    /// 0 → A, 25 → Z, 26 → AA (same as handles._letters).
    static func letters(_ n: Int) -> String {
        var n = n + 1, s = ""
        while n > 0 {
            let r = (n - 1) % 26
            s = String(UnicodeScalar(65 + r)!) + s
            n = (n - 1) / 26
        }
        return s
    }

    private func handle(conv: String, kind: String, value: String) -> String? {
        try? db.query("SELECT handle FROM chat_handles WHERE conv = ? AND kind = ? AND value = ?", conv, kind, value).first?.string("handle")
    }

    private func add(conv: String, kind: String, value: String, make: (Int) -> String) -> String {
        if let h = handle(conv: conv, kind: kind, value: value) { return h }
        let n = db.scalarInt("SELECT COUNT(*) FROM chat_handles WHERE conv = ? AND kind = ?", conv, kind)
        let h = make(n)
        _ = try? db.run("INSERT OR IGNORE INTO chat_handles(conv, handle, kind, value, created) VALUES (?, ?, ?, ?, ?)",
                        conv, h, kind, value, Date().timeIntervalSince1970)
        return handle(conv: conv, kind: kind, value: value) ?? h
    }

    func personAlias(conv: String, name: String) -> String {
        add(conv: conv, kind: "person", value: name) { "PERSON_\(Self.letters($0))" }
    }

    func albumHandle(conv: String, albumID: String) -> String {
        add(conv: conv, kind: "album", value: albumID) { "ALBUM_\($0 + 1)" }
    }

    /// A set handle ("S7") for photos the person picked (the grid's selection), for the on-device chat's "more like
    /// these". The same numbering as the tool server's sets (handles.new_set); the ids stay in the index.
    func photoSet(conv: String, uuids: [String]) -> String? {
        guard !uuids.isEmpty, let data = try? JSONSerialization.data(withJSONObject: uuids), let value = String(data: data, encoding: .utf8) else { return nil }
        if let h = handle(conv: conv, kind: "set", value: value) { return h }
        for _ in 0..<3 {
            let h = "S\(db.scalarInt("SELECT COUNT(*) FROM chat_handles WHERE conv = ? AND kind = 'set'", conv) + 1)"
            _ = try? db.run("INSERT OR IGNORE INTO chat_handles(conv, handle, kind, value, created) VALUES (?, ?, 'set', ?, ?)",
                            conv, h, value, Date().timeIntervalSince1970)
            if handle(conv: conv, kind: "set", value: value) == h { return h }
        }
        return nil
    }

    /// Every way a People name appears → the full name: full names, and a first name when only one person has it.
    func nameVariants() -> [String: String] {
        let all = Set(personNames())
        let full = all.filter { n in !(n.contains(" ") == false && all.filter { $0.contains(" ") && $0.split(separator: " ").first.map(String.init) == n }.count == 1) }
        var out = Dictionary(uniqueKeysWithValues: full.map { ($0, $0) })
        var firsts: [String: Set<String>] = [:]
        for n in full where n.contains(" ") {
            let f = String(n.split(separator: " ")[0])
            if f.count >= 3 { firsts[f, default: []].insert(n) }
        }
        for (f, owners) in firsts where out[f] == nil && owners.count == 1 { out[f] = owners.first }
        return out
    }

    /// The text with People names replaced by this conversation's aliases. Whole words, exact capitalisation.
    func aliasText(conv: String, _ text: String) -> String {
        let variants = nameVariants()
        guard !text.isEmpty, !variants.isEmpty else { return text }
        let alternatives = variants.keys.sorted { $0.count > $1.count }.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        guard let re = try? NSRegularExpression(pattern: "(?<![\\w])(\(alternatives))(?='s|(?![\\w]))") else { return "" }
        var out = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let r = Range(m.range(at: 1), in: text), let full = variants[String(text[r])],
                  let rOut = Range(m.range(at: 1), in: out) else { continue }
            out.replaceSubrange(rOut, with: personAlias(conv: conv, name: full))
        }
        return out
    }

    /// This conversation's handles → what they stand for (People names; album ids).
    func handles(conv: String) -> [String: (kind: String, value: String)] {
        var out: [String: (kind: String, value: String)] = [:]
        for r in (try? db.query("SELECT handle, kind, value FROM chat_handles WHERE conv = ? AND kind IN ('person', 'album')", conv)) ?? [] {
            if let h = r.string("handle"), let k = r.string("kind"), let v = r.string("value") { out[h] = (k, v) }
        }
        return out
    }

    /// Handles of conversations that are gone (deleted chats, or past the last 30).
    func pruneChatHandles(keep: Set<String>) {
        let convs = ((try? db.query("SELECT DISTINCT conv FROM chat_handles")) ?? []).compactMap { $0.string("conv") }
        for c in convs where !keep.contains(c) { _ = try? db.run("DELETE FROM chat_handles WHERE conv = ?", c) }
    }

    func deleteChatHandles(conv: String? = nil) {
        if let conv { _ = try? db.run("DELETE FROM chat_handles WHERE conv = ?", conv) }
        else { try? db.exec("DELETE FROM chat_handles") }
    }
}
