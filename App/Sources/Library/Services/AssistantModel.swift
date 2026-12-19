import Foundation

/// The model and effort the chat asks Claude Code or Codex for (Settings > Assistant). "Default" is what the person set
/// in that program themselves (Claude Code's /model and effort in ~/.claude/settings.json, Codex's model and
/// model_reasoning_effort in ~/.codex/config.toml); esoji runs both without their settings files (the lockdown), so it
/// reads just these two values and passes them as flags. Nothing set there either: the program's own default.
enum AssistantModel {
    static let defaultsPrefix = "EsojiAssistantModel."

    /// Choices in Settings (value passed to the program, label). Codex's list comes from the program itself.
    static let claudeModels: [(id: String, label: String)] = [("opus", "Opus"), ("sonnet", "Sonnet"), ("haiku", "Haiku"), ("fable", "Fable")]
    /// Effort levels both programs take. (Codex's "ultra" hands work to sub-agents, which esoji turns off.)
    static let efforts = ["low", "medium", "high", "xhigh", "max"]

    static func modelKey(_ p: AssistantProvider) -> String { defaultsPrefix + p.rawValue + ".model" }
    static func effortKey(_ p: AssistantProvider) -> String { defaultsPrefix + p.rawValue + ".effort" }

    /// The person's choice in Settings, or nil for Default.
    static func chosenModel(_ p: AssistantProvider) -> String? { clean(UserDefaults.standard.string(forKey: modelKey(p))) }
    static func chosenEffort(_ p: AssistantProvider) -> String? {
        clean(UserDefaults.standard.string(forKey: effortKey(p))).flatMap { efforts.contains($0) ? $0 : nil }
    }

    /// What the chat will ask for: the choice in Settings, else the program's own setting, else nil (its default).
    static func model(_ p: AssistantProvider) -> String? { chosenModel(p) ?? configured(p).model }
    static func effort(_ p: AssistantProvider) -> String? { chosenEffort(p) ?? configured(p).effort }

    /// Claude Code's flags for the chat.
    static func claudeArgs() -> [String] {
        var a: [String] = []
        if let m = model(.claude), safe(m) { a += ["--model", m] }
        if let e = effort(.claude) { a += ["--effort", e] }
        return a
    }

    /// Codex's flags for the chat (after the lockdown, before the prompt).
    static func codexArgs() -> [String] {
        var a: [String] = []
        if let m = model(.codex), safe(m) { a += ["-m", m] }
        if let e = effort(.codex) { a += ["-c", "model_reasoning_effort=\"\(e)\""] }
        return a
    }

    /// The caption under the chat: "Opus 5.5 · high". `reported` is the model the program said it used (Claude Code's
    /// first event); otherwise what was asked for, or "Default model".
    static func caption(_ p: AssistantProvider, reported: String?) -> String {
        let m = reported.map(pretty) ?? model(p).map(pretty) ?? "Default model"
        return [m, effort(p)].compactMap { $0 }.joined(separator: " · ")
    }

    /// "claude-opus-5-5" → "Opus 5.5", "opus" → "Opus", "gpt-6.1-sol" stays as it is.
    static func pretty(_ id: String) -> String {
        var s = id
        if s.hasPrefix("claude-") {
            s.removeFirst("claude-".count)
            s = s.replacingOccurrences(of: #"\[.*\]$"#, with: "", options: .regularExpression)       // "[1m]"
            s = s.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)       // a date
            let parts = s.split(separator: "-")
            guard let name = parts.first else { return id }
            let version = parts.dropFirst().joined(separator: ".")
            return name.prefix(1).uppercased() + name.dropFirst() + (version.isEmpty ? "" : " " + version)
        }
        if let c = claudeModels.first(where: { $0.id == s }) { return c.label }
        return s
    }

    /// Only a model name, never something that could read as another option.
    static func safe(_ m: String) -> Bool { m.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:\[\]/-]*$"#, options: .regularExpression) != nil }

    private static func clean(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty, s != "default" else { return nil }
        return s
    }

    // MARK: The program's own settings

    /// The model and effort the person set in Claude Code or Codex itself.
    static func configured(_ p: AssistantProvider) -> (model: String?, effort: String?) {
        switch p {
        case .claude: return claudeConfigured(claudeSettings)
        case .codex: return codexConfigured(codexConfig)
        default: return (nil, nil)
        }
    }

    private static var home: URL { URL(fileURLWithPath: NSHomeDirectory()) }
    private static var claudeSettings: URL {
        let env = ProcessInfo.processInfo.environment
        return (env["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude"))
            .appendingPathComponent("settings.json")
    }
    private static var codexConfig: URL {
        (ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex"))
            .appendingPathComponent("config.toml")
    }

    static func claudeConfigured(_ url: URL) -> (model: String?, effort: String?) {
        guard let d = try? Data(contentsOf: url), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return (nil, nil) }
        let m = clean(j["model"] as? String).flatMap { safe($0) ? $0 : nil }
        let e = clean(j["effortLevel"] as? String).flatMap { efforts.contains($0) ? $0 : nil }
        return (m, e)
    }

    /// Top-level `model` and `model_reasoning_effort` in Codex's config.toml (before any [table]). A model for another
    /// provider (model_provider) isn't one Codex can use without that config, so it's left out.
    static func codexConfigured(_ url: URL) -> (model: String?, effort: String?) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return (nil, nil) }
        var values: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
            guard v.count >= 2, v.first == "\"" || v.first == "'", v.last == v.first else { continue }
            values[key] = String(v.dropFirst().dropLast())
        }
        if let prov = values["model_provider"], prov != "openai" { return (nil, clean(values["model_reasoning_effort"]).flatMap { efforts.contains($0) ? $0 : nil }) }
        let m = clean(values["model"]).flatMap { safe($0) ? $0 : nil }
        let e = clean(values["model_reasoning_effort"]).flatMap { efforts.contains($0) ? $0 : nil }
        return (m, e)
    }

    /// Codex's models, from `codex debug models` (the ones it lists, not hidden ones). Empty when it can't say.
    static func codexModels(_ codex: String) async -> [String] {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: codex)
            p.arguments = ["debug", "models"]
            p.environment = Subprocess.codexEnvironment()
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            p.standardInput = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return [] }
            let d = out.fileHandleForReading.readDataToEndOfFile()      // large: read it all before waiting
            p.waitUntilExit()
            let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            return (j?["models"] as? [[String: Any]] ?? []).compactMap { m -> String? in
                guard m["visibility"] as? String != "hide", let s = m["slug"] as? String, safe(s) else { return nil }
                return s
            }
        }.value
    }
}
