import AppKit
import Observation

/// Is Claude Code (the `claude` command) on this Mac? The chat and "understand with Claude" need it; everything
/// else in esoji works without it. Looks in the usual install places, then asks a login shell (custom npm paths).
@MainActor
@Observable
final class ClaudeCode {
    static let shared = ClaudeCode()

    private(set) var path: String?
    private(set) var version: String?
    private(set) var checked = false
    private(set) var checking = false

    var installed: Bool { path != nil }

    static let installCommand = "curl -fsSL https://claude.ai/install.sh | bash"
    static let brewCommand = "brew install --cask claude-code"
    static let guide = URL(string: "https://code.claude.com/docs/en/setup")!

    init() { path = Self.quickFind() }

    private static func quickFind() -> String? {
        Paths.executable("claude", candidates: ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                                                "~/.claude/local/claude", "~/.npm-global/bin/claude", "~/.bun/bin/claude",
                                                "/opt/homebrew/Caskroom/claude-code/latest/claude"])
    }

    /// Re-checks (after the user installs it): known places first, then the user's own shell PATH.
    func check() async {
        checking = true
        defer { checking = false; checked = true }
        var found = Self.quickFind()
        if found == nil { found = await Self.run("/bin/zsh", ["-lic", "command -v claude"])?.split(separator: "\n").last.map(String.init) }
        if let f = found, !FileManager.default.isExecutableFile(atPath: f) { found = nil }
        path = found
        version = found == nil ? nil : await Self.run(found!, ["--version"])?.split(separator: "\n").first.map(String.init)
    }

    private static func run(_ exe: String, _ args: [String]) async -> String? {
        await withCheckedContinuation { c in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.terminationHandler = { _ in
                let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                c.resume(returning: (s?.isEmpty ?? true) ? nil : s)
            }
            do { try p.run() } catch { c.resume(returning: nil) }
        }
    }

    static func openTerminal() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
