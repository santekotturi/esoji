import AppKit
import Observation

/// Is Codex (OpenAI's `codex` command) on this Mac, new enough and signed in? The chat and the smarter search need it
/// when Codex is the chosen assistant. Looks in the usual install places, then asks a login shell (custom npm paths).
@MainActor
@Observable
final class CodexCLI {
    static let shared = CodexCLI()

    private(set) var path: String?
    private(set) var version: String?
    private(set) var signedIn: Bool?
    private(set) var checked = false
    private(set) var checking = false

    var installed: Bool { path != nil }
    /// Older versions don't know every feature esoji turns off (an unknown one is an error), so they never run.
    var versionOK: Bool { version.map(Self.isSupported) ?? false }

    nonisolated static let minimumVersion = [0, 166, 0]
    static let npmCommand = "npm install -g @openai/codex"
    static let brewCommand = "brew install --cask codex"
    static let installCommand = "curl -fsSL https://chatgpt.com/codex/install.sh | sh"
    static let guide = URL(string: "https://developers.openai.com/codex/cli")!

    init() { path = Self.quickFind() }

    nonisolated static func quickFind() -> String? {
        Paths.executable("codex", candidates: ["~/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                                               "~/.npm-global/bin/codex", "~/.bun/bin/codex", "~/.volta/bin/codex"])
    }

    nonisolated static func isSupported(_ version: String) -> Bool {
        guard let r = version.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return false }
        let v = version[r].split(separator: ".").compactMap { Int($0) }
        return v.lexicographicallyPrecedes(minimumVersion) == false
    }

    /// Re-checks (after the person installs it or signs in): known places first, then their shell's PATH.
    func check() async {
        checking = true
        defer { checking = false; checked = true }
        var found = Self.quickFind()
        if found == nil { found = await Self.run("/bin/zsh", ["-lic", "command -v codex"]).out?.split(separator: "\n").last.map(String.init) }
        if let f = found, !FileManager.default.isExecutableFile(atPath: f) { found = nil }
        path = found
        guard let found else { version = nil; signedIn = nil; return }
        version = await Self.run(found, ["--version"]).out?.split(separator: "\n").first.map(String.init)
        signedIn = await Self.run(found, ["login", "status"]).status == 0
    }

    /// Right before a run: what stops Codex from running, in words for the chat, or nil when it's ready.
    /// (Signed out, codex retries for a long while before failing, so this asks first.)
    func problem() async -> String? {
        await check()
        guard installed else { return "The chat needs Codex. The steps to install it are at the top of this panel." }
        guard versionOK else {
            return "esoji needs Codex \(Self.minimumVersion.map(String.init).joined(separator: ".")) or newer (this Mac has \(version ?? "an unknown version")). Update it with `codex update` or `\(Self.npmCommand)`, then ask again."
        }
        guard signedIn == true else { return "Codex isn't signed in. Open Terminal, run `codex login`, sign in, then ask again." }
        return nil
    }

    nonisolated private static func run(_ exe: String, _ args: [String]) async -> (out: String?, status: Int32) {
        await withCheckedContinuation { c in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = Subprocess.codexEnvironment()
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.terminationHandler = { p in
                let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                c.resume(returning: ((s?.isEmpty ?? true) ? nil : s, p.terminationStatus))
            }
            do { try p.run() } catch { c.resume(returning: (nil, -1)) }
        }
    }
}

/// The one way esoji starts Codex for the chat: locked down like Claude Code (none of the person's own Codex settings,
/// MCP servers, rules or hooks; a read-only sandbox; no shell, web search, apps, plugins, images, browser, sub-agents
/// or memories; no prompt history), with only esoji's sandboxed tool server. The worker's helpers use the same list
/// (CODEX_LOCKED_DOWN in taste/src/taste/cloud.py). scripts/check-safety.sh checks both.
enum CodexCommand {
    static let disabledFeatures = ["shell_tool", "unified_exec", "apps", "multi_agent", "goals", "image_generation",
                                   "plugins", "hooks", "browser_use", "browser_use_external", "computer_use", "view_image",
                                   "in_app_browser", "skill_search", "tool_suggest", "memories", "remote_plugin",
                                   "skill_mcp_dependency_install"]
    static let lockdown: [String] = ["--json", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check",
                                     "-c", #"sandbox_mode="read-only""#, "-c", #"approval_policy="never""#,
                                     "-c", #"web_search="disabled""#, "-c", #"history.persistence="none""#]
        + disabledFeatures.flatMap { ["--disable", $0] }

    /// `codex exec` (or `codex exec resume <thread>`) for one chat message. The tool server is the only MCP server:
    /// `--ignore-user-config` keeps the person's own ones out, and its tools are pre-approved (exec can't ask).
    /// The prompt goes after `--`, so nothing in it can be read as an option. `options`: the model and effort from
    /// Settings (AssistantModel.codexArgs), added after the lockdown.
    static func chat(server: (command: String, args: [String]), env: [String: String], instructions: String,
                     resume thread: String?, prompt: String, options: [String] = []) -> [String] {
        let thread = thread.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }      // only ever a thread id
        var a = ["exec"] + (thread == nil ? [] : ["resume"]) + lockdown
        a += options
        a += ["-c", "developer_instructions=" + toml(instructions), "-c", #"model_reasoning_summary="concise""#]
        a += ["-c", "mcp_servers.library.command=" + toml(server.command),
              "-c", "mcp_servers.library.args=[" + server.args.map(toml).joined(separator: ", ") + "]",
              "-c", "mcp_servers.library.env={" + env.keys.sorted().map { "\($0) = \(toml(env[$0]!))" }.joined(separator: ", ") + "}",
              "-c", #"mcp_servers.library.default_tools_approval_mode="approve""#,
              "-c", "mcp_servers.library.startup_timeout_sec=60", "-c", "mcp_servers.library.tool_timeout_sec=300"]
        if let thread { a.append(thread) }
        return a + ["--", prompt]
    }

    /// A TOML basic string (`-c` values are parsed as TOML).
    static func toml(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 || u.value == 0x7F { out += String(format: "\\u%04X", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}

/// Codex saves each chat thread as a rollout file under ~/.codex/sessions/YYYY/MM/DD/rollout-<time>-<thread id>.jsonl
/// (and an entry in its own database). esoji runs Codex in its own empty folder, remembers its thread ids, and
/// deletes a thread with `codex delete` (then any rollout file left) exactly when it would delete a Claude Code
/// transcript (ChatHistory). Other Codex sessions are never touched: only remembered ids, or rollouts whose recorded
/// working folder is esoji's own.
enum CodexHistory {
    private static let key = "EsojiCodexThreads"

    static var workingDirectory: URL {
        let u = Paths.support.appendingPathComponent("chat-codex", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return u
    }

    private static var home: URL {
        ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex")
    }

    static func remember(_ id: String) {
        guard UUID(uuidString: id) != nil else { return }
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !ids.contains(id) { ids.append(id) }
        UserDefaults.standard.set(ids, forKey: key)
    }

    static var remembered: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
    static func isRemembered(_ id: String) -> Bool { remembered.contains(id) }

    /// The thread's rollout files: first in the days its id says it started (thread ids are UUIDv7, which carry the
    /// time), else anywhere in sessions or archived_sessions.
    static func rollouts(_ id: String) -> [URL] {
        guard UUID(uuidString: id) != nil else { return [] }
        let suffix = "-\(id.lowercased()).jsonl"
        let fm = FileManager.default
        func matches(in dir: URL) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("rollout-") && $0.lastPathComponent.lowercased().hasSuffix(suffix) }
        }
        let sessions = home.appendingPathComponent("sessions")
        if let started = startDate(id) {
            let cal = Calendar.current
            let near = (-1...1).compactMap { cal.date(byAdding: .day, value: $0, to: started) }.flatMap { d -> [URL] in
                let c = cal.dateComponents([.year, .month, .day], from: d)
                return matches(in: sessions.appendingPathComponent(String(format: "%04d/%02d/%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)))
            }
            if !near.isEmpty { return near }
        }
        var found: [URL] = []
        for root in [sessions, home.appendingPathComponent("archived_sessions")] {
            guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for case let u as URL in e where u.lastPathComponent.hasPrefix("rollout-") && u.lastPathComponent.lowercased().hasSuffix(suffix) {
                found.append(u)
            }
        }
        return found
    }

    /// When a UUIDv7 thread id was made (its first 48 bits are milliseconds since 1970).
    static func startDate(_ id: String) -> Date? {
        let hex = id.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32, Array(hex)[12] == "7", let ms = UInt64(hex.prefix(12), radix: 16) else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    static func exists(_ id: String) -> Bool { !rollouts(id).isEmpty }

    /// Deletes one thread (the Codex process that wrote it must have exited). True when it's gone. A thread that
    /// couldn't be deleted stays remembered, so it's retried at quit.
    @discardableResult
    static func delete(_ id: String) -> Bool {
        guard UUID(uuidString: id) != nil else { return true }       // only ever a thread id, never a path
        if let codex = CodexCLI.quickFind() { runDelete(codex, id) }
        let fm = FileManager.default
        for u in rollouts(id) { try? fm.removeItem(at: u) }
        let gone = rollouts(id).isEmpty
        if gone { UserDefaults.standard.set(remembered.filter { $0 != id }, forKey: key) }
        return gone
    }

    /// `codex delete --force <id>`: removes the rollout and Codex's own record of the thread. Waits at most 15 s.
    private static func runDelete(_ codex: String, _ id: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: codex)
        p.arguments = ["delete", "--force", id]
        p.environment = Subprocess.codexEnvironment()
        p.currentDirectoryURL = workingDirectory
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return }
        let deadline = Date().addingTimeInterval(15)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning { p.terminate() }
    }

    /// Every remembered thread except those of conversations kept to reopen. Only once no chat process is running.
    @discardableResult
    static func deleteRemembered(except keep: Set<String> = []) -> Bool {
        remembered.filter { !keep.contains($0) }.map { delete($0) }.allSatisfy { $0 }
    }

    /// Every esoji Codex thread: the remembered ones, and any rollout that recorded esoji's folder as its working
    /// folder (in case the list was lost). Returns what couldn't be removed.
    static func eraseAll() -> [String] {
        deleteRemembered()
        let fm = FileManager.default
        let ours = [workingDirectory.path, workingDirectory.resolvingSymlinksInPath().path]
        var left: [String] = []
        for root in [home.appendingPathComponent("sessions"), home.appendingPathComponent("archived_sessions")] {
            guard let e = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for case let u as URL in e where u.lastPathComponent.hasPrefix("rollout-") && u.pathExtension == "jsonl" {
                guard let cwd = recordedFolder(u), ours.contains(cwd) || ours.contains(where: { "/private" + $0 == cwd }) else { continue }
                if let id = recordedID(u) { _ = delete(id) }
                try? fm.removeItem(at: u)
                if fm.fileExists(atPath: u.path) { left.append(u.path) }
            }
        }
        return left
    }

    /// The first line of a rollout (session_meta): its working folder and thread id.
    private static func meta(_ u: URL) -> [String: Any]? {
        guard let h = try? FileHandle(forReadingFrom: u) else { return nil }
        defer { try? h.close() }
        let d = (try? h.read(upToCount: 512 * 1024)) ?? Data()
        guard let line = d.split(separator: 0x0A, maxSplits: 1).first,
              let j = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              j["type"] as? String == "session_meta" else { return nil }
        return j["payload"] as? [String: Any]
    }
    private static func recordedFolder(_ u: URL) -> String? { meta(u)?["cwd"] as? String }
    private static func recordedID(_ u: URL) -> String? { (meta(u)?["id"] as? String).flatMap { UUID(uuidString: $0) != nil ? $0 : nil } }
}
