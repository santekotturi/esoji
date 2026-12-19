import Foundation

/// The chat's tool server (`taste mcp`) runs inside a macOS sandbox: no network, writes only to the index, no reading
/// private folders it has no use for. Claude proposes which tool to call; this decides what that code can touch.
/// The rules are in taste/src/taste/sandbox.sb, read from the signed app bundle in a release.
/// When the sandbox can't be set up, there is no tool server and the chat doesn't start (fail closed). The server
/// also checks at startup that it really is confined (mcp_server.py).
enum AgentSandbox {
    static let sandboxExec = "/usr/bin/sandbox-exec"

    /// The rules file: inside the app bundle in a release (read-only, signed), the checkout in a developer build.
    static var profileURL: URL {
        (Paths.bundledTaste ?? Paths.repo.appendingPathComponent("taste")).appendingPathComponent("src/taste/sandbox.sb")
    }

    /// The tool server's command and arguments, confined. Runs the worker's own environment directly (not `uv run`),
    /// so starting a chat never installs or downloads anything and the server needs no write access to uv's cache.
    /// A failure (with the reason to show) when it can't be confined.
    static func toolServer() -> Result<(command: String, args: [String]), Failure> {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: sandboxExec) else { return .failure(.noSandbox) }
        guard let profile = try? String(contentsOf: profileURL, encoding: .utf8), !profile.isEmpty else { return .failure(.noProfile) }
        let taste = Paths.tasteEnvironment.appendingPathComponent("bin/taste")
        guard fm.isExecutableFile(atPath: taste.path) else { return .failure(.notInstalled) }
        guard let home = real(NSHomeDirectory()), let support = real(Paths.support.path),
              let project = real(Paths.tasteProject.path), let tmp = real(fm.temporaryDirectory.path) else {
            return .failure(.noProfile)
        }
        let userTemp = tmp       // $TMPDIR only, not its parent (the per-user cache folder other apps share)
        return .success((sandboxExec, ["-p", profile, "-D", "HOME=\(home)", "-D", "SUPPORT=\(support)", "-D", "PROJECT=\(project)",
                                       "-D", "USERTMP=\(userTemp)", taste.path, "mcp"]))
    }

    enum Failure: Error {
        case noSandbox, noProfile, notInstalled
        var message: String {
            switch self {
            case .noSandbox: "esoji couldn't find macOS's sandbox, so it won't give the assistant access to your library."
            case .noProfile: "esoji couldn't read its sandbox rules, so it won't give the assistant access to your library."
            case .notInstalled: "The search worker isn't set up yet. Let esoji finish its first update, then ask again."
            }
        }
    }

    /// The path with every symlink resolved (/var → /private/var), as the sandbox compares real paths.
    private static func real(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }
}
