import Foundation

/// One line of the chat. Claude's work between your message and its reply shows as a trace: `thinking` and `tool`
/// steps, each running, done or failed, with how long it took, what it was asked (input) and what came back
/// (output). `marker` is a quiet note in the flow ("Worked for 34s", "Compacted the conversation").
struct ChatMessage: Identifiable, Hashable {
    enum Role { case user, assistant, tool, thinking, marker, error }
    enum Status { case running, done, failed }
    let id = UUID()
    let role: Role
    var text: String
    var detail: String? = nil
    var undoStep: UUID? = nil      // a refinement of the suggestion set that can be undone
    var status: Status = .done
    var started: Date? = nil
    var seconds: Double? = nil
    var toolUseID: String? = nil
    var toolName: String? = nil
    var input: [String] = []       // the tool's goal: "text: sunset over mountain peaks"
    var output: [String] = []      // what came back, summarised (or thinking, when Claude shares it)

    var isStep: Bool { role == .tool || role == .thinking }
}

/// How the chat words its steps and numbers, whichever assistant did the work (ChatService, CodexEvents, ChatTrace).
enum ChatText {
    /// 52,400 → "52k", 1,000,000 → "1M".
    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? "\((Double(n) / 1_000_000).formatted(.number.precision(.fractionLength(0...1))))M"
            : n >= 1000 ? "\(n / 1000)k" : "\(n)"
    }

    /// "4s", "1m 12s"; under a second: "<1s".
    static func duration(_ seconds: Double?) -> String {
        guard let s = seconds else { return "" }
        if s < 1 { return "<1s" }
        let n = Int(s.rounded())
        return n < 60 ? "\(n)s" : "\(n / 60)m \(n % 60)s"
    }

    /// A reply without the follow-ups block it may end with (<followups> … </followups>).
    static func withoutFollowups(_ s: String) -> String {
        guard let r = s.range(of: "<followups>") else { return s }
        return String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func thought(_ seconds: Double?) -> String {
        guard let s = seconds, s >= 1 else { return "Thought briefly" }
        return "Thought for \(duration(s))"
    }

    /// A tool step's title, in the tense of its status: "Searching sunset…", "Searched sunset", "Couldn't search sunset".
    /// Done "show" steps read exactly "Showed “title”" (the chat panel matches it to reopen those photos).
    static func step(_ name: String, _ input: [String: Any], _ status: ChatMessage.Status) -> String {
        let title = (input["title"] as? String).map { "“\($0)”" }
        let (verb, running, done, object): (String, String, String, String) = switch name {
        case "search":
            ("Search", "Searching", "Searched", {
                let parts = ["text", "label", "person", "place", "date_from", "date_to"].compactMap { input[$0] as? String }
                return parts.isEmpty ? "the library" : parts.joined(separator: " · ")
            }())
        case "find_photos":
            ("Find", "Finding", "Found", {
                let parts = ["looks", "people", "places", "when"].flatMap { k -> [String] in
                    if let s = input[k] as? String { return [s] }
                    return (input[k] as? [Any])?.compactMap { $0 as? String } ?? []
                }
                return parts.isEmpty ? "photos" : parts.joined(separator: " · ")
            }())
        case "when": ("Work out", "Working out", "Worked out", (input["phrase"] as? String).map { "when “\($0)” was" } ?? "the dates")
        case "refine": ("Narrow", "Narrowing", "Narrowed", "the photos")
        case "more": ("Find", "Finding", "Found", "more photos")
        case "show": ("Show", "Showing", "Showed", title ?? "photos")
        case "describe": ("Look at", "Looking at", "Looked at", "details of \((input["uuids"] as? [Any])?.count ?? 0) photos")
        case "best_per_moment": ("Pick", "Picking", "Picked", "the best per moment")
        case "suggest_hearts": ("Find", "Finding", "Found", "photos worth a favorite")
        case "plan_album": ("Plan", "Planning", "Planned", "album " + (title ?? ""))
        case "plan_living_album": ("Plan", "Planning", "Planned", "living album " + (title ?? ""))
        case "plan_hearts": ("Plan", "Planning", "Planned", "favorites " + (title ?? ""))
        case "suggest_for_album": ("Find", "Finding", "Found", "photos to add")
        case "plan_add_to_album": ("Propose", "Proposing", "Proposed", "photos to add")
        case "album_context": ("Read", "Reading", "Read", "the album")
        case "library_stats": ("Check", "Checking", "Checked", "the library")
        default: ("Use", "Using", "Used", name.isEmpty ? "a tool" : name)
        }
        let o = object.trimmingCharacters(in: .whitespaces)
        return switch status {
        case .running: "\(running) \(o)…"
        case .done: "\(done) \(o)"
        case .failed: "Couldn't \(verb.lowercased()) \(o)"
        }
    }

    /// A tool's input as short "key: value" lines (lists as counts).
    static func lines(_ input: [String: Any]) -> [String] {
        input.keys.sorted().compactMap { k in
            switch input[k] {
            case let s as String: return "\(k): \(s.count > 120 ? String(s.prefix(120)) + "…" : s)"
            case let n as NSNumber: return "\(k): \(n)"
            case let a as [Any]: return "\(k): \(a.count) item\(a.count == 1 ? "" : "s")"
            default: return nil
            }
        }
    }

    /// Back from "key: value" lines, for re-titling a step once it's done (only strings matter there).
    static func parsedInput(_ lines: [String]) -> [String: Any] {
        var d: [String: Any] = [:]
        for l in lines {
            guard let r = l.range(of: ": ") else { continue }
            let k = String(l[..<r.lowerBound]), v = String(l[r.upperBound...])
            if let n = Int(v.split(separator: " ").first ?? ""), v.hasSuffix(" item") || v.hasSuffix(" items") {
                d[k] = Array(repeating: 0, count: n)          // a list, kept as its count
            } else { d[k] = v }
        }
        return d
    }

    private static func resultText(_ content: Any?) -> String? {
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] { return arr.compactMap { $0["text"] as? String }.joined() }
        return nil
    }

    /// What a tool returned, as up to 8 short lines: plain values, and lists as counts. Plain text (an error) as is.
    static func resultLines(_ content: Any?) -> [String] {
        guard let text = resultText(content) else { return [] }
        guard let d = text.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return text.isEmpty ? [] : [text.count > 300 ? String(text.prefix(300)) + "…" : text]
        }
        return Array(lines(j).prefix(8))
    }

    static func resultSummary(_ content: Any?) -> String? {
        let text: String? = {
            if let s = content as? String { return s }
            if let arr = content as? [[String: Any]] { return arr.compactMap { $0["text"] as? String }.joined() }
            return nil
        }()
        guard let text, let d = text.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        if let c = j["count"] as? Int { return "\(c) found" }
        if let s = j["shown"] as? Int { return "\(s) in the grid" }
        if let n = j["items"] as? Int { return "\(n) photos, ready to review" }
        return nil
    }
}

extension String {
    /// "Searching the library…" → "searching the library…"
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}
