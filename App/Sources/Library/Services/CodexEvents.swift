import Foundation

/// Turns `codex exec --json` output, one JSON event per line, into the chat's messages: the same trace Claude Code's
/// stream gives (replies, thinking, tool steps with what they were asked and what came back, failures).
/// Codex sends no partial text and no durations: a reply or a thought arrives whole when it's done, and how long a
/// step took is timed here, from the events' arrival.
///
///   thread.started {thread_id}            → .thread (the conversation's id, for resuming and deleting)
///   item.started mcp_tool_call            → a running tool step (item.id is its tool-use id)
///   item.completed mcp_tool_call          → that step done, or failed (status "failed" or an error), with its result
///   item.completed agent_message {text}   → a reply
///   item.completed reasoning {text}       → a finished thinking step, its summary as the output
///   item.completed error {message}        → a quiet note (Codex goes on)
///   item.* command_execution, file_change, web_search → a step named after it (esoji turns these off; shown if seen)
///   turn.completed {usage}                → .finished
///   turn.failed {error}                   → .failed (the reason)
///   error {message}                       → remembered only: Codex retries ("Reconnecting… 2/5"); fatal ones end
///                                           in turn.failed or a non-zero exit, where the last one is shown
struct CodexEvents {
    enum Effect: Equatable {
        case thread(String)
        case toolDone(Int)            // index of the step that just finished
        case finished(Usage?)
        case failed(String)
    }

    struct Usage: Equatable {
        var input = 0, cached = 0, output = 0, reasoning = 0
    }

    private(set) var hadSteps = false
    private(set) var lastError: String?
    private var lastEvent: Date

    init(now: Date = Date()) { lastEvent = now }

    mutating func handle(_ line: String, messages: inout [ChatMessage], now: Date = Date()) -> [Effect] {
        guard let d = line.data(using: .utf8), let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [] }
        defer { lastEvent = now }
        switch e["type"] as? String {
        case "thread.started":
            return (e["thread_id"] as? String).map { [.thread($0)] } ?? []
        case "item.started":
            guard let item = e["item"] as? [String: Any] else { return [] }
            started(item, &messages, now)
            return []
        case "item.completed":
            guard let item = e["item"] as? [String: Any] else { return [] }
            return completed(item, &messages, now)
        case "turn.completed":
            let u = e["usage"] as? [String: Any]
            return [.finished(u.map { Usage(input: $0["input_tokens"] as? Int ?? 0, cached: $0["cached_input_tokens"] as? Int ?? 0,
                                            output: $0["output_tokens"] as? Int ?? 0, reasoning: $0["reasoning_output_tokens"] as? Int ?? 0) })]
        case "turn.failed":
            let m = Self.message(e["error"]) ?? lastError ?? "Codex couldn't finish this request."
            return [.failed(m)]
        case "error":
            lastError = Self.message(e) ?? lastError
            return []
        default:
            return []
        }
    }

    /// Tool steps start running; other kinds show once they're done.
    private mutating func started(_ item: [String: Any], _ messages: inout [ChatMessage], _ now: Date) {
        guard let kind = item["type"] as? String, Self.stepKinds.contains(kind) else { return }
        let id = item["id"] as? String
        guard !messages.contains(where: { $0.toolUseID != nil && $0.toolUseID == id }) else { return }
        hadSteps = true
        let (name, input) = Self.tool(item)
        messages.append(.init(role: .tool, text: ChatText.step(name, input, .running), status: .running, started: now,
                              toolUseID: id, toolName: name, input: ChatText.lines(input)))
    }

    private mutating func completed(_ item: [String: Any], _ messages: inout [ChatMessage], _ now: Date) -> [Effect] {
        switch item["type"] as? String {
        case "agent_message":
            let t = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { messages.append(.init(role: .assistant, text: t)) }
            return []
        case "reasoning":
            hadSteps = true
            let secs = now.timeIntervalSince(lastEvent)
            let t = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            messages.append(.init(role: .thinking, text: ChatText.thought(secs), status: .done, started: lastEvent, seconds: secs,
                                  output: t.isEmpty ? [] : [t]))
            return []
        case "error":
            if let m = Self.message(item) { messages.append(.init(role: .marker, text: m)) }
            return []
        case let kind? where Self.stepKinds.contains(kind):
            let id = item["id"] as? String
            if !messages.contains(where: { $0.toolUseID != nil && $0.toolUseID == id }) { started(item, &messages, lastEvent) }
            guard let i = messages.lastIndex(where: { $0.toolUseID != nil && $0.toolUseID == id }) else { return [] }
            let (name, input) = Self.tool(item)
            let error = Self.message(item["error"])
            let failed = item["status"] as? String == "failed" || error != nil
            let content = (item["result"] as? [String: Any])?["content"] ?? item["aggregated_output"]
            messages[i].status = failed ? .failed : .done
            messages[i].seconds = messages[i].started.map { now.timeIntervalSince($0) }
            messages[i].text = ChatText.step(name, input, failed ? .failed : .done)
            messages[i].detail = failed ? nil : ChatText.resultSummary(content)    // the title already says it failed
            let out = ChatText.resultLines(content)
            messages[i].output = out.isEmpty ? (error.map { [$0] } ?? []) : out
            return [.toolDone(i)]
        default:
            return []
        }
    }

    /// Item kinds that show as steps: esoji's tools, and anything Codex could do on its own (turned off, but shown).
    static let stepKinds: Set<String> = ["mcp_tool_call", "command_execution", "file_change", "web_search"]

    /// A step's name and input as ChatText words it: esoji's tools by their own name ("search").
    private static func tool(_ item: [String: Any]) -> (String, [String: Any]) {
        switch item["type"] as? String {
        case "mcp_tool_call":
            let args = item["arguments"] as? [String: Any] ?? [:]
            let name = item["tool"] as? String ?? ""
            return (item["server"] as? String == "library" ? name : "\(item["server"] as? String ?? "mcp") \(name)", args)
        case "command_execution": return ("command", ["command": item["command"] as? String ?? ""])
        case "file_change": return ("file change", ["changes": item["changes"] as? [Any] ?? []])
        case "web_search": return ("web search", ["query": item["query"] as? String ?? ""])
        default: return ("", [:])
        }
    }

    /// The message in an error: a string, or {"message": …}.
    static func message(_ x: Any?) -> String? {
        if let s = x as? String, !s.isEmpty { return s }
        if let d = x as? [String: Any], let m = d["message"] as? String, !m.isEmpty { return m }
        return nil
    }
}
