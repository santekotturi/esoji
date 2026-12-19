import Foundation

/// esoji's own MCP client for the chat's tool server, used by the on-device chat (Apple Intelligence on this Mac,
/// OnDeviceChat.swift). It starts exactly the server Claude Code and Codex get: `taste mcp` inside the macOS sandbox
/// (AgentSandbox.toolServer(), sandbox.sb: no network, writes only to the index), with this conversation's key for its
/// handles (ESOJI_CONVERSATION) and nothing else of the app's environment. It talks JSON-RPC over the server's
/// stdin/stdout only: no sockets, no network. The tools only read the index and write proposals; nothing here can
/// change Photos. scripts/check-safety.sh checks that this is the only way the on-device chat reaches its tools.
final class ToolServerClient: @unchecked Sendable {
    struct ToolInfo: Sendable {
        let name: String
        let description: String
    }

    enum Problem: LocalizedError {
        case sandbox(AgentSandbox.Failure)
        case exited(String)
        case timedOut(String)
        case server(String)

        var errorDescription: String? {
            switch self {
            case .sandbox(let f): f.message
            case .exited(let tail): "esoji's tool server stopped" + (tail.isEmpty ? "." : ": \(tail.suffix(200))")
            case .timedOut(let what): "esoji's tool server took too long to \(what)."
            case .server(let m): m
            }
        }
    }

    private let process: Subprocess
    private let lock = NSLock()
    private var nextID = 1
    private var waiting: [Int: CheckedContinuation<Data, Error>] = [:]
    private var exitTail: String?
    private(set) var tools: [ToolInfo] = []

    /// The sandboxed tool server for one conversation. `env` is what the chat gives every tool server (the index,
    /// ESOJI_CONVERSATION; ChatService.toolServerEnv); this adds ESOJI_ASSISTANT=apple, which with the person's choice
    /// of Apple Intelligence (cloud.json) lets the server answer without cloud consent and with real names
    /// (cloud.on_device_chat): what it returns stays on this Mac. Fails closed when the sandbox can't be set up.
    static func launch(env: [String: String]) -> Result<ToolServerClient, Problem> {
        switch AgentSandbox.toolServer() {
        case .failure(let f): return .failure(.sandbox(f))
        case .success(let server):
            var e = env
            e["ESOJI_ASSISTANT"] = "apple"
            let p = Subprocess(server.command, server.args, env: e, onlyToolServerEnv: true, keepStdinOpen: true)
            return .success(ToolServerClient(p))
        }
    }

    private init(_ p: Subprocess) {
        process = p
        p.onLine = { [weak self] line in self?.received(line) }
        p.onExit = { [weak self] code, tail in self?.exited(code, tail) }
    }

    /// Starts the server and lists its tools (MCP initialize, initialized, tools/list).
    func start() async throws {
        do { try process.start() } catch { throw Problem.exited(error.localizedDescription) }
        _ = try await request("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                                              "clientInfo": ["name": "esoji-on-device", "version": "1"]], timeout: 90, what: "start")
        notify("notifications/initialized")
        let r = try await request("tools/list", [:], timeout: 30, what: "list its tools")
        tools = ((r["tools"] as? [[String: Any]]) ?? []).compactMap { t in
            (t["name"] as? String).map { ToolInfo(name: $0, description: (t["description"] as? String) ?? "") }
        }
    }

    /// One tool call: the text it returned and whether the server marked it an error.
    func call(_ name: String, arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let r = try await request("tools/call", ["name": name, "arguments": arguments], timeout: 300, what: "answer")
        let text = ((r["content"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined()
        return (text, r["isError"] as? Bool == true)
    }

    /// Stops the server (and waits, so it has exited before anything that follows). Call off the main thread.
    func close() {
        process.stopAndWait()
    }

    // MARK: - JSON-RPC over stdio

    private func request(_ method: String, _ params: [String: Any], timeout: TimeInterval, what: String) async throws -> [String: Any] {
        let id = lock.withLock { () -> Int in defer { nextID += 1 }; return nextID }
        let msg: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        guard let d = try? JSONSerialization.data(withJSONObject: msg), let line = String(data: d, encoding: .utf8) else {
            throw Problem.server("esoji couldn't write that tool call.")
        }
        let reply: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
                let gone: String? = lock.withLock {
                    if exitTail == nil { waiting[id] = c }
                    return exitTail
                }
                if let gone { c.resume(throwing: Problem.exited(gone)); return }
                if !process.trySend(line) { resume(id, with: .failure(Problem.exited(""))); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.resume(id, with: .failure(Problem.timedOut(what)))
                }
            }
        } onCancel: {
            resume(id, with: .failure(CancellationError()))
        }
        guard let j = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { throw Problem.server("The tool server's answer couldn't be read.") }
        if let e = j["error"] as? [String: Any] { throw Problem.server((e["message"] as? String) ?? "The tool failed.") }
        return (j["result"] as? [String: Any]) ?? [:]
    }

    private func notify(_ method: String) {
        process.trySend(#"{"jsonrpc":"2.0","method":"\#(method)"}"#)
    }

    private func resume(_ id: Int, with result: Result<Data, Error>) {
        guard let c = lock.withLock({ waiting.removeValue(forKey: id) }) else { return }
        c.resume(with: result)
    }

    private func received(_ line: String) {
        guard let d = line.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        if let method = j["method"] as? String {      // the server asking something (ping); notifications need no answer
            guard let id = j["id"] else { return }
            let idJSON = (try? JSONSerialization.data(withJSONObject: [id], options: .fragmentsAllowed))
                .flatMap { String(data: $0, encoding: .utf8) }.map { String($0.dropFirst().dropLast()) } ?? "null"
            process.trySend(method == "ping" ? #"{"jsonrpc":"2.0","id":\#(idJSON),"result":{}}"#
                            : #"{"jsonrpc":"2.0","id":\#(idJSON),"error":{"code":-32601,"message":"not supported"}}"#)
            return
        }
        if let id = j["id"] as? Int { resume(id, with: .success(d)) }
    }

    private func exited(_ code: Int32, _ tail: String) {
        let pending = lock.withLock { () -> [CheckedContinuation<Data, Error>] in
            exitTail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            defer { waiting = [:] }
            return Array(waiting.values)
        }
        for c in pending { c.resume(throwing: Problem.exited(tail)) }
    }
}
