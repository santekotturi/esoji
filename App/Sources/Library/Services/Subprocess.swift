import Darwin
import Foundation

/// Runs a child process and delivers stdout line by line.
final class Subprocess: @unchecked Sendable {
    /// Every child still running, so the app can stop them all when it quits.
    nonisolated(unsafe) private static var live: [ObjectIdentifier: Subprocess] = [:]
    private static let liveLock = NSLock()
    static func stopAll() {
        let all = liveLock.withLock { Array(live.values) }
        all.forEach { $0.stop() }
    }

    /// Once set (erasing, quitting), no new child starts.
    nonisolated(unsafe) private static var refusing = false
    static var refusingNew: Bool { liveLock.withLock { refusing } }

    /// Stops every child and waits until each has exited (SIGTERM, then SIGKILL after `timeout`), so none can write
    /// a file after this returns. With `refuseNew`, nothing new starts afterwards. Call off the main thread.
    static func stopAllAndWait(refuseNew: Bool, timeout: TimeInterval = 3) {
        let all = liveLock.withLock { () -> [Subprocess] in
            if refuseNew { refusing = true }
            return Array(live.values)
        }
        all.forEach { $0.stop() }                 // each records its whole tree before signalling anything
        let deadline = Date().addingTimeInterval(timeout)
        for p in all { p.waitForExit(until: deadline) }
    }

    /// A process as it was when we saw it: a pid alone could be reused by something else by the time we signal it.
    struct Proc: Hashable {
        let pid: pid_t
        let start: UInt64
        static func of(_ pid: pid_t) -> Proc? {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return Proc(pid: pid, start: UInt64(info.pbi_start_tvsec) * 1_000_000 + UInt64(info.pbi_start_tvusec))
        }
        /// Still running, and still the same process.
        var alive: Bool { Proc.of(pid) == self }
        func signal(_ s: Int32) { if alive { kill(pid, s) } }
    }

    /// The child's tree as recorded when stopping began (and anything found under it since).
    private var stopping: (group: pid_t, tree: Set<Proc>)?

    let process = Process()
    private let out = Pipe(), err = Pipe(), input = Pipe()
    private var buffer = Data()
    private var errBuffer = Data()
    private let lock = NSLock()
    var onLine: ((String) -> Void)?
    var onExit: ((Int32, String) -> Void)?

    /// What `claude` may see of the app's environment: enough to find its login and reach Anthropic, nothing else.
    /// Started from a shell, the app inherits every token and socket in it (API keys, SSH agent), and claude would
    /// hand them all to the tool server. The worker's own claude calls use the same list (cloud.py, CLAUDE_ENV).
    static let claudeEnvKeys: Set<String> = ["HOME", "USER", "LOGNAME", "PATH", "SHELL", "LANG", "TMPDIR", "TERM",
                                             "CLAUDE_CONFIG_DIR", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
                                             "https_proxy", "http_proxy", "no_proxy", "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE"]
    static let claudeEnvPrefixes = ["LC_", "ANTHROPIC_"]   // ANTHROPIC_API_KEY when that's how the person signs in
    static func claudeEnvironment(_ all: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        all.filter { k, _ in claudeEnvKeys.contains(k) || claudeEnvPrefixes.contains { k.hasPrefix($0) } }
    }

    /// The same for `codex`: its login (CODEX_HOME, or OPENAI_API_KEY when that's how the person signs in) and the way
    /// to OpenAI. The worker's codex calls use the same list (cloud.py, CODEX_ENV).
    static let codexEnvKeys: Set<String> = ["HOME", "USER", "LOGNAME", "PATH", "SHELL", "LANG", "TMPDIR", "TERM",
                                            "CODEX_HOME", "CODEX_CA_CERTIFICATE", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
                                            "https_proxy", "http_proxy", "no_proxy", "SSL_CERT_FILE"]
    static let codexEnvPrefixes = ["LC_", "OPENAI_"]
    static func codexEnvironment(_ all: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = all.filter { k, _ in codexEnvKeys.contains(k) || codexEnvPrefixes.contains { k.hasPrefix($0) } }
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
        return env
    }

    /// What the chat's tool server sees when esoji starts it itself (the on-device chat, OnDeviceTools): who and where
    /// the user is, and the language. No login, token, proxy or socket of any kind: it has no network and needs none.
    static let toolServerEnvKeys: Set<String> = ["HOME", "USER", "LOGNAME", "LANG", "TMPDIR"]
    static func toolServerEnvironment(_ all: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        all.filter { k, _ in toolServerEnvKeys.contains(k) || k.hasPrefix("LC_") }
    }

    /// `onlyClaudeEnv` / `onlyCodexEnv` / `onlyToolServerEnv`: start from `claudeEnvironment()` / `codexEnvironment()` /
    /// `toolServerEnvironment()` instead of the app's whole environment.
    init(_ executable: String, _ args: [String], cwd: URL? = nil, env extra: [String: String] = [:], onlyClaudeEnv: Bool = false,
         onlyCodexEnv: Bool = false, onlyToolServerEnv: Bool = false, keepStdinOpen: Bool = false) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        if let cwd { process.currentDirectoryURL = cwd }
        var env = onlyClaudeEnv ? Self.claudeEnvironment() : onlyCodexEnv ? Self.codexEnvironment()
            : onlyToolServerEnv ? Self.toolServerEnvironment() : ProcessInfo.processInfo.environment
        env["PATH"] = ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", "/usr/bin", "/bin", env["PATH"] ?? ""].joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"
        env["TOKENIZERS_PARALLELISM"] = "false"
        for (k, v) in extra { env[k] = v }
        process.environment = env
        process.standardOutput = out
        process.standardError = err
        process.standardInput = keepStdinOpen ? input : FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in self?.consume(h.availableData) }
        err.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard let self, !d.isEmpty else { return }
            self.lock.withLock { self.errBuffer.append(d); if self.errBuffer.count > 20_000 { self.errBuffer = self.errBuffer.suffix(10_000) } }
        }
        process.terminationHandler = { [weak self] p in
            guard let self else { return }
            Self.liveLock.withLock { _ = Self.live.removeValue(forKey: ObjectIdentifier(self)) }
            self.out.fileHandleForReading.readabilityHandler = nil
            self.err.fileHandleForReading.readabilityHandler = nil
            self.consume(self.out.fileHandleForReading.readDataToEndOfFile())
            let tail = self.lock.withLock { String(data: self.errBuffer, encoding: .utf8) ?? "" }
            self.onExit?(p.terminationStatus, tail)
        }
    }

    private func consume(_ d: Data) {
        guard !d.isEmpty else { return }
        var lines: [String] = []
        lock.withLock {
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if let s = String(data: line, encoding: .utf8), !s.isEmpty { lines.append(s) }
            }
        }
        for l in lines { onLine?(l) }
    }

    /// Refusal, launch and registration happen under one lock, so nothing can start in the gap between
    /// stopAllAndWait taking its list and a new child registering.
    func start() throws {
        try Self.liveLock.withLock {
            if Self.refusing { throw CocoaError(.userCancelled) }
            try process.run()
            Self.live[ObjectIdentifier(self)] = self
        }
    }

    func send(_ line: String) {
        input.fileHandleForWriting.write((line + "\n").data(using: .utf8)!)
    }

    /// One line to the child's stdin; false when it can't take it (it exited). Never raises SIGPIPE in the app.
    @discardableResult
    func trySend(_ line: String) -> Bool {
        let h = input.fileHandleForWriting
        _ = fcntl(h.fileDescriptor, F_SETNOSIGPIPE, 1)
        return (try? h.write(contentsOf: Data((line + "\n").utf8))) != nil
    }

    /// SIGTERM to the child and everything it started (claude's tool server, uv's Python). The whole tree is recorded
    /// first, then signalled: the child leads its own process group (Foundation starts it that way), so one group
    /// signal also reaches descendants that were re-parented; anything recorded that left the group is signalled
    /// on its own. Returns at once; see stopAndWait.
    func stop() {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let tree = Set(([pid] + Self.descendants(of: pid)).compactMap(Proc.of))
        let group: pid_t = getpgid(pid) == pid ? pid : 0       // never the app's own group
        lock.withLock { stopping = (group, (stopping?.tree ?? []).union(tree)) }
        if group > 0 { killpg(group, SIGTERM) }
        for p in tree.sorted(by: { $0.pid > $1.pid }) where getpgid(p.pid) != group { p.signal(SIGTERM) }
        process.terminate()
    }

    /// Every process below `pid`, parents before children.
    static func descendants(of pid: pid_t) -> [pid_t] {
        var out: [pid_t] = [], queue = [pid]
        while let p = queue.popLast() {
            let n = proc_listchildpids(p, nil, 0)
            guard n > 0 else { continue }
            var buf = [pid_t](repeating: 0, count: Int(n) + 16)
            let got = buf.withUnsafeMutableBytes { proc_listchildpids(p, $0.baseAddress, Int32($0.count)) }
            let kids = buf.prefix(max(0, Int(got))).filter { $0 > 0 }
            out += kids
            queue += kids
            if out.count > 500 { break }
        }
        return out
    }

    /// Stops the child and returns only after it has exited. Call off the main thread.
    func stopAndWait(timeout: TimeInterval = 3) {
        stop()
        waitForExit(until: Date().addingTimeInterval(timeout))
    }

    /// Waits until the child, its process group and every process recorded in its tree have exited; at the deadline,
    /// SIGKILL to all of them, then waits for that too. Children started during shutdown are picked up on the way.
    private func waitForExit(until deadline: Date) {
        guard let (group, recorded) = lock.withLock({ stopping }) else {
            process.waitUntilExit()
            return
        }
        var tree = recorded
        func anyLeft() -> Bool {
            for p in tree where p.alive { tree.formUnion(Self.descendants(of: p.pid).compactMap(Proc.of)) }
            return process.isRunning || (group > 0 && killpg(group, 0) == 0) || tree.contains { $0.alive }
        }
        while anyLeft() && Date() < deadline { usleep(20_000) }
        if anyLeft() {
            if group > 0 { killpg(group, SIGKILL) }
            for p in tree { p.signal(SIGKILL) }
            let hard = Date().addingTimeInterval(2)
            while anyLeft() && Date() < hard {
                if group > 0 { killpg(group, SIGKILL) }
                for p in tree { p.signal(SIGKILL) }
                usleep(20_000)
            }
        }
        if process.isRunning { process.waitUntilExit() }
        lock.withLock { stopping = nil }
    }

    /// `uv run --project taste taste <args>`
    static func taste(_ args: [String], keepStdinOpen: Bool = false) -> Subprocess? {
        guard let uv = Paths.uv else { return nil }
        return Subprocess(uv, ["run"] + (Paths.bundledTaste != nil ? ["--frozen"] : []) + ["--project", Paths.tasteProject.path, "taste"] + args, cwd: Paths.tasteProject,
                          env: Paths.workerEnvironment, keepStdinOpen: keepStdinOpen)
    }
}
