import Foundation

/// Which assistant esoji uses (Apple Intelligence, Claude Code, Codex or none) and whether it may send text to it.
/// Claude Code and Codex are off until the person agrees (consent sheet or Settings > Assistant), separately for each
/// provider: agreeing to Claude (Anthropic) never covers Codex (OpenAI). Apple Intelligence runs on this Mac and sends
/// nothing anywhere, so it needs no consent, and `allowed` (consent to send text to a company) stays false with it.
/// Stored in UserDefaults and mirrored to cloud.json next to the index, which the Python worker and the chat's tool
/// server read before every call (taste/src/taste/cloud.py).
enum CloudPolicy {
    private static let claudeKey = "EsojiCloudClaude", codexKey = "EsojiCloudCodex", namesKey = "EsojiCloudNames",
                       providerKey = "EsojiAssistantProvider"
    static var file: URL { Paths.support.appendingPathComponent("cloud.json") }

    /// The chosen assistant. A saved choice is always kept. With none saved: whoever already agreed to Claude or
    /// Codex (before Apple Intelligence was an option) keeps that one, Claude Code unless only Codex is on this Mac;
    /// everyone else gets Apple Intelligence once it can run on this Mac (saved then, by sync), else none.
    static var provider: AssistantProvider {
        if let s = UserDefaults.standard.string(forKey: providerKey), let p = AssistantProvider(rawValue: s) { return p }
        if consented(.claude) || consented(.codex) { return Paths.claude == nil && Paths.codex != nil ? .codex : .claude }
        return OnDeviceSearch.available ? .apple : .off
    }

    /// The person agreed to send text to this provider. (Apple Intelligence sends nothing: never asked.)
    static func consented(_ p: AssistantProvider) -> Bool {
        switch p {
        case .claude: UserDefaults.standard.bool(forKey: claudeKey)
        case .codex: UserDefaults.standard.bool(forKey: codexKey)
        case .apple, .off: false
        }
    }

    /// Search understanding, chat, album names and descriptions: sends search text, chat messages, album titles,
    /// dates, places and scene words to the chosen assistant, if the person agreed to that one. Never photos.
    static var allowed: Bool { consented(provider) }
    /// Also send the names of people in the library (from Photos People).
    static var names: Bool { allowed && UserDefaults.standard.bool(forKey: namesKey) }

    /// The text with these People names replaced by "someone" unless sharing names is allowed. Same rule as
    /// cloud.redact in Python: whole words, exact capitalisation.
    static func redact(_ text: String, names: [String]) -> String {
        guard !CloudPolicy.names, !names.isEmpty else { return text }
        let alternatives = names.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        guard let re = try? NSRegularExpression(pattern: "(?<![\\w])(\(alternatives))(?:'s)?(?![\\w])") else { return "" }
        return re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "someone")
    }

    /// The chosen provider's consent, and names.
    static func set(consent: Bool, names: Bool) {
        switch provider {
        case .claude: UserDefaults.standard.set(consent, forKey: claudeKey)
        case .codex: UserDefaults.standard.set(consent, forKey: codexKey)
        case .apple, .off: break
        }
        UserDefaults.standard.set(names, forKey: namesKey)
        sync()
    }

    static func set(provider p: AssistantProvider) {
        UserDefaults.standard.set(p.rawValue, forKey: providerKey)
        sync()
    }

    /// Writes cloud.json from the saved choice (at launch and after every change). A new install's default of Apple
    /// Intelligence is saved the first time it's available, so it stays the choice if the model is briefly not ready.
    static func sync() {
        if UserDefaults.standard.string(forKey: providerKey) == nil, provider == .apple {
            UserDefaults.standard.set(AssistantProvider.apple.rawValue, forKey: providerKey)
        }
        let body: [String: Any] = ["provider": provider.rawValue, "claude": consented(.claude), "codex": consented(.codex), "names": names]
        guard let d = try? JSONSerialization.data(withJSONObject: body) else { return }
        try? d.write(to: file, options: .atomic)
        LocalData.makePrivate(file)
    }
}

/// esoji's files on this Mac: owner-only permissions, leftover temporary copies, and erasing.
enum LocalData {
    /// At launch: everything esoji (and its worker, inheriting this) creates from now on is readable by this user only,
    /// existing files are tightened, and temporary copies a crash left behind are removed.
    static func secureAtLaunch() {
        umask(0o077)
        for u in [Paths.support, Paths.thumbsForEmbedding, Paths.thumbsForEmbedding.deletingLastPathComponent()] { makePrivate(u, directory: true) }
        for name in ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm", "esoji.log", "esoji.old.log", "mcp.json", "cloud.json"] {
            makePrivate(Paths.support.appendingPathComponent(name))
        }
        sweepTemporary()
    }

    static func makePrivate(_ url: URL, directory: Bool = false) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.setAttributes([.posixPermissions: directory ? 0o700 : 0o600], ofItemAtPath: url.path)
    }

    /// Copies of Photos' database (Full Disk Access) and thumbnails waiting to be embedded.
    static func sweepTemporary() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        for f in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where f.hasPrefix(PhotosDatabase.tempPrefix) || f.hasPrefix("library-db-") {
            try? fm.removeItem(at: tmp.appendingPathComponent(f))
        }
        for f in (try? fm.contentsOfDirectory(at: Paths.thumbsForEmbedding, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: f)
        }
    }

    /// esoji's developer tools (captions, video frames, text reading) export thumbnails here.
    static var developerCache: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("esoji-work")
    }

    /// Everything esoji keeps: the index (with face fingerprints, text read from photos, captions), settings, logs,
    /// caches, developer exports and esoji's chat transcripts (Claude Code's and Codex's). Photos itself is untouched.
    /// Order matters: every child process is stopped and has exited (and no new one can start) before anything is
    /// deleted, so nothing writes a file back afterwards. Returns what couldn't be removed (empty means all gone).
    /// Call off the main thread; quit the app afterwards.
    static func eraseAll() -> [String] {
        Subprocess.stopAllAndWait(refuseNew: true)
        var left = ChatHistory.eraseAll()
        let fm = FileManager.default
        var targets = ["index.sqlite", "index.sqlite-wal", "index.sqlite-shm", "esoji.log", "esoji.old.log", "mcp.json", "cloud.json", "chat"]
            .map { Paths.support.appendingPathComponent($0) }
        targets += [Paths.thumbsForEmbedding.deletingLastPathComponent(), developerCache]
        for u in targets { try? fm.removeItem(at: u) }
        sweepTemporary()
        left += targets.filter { fm.fileExists(atPath: $0.path) }.map(\.path)
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        return left
    }
}

/// Claude Code saves each chat session as a transcript under ~/.claude/projects/<folder for the working directory>/;
/// Codex saves each thread under ~/.codex/sessions (CodexHistory, which this calls for Codex threads).
/// esoji's chat runs in its own folder and remembers its session ids. A transcript stays while its conversation is
/// kept to reopen (ChatArchive: the last 30, resumable); the rest are deleted after the Claude process has exited, at
/// launch and quit. Clear, Delete Chat Transcripts and Erase in Settings delete them too. Other Claude conversations are never touched. (What Anthropic keeps on its side depends on the
/// Claude account's settings, not on these files.)
enum ChatHistory {
    private static let key = "EsojiChatSessions"
    static var workingDirectory: URL {
        let u = Paths.support.appendingPathComponent("chat", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }

    private static var projects: URL {
        let config = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude")
        return config.appendingPathComponent("projects")
    }

    /// Claude's folder name for a working directory: every character that isn't a letter or digit becomes "-".
    private static func folder(for dir: URL) -> URL {
        let name = String(dir.path.map { $0.isLetter || $0.isNumber ? $0 : "-" })
        return projects.appendingPathComponent(name)
    }

    static func remember(_ id: String) {
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !ids.contains(id) { ids.append(id) }
        UserDefaults.standard.set(ids, forKey: key)
    }

    /// Deletes one session's transcript; the Claude process that wrote it must have exited first (ChatService does
    /// that). True when it's gone. A session that couldn't be deleted stays remembered, so it's retried at quit.
    @discardableResult
    static func delete(_ id: String) -> Bool {
        guard UUID(uuidString: id) != nil else { return true }     // only ever a session id, never a path
        if CodexHistory.isRemembered(id) { return CodexHistory.delete(id) }      // a Codex thread (CodexHistory)
        let fm = FileManager.default
        var gone = true
        for dir in [folder(for: workingDirectory), folder(for: Paths.support)] {
            for u in [dir.appendingPathComponent("\(id).jsonl"), dir.appendingPathComponent(id)] {
                try? fm.removeItem(at: u)
                if fm.fileExists(atPath: u.path) { gone = false }
            }
        }
        if gone {
            let ids = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { $0 != id }
            UserDefaults.standard.set(ids, forKey: key)
        }
        return gone
    }

    /// Is this session's transcript still on disk (so Claude can resume it)?
    static func exists(_ id: String) -> Bool {
        guard UUID(uuidString: id) != nil else { return false }
        if CodexHistory.isRemembered(id) { return CodexHistory.exists(id) }
        return FileManager.default.fileExists(atPath: folder(for: workingDirectory).appendingPathComponent("\(id).jsonl").path)
    }

    /// Every remembered transcript except those of conversations kept to reopen: at quit, and at the next launch
    /// after a crash. Only once no chat process is running (at launch, or after Subprocess.stopAllAndWait).
    @discardableResult
    static func deleteRemembered(except keep: Set<String> = []) -> Bool {
        let claude = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { !keep.contains($0) }.map { delete($0) }.allSatisfy { $0 }
        return CodexHistory.deleteRemembered(except: keep) && claude
    }

    /// Every esoji chat transcript, including ones from versions that ran the chat in the support folder itself.
    /// Only once no chat process is running. Returns what couldn't be removed.
    static func eraseAll() -> [String] {
        deleteRemembered()
        let fm = FileManager.default
        var left = ChatArchive.eraseAll() + CodexHistory.eraseAll()
        let own = folder(for: workingDirectory)
        try? fm.removeItem(at: own)
        if fm.fileExists(atPath: own.path) { left.append(own.path) }
        let legacy = folder(for: Paths.support)
        for f in (try? fm.contentsOfDirectory(atPath: legacy.path)) ?? [] {
            let id = f.hasSuffix(".jsonl") ? String(f.dropLast(6)) : f
            guard UUID(uuidString: id) != nil else { continue }
            let u = legacy.appendingPathComponent(f)
            try? fm.removeItem(at: u)
            if fm.fileExists(atPath: u.path) { left.append(u.path) }
        }
        return left
    }
}
