import Foundation

/// A chat conversation kept on this Mac so a From Chat result can reopen it: what the panel showed, which results
/// it made, and whether the assistant may pick it up again. Claude Code or Codex keeps its own transcript of the same
/// session (ChatHistory, CodexHistory); esoji keeps that only while the conversation is resumable.
struct SavedChat: Codable {
    struct Line: Codable {
        let role: String          // user, assistant, tool, thinking, marker, error
        let text: String
        let detail: String?
        var failed: Bool? = nil   // a step that failed or was stopped
        var seconds: Double? = nil
        var toolName: String? = nil
        var input: [String]? = nil
        var output: [String]? = nil
    }
    var session: String
    var lines: [Line]
    var views: [Int]              // From Chat results this conversation made
    var contextTokens: Int?
    var contextWindow: Int?
    /// False once what may go to the assistant was narrowed (it or names turned off, or Photos' database data cleared)
    /// after this conversation: it reopens to read, but its earlier context isn't sent again.
    var resumable: Bool
    var updated: Date
    /// The conversation's key for its handles and aliases (ChatHandles); older chats have none.
    var conv: String? = nil
    /// A short name the assistant gave it from what you asked ("Alpine Peaks at Sunset").
    var name: String? = nil
    /// Which assistant it was with ("claude", "codex"); older chats have none, and were with Claude. Only that one can
    /// pick it up again: with another chosen, it reopens to read.
    var provider: String? = nil

    var assistant: AssistantProvider { provider.flatMap(AssistantProvider.init(rawValue:)) ?? .claude }

    /// Your first message, as the conversation's name in Recent Chats.
    var title: String {
        if let name, !name.isEmpty { return name }
        let t = lines.first { $0.role == "user" }?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !t.isEmpty else { return "Chat" }
        let one = t.split(separator: "\n").first.map(String.init) ?? t
        return one.count > 60 ? String(one.prefix(60)) + "…" : one.prefix(1).uppercased() + one.dropFirst()
    }
}

/// The last `keep` conversations, one JSON file each in esoji's support folder, readable only by this account.
/// Clear (or /clear), Settings > Privacy > Delete Chat Transcripts and Erase All delete them.
enum ChatArchive {
    static let keep = 30

    static var folder: URL {
        let u = Paths.support.appendingPathComponent("chat-saved", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }

    private static func file(_ session: String) -> URL? {
        guard UUID(uuidString: session) != nil else { return nil }       // only ever a session id, never a path
        return folder.appendingPathComponent("\(session).json")
    }

    static func save(_ c: SavedChat) {
        guard let u = file(c.session) else { return }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        guard let d = try? enc.encode(c) else { return }
        try? d.write(to: u, options: .atomic)
        LocalData.makePrivate(u)
    }

    static func load(_ session: String) -> SavedChat? {
        guard let u = file(session), let d = try? Data(contentsOf: u) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(SavedChat.self, from: d)
    }

    /// Newest first.
    static func all() -> [SavedChat] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { load(String($0.dropLast(5))) }.sorted { $0.updated > $1.updated }
    }

    /// The conversation that made this From Chat result, if it's still kept.
    static func owner(ofView id: Int) -> SavedChat? { all().first { $0.views.contains(id) } }

    /// Sessions whose transcripts (Claude Code's or Codex's) are kept (the rest are deleted at launch and quit).
    static func resumableSessions() -> Set<String> { Set(all().filter(\.resumable).map(\.session)) }

    /// Deletes the saved copy and its transcript. The assistant's process must have exited.
    static func delete(_ session: String) {
        if let u = file(session) { try? FileManager.default.removeItem(at: u) }
        ChatHistory.delete(session)
    }

    /// Keeps the newest `keep` conversations.
    static func prune() {
        for c in all().dropFirst(keep) { delete(c.session) }
    }

    /// After narrowing what may go to the assistant: every kept conversation becomes read-only and its transcript
    /// is deleted, so nothing sent under the earlier choice is sent again. Only when no chat process is running.
    static func stopResuming() {
        for var c in all() where c.resumable {
            c.resumable = false
            save(c)
            ChatHistory.delete(c.session)
        }
    }

    /// Every saved conversation. Returns what couldn't be removed.
    static func eraseAll() -> [String] {
        let u = Paths.support.appendingPathComponent("chat-saved", isDirectory: true)
        try? FileManager.default.removeItem(at: u)
        return FileManager.default.fileExists(atPath: u.path) ? [u.path] : []
    }
}
