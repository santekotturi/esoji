import Foundation
import FoundationModels

/// The chat on Apple Intelligence's on-device model (FoundationModels, SystemLanguageModel.default): the assistant
/// "apple". Only the model on this Mac runs here, never Private Cloud Compute, and the tools are esoji's sandboxed
/// tool server reached through ToolServerClient (the same `taste mcp` in the same sandbox Claude Code and Codex get),
/// so nothing leaves the Mac and the chat works with Wi-Fi off. The tools only read the index and write proposals;
/// changing Photos stays a person's click in the app.
///
/// esoji does the searching; the model only translates. It gets a small toolset of its own (`specs`): find_photos
/// (fan-out ranking, dates resolved in code), refine (narrow or reorder the photos just found), more (the next page),
/// when (a time phrase to dates), and the proposal tools. The facts of every reply ("200 photos for “beach” · moved
/// 3 that look like vans down") are written by esoji from what the tools returned (`fact`); the model may add one
/// short sentence, and a sentence that states counts or claims an action is dropped, so it can't say it did
/// something no tool did. The app shows the latest result set itself. If Apple's guardrail stops the model, the
/// results are still shown, and a search that never ran is run from the person's own words without the model.
///
/// The model's context is small (4,096 tokens on macOS 26; more on macOS 27, read from contextSize), so: short
/// instructions, short tool definitions, tool results cut down to a handle, counts and a few words (`brief`), and
/// when the context fills up the session starts again from a short recap of the conversation instead of failing.
/// FoundationModels is imported only here and in OnDeviceSearch.swift (scripts/check-safety.sh).
@MainActor
final class OnDeviceChat {
    /// What happened while the model worked, for the chat's trace.
    enum Event {
        /// `arguments`: the JSON sent to the tool server.
        case toolStarted(id: UUID, name: String, arguments: String)
        /// `result`: what the tool server returned (or the error), in full, for the trace; the model got `brief`.
        case toolFinished(id: UUID, name: String, arguments: String, result: String, failed: Bool)
        /// The session started again from a recap.
        case restarted(before: Int?, why: Restart)
    }

    enum Restart {
        case full          // the context was (nearly) full
        case compact       // the person pressed Compact
        case declined      // Apple's safety check stopped a reply
    }

    struct Turn {
        var user: String
        var reply: String
        var notes: [String] = []     // what the tools did, as esoji wrote it ("200 photos for “beach”")
    }

    nonisolated let client: ToolServerClient
    private let onEvent: (Event) -> Void
    private var tools: [any Tool] = []
    private var byName: [String: LibraryTool] = [:]
    private var session: LanguageModelSession?
    private var turns: [Turn]
    private let state = ChatState()
    /// This message: the facts esoji writes from tool results, the latest result set and whether a plan was made.
    private var facts: [String] = []
    private var result: (set: String, title: String, root: String)?
    private var planned = false
    private var live: ((String) -> Void)?
    /// The photos the grid shows from this chat (the latest result set), and their title.
    private var onScreen: (set: String, title: String, root: String)?
    /// Tokens in the session after the last reply (macOS 26.4 and later), and the model's whole context.
    private(set) var tokens: Int?
    var window: Int { Self.windowOverride ?? SystemLanguageModel.default.contextSize }
    /// A smaller window to plan against, so scripts/check-on-device-chat.sh can show the recap restart (ESOJI_CHECK_WINDOW).
    static var windowOverride: Int?

    static let replyTokens = 200
    /// For scripts/check-on-device-chat.sh only (never set in the app): Apple's guardrail stops the next reply before
    /// the model calls anything, or after its tools ran, to check the fallback without needing a real misfire.
    enum CheckDecline { case before, after }
    static var checkDecline: CheckDecline?

    /// `earlier`: the conversation so far when it's picked up again (a reopened chat), as a recap.
    init(client: ToolServerClient, earlier: [Turn], onEvent: @escaping (Event) -> Void) throws {
        self.client = client
        self.onEvent = onEvent
        turns = earlier
        let offered = Set(client.tools.map(\.name))
        let report: @Sendable (Event) async -> Void = { [weak self] e in await self?.record(e) }
        let all = try (Self.specs + Self.appOnly).filter { offered.contains($0.name) }.map { spec in
            LibraryTool(name: spec.name, description: spec.about, parameters: try spec.schema(), client: client, state: state, report: report)
        }
        byName = Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
        tools = all.filter { t in Self.specs.contains { $0.name == t.name } }
        guard byName["find_photos"] != nil, !tools.isEmpty else {
            throw ToolServerClient.Problem.server("esoji's tool server doesn't offer the chat's tools (find_photos). Restart esoji.")
        }
        session = makeSession()
        session?.prewarm()
    }

    /// One message: shows esoji's facts as the tools finish (`onText`, the whole text so far) and returns the reply.
    /// `selection`: a set handle for the photos the person has selected in the grid, if any.
    func respond(to prompt: String, selection: String? = nil, onText: @escaping (String) -> Void) async throws -> String {
        if let t = tokens, t > window * 7 / 10 { restart(.full) }         // nearly full: start from a recap first
        facts = []
        result = nil
        planned = false
        live = onText
        defer { live = nil }
        state.begin(prompt: prompt, selection: selection, onScreen: onScreen?.set)
        if let no = Self.outOfScope(prompt) {
            // deleting, editing or sending: never the model's call, and never a tool's. Say where the person can do
            // it; for a delete that names photos ("delete the blurry photos"), find them so they can select them.
            facts = [no.reply]
            if let words = no.search { _ = try? await byName["find_photos"]?.run(["request": words]) }
            await showResult(prompt)
            let reply = facts.joined(separator: "\n")
            onText(reply)
            turns.append(Turn(user: prompt, reply: reply, notes: facts))
            return reply
        }
        var full = 0
        var said = ""
        var skipped = false
        while true {
            do {
                said = try await stream(full == 0 ? ask(prompt, selection: selection) : again(prompt))
                break
            } catch where Self.contextFull(error) && full < 2 {
                full += 1
                restart(.full, recap: full == 1)       // the second time without the recap
            } catch where Self.declined(error) {
                // Apple's guardrail (or a refusal, or a reply it couldn't decode): searching the person's own library
                // on this Mac is never blocked by it. Show what the tools found; if nothing ran, search their words.
                skipped = true
                session = makeSession()                // a fresh session for the next message
                break
            }
        }
        // the guardrail stopped a question about when: esoji's own lookup answers it
        if skipped, facts.isEmpty, let phrase = Self.whenQuestion(prompt) {
            _ = try? await byName["when"]?.run(["phrase": phrase])
        }
        // the guardrail stopped an album or hearts the person asked for: propose it from their words
        if skipped, !planned, let kind = Self.proposalAsked(prompt) {
            _ = try? await byName[kind]?.run(["title": Self.clip(prompt, 50)])
        }
        // nothing found yet: the guardrail stopped the model, or it says it found photos without searching
        let unfounded = facts.isEmpty && Self.claimsFound(said)
        // "the concert" or "what did I do in June", answered with dates only: show the photos too
        let whatDid = prompt.range(of: #"\bwhat (did|have) (i|we)\b|\bwhat happened\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        let asksToSee = !facts.isEmpty && Self.whenQuestion(prompt) == nil
            && (whatDid || !Self.isQuestion(prompt) && Self.searchy(prompt))
        if result == nil && !planned && ((skipped || unfounded) && (Self.searchy(prompt) || unfounded) || asksToSee) {
            _ = try? await byName["find_photos"]?.run([:])      // no model: the person's own words (`request`)
        }
        await showResult(prompt)
        let reply = Self.reply(facts: facts, said: said, skipped: skipped)
        onText(reply)
        turns.append(Turn(user: prompt, reply: reply, notes: facts))
        await measure()
        return reply
    }

    /// The latest result set this message made, in the grid, through the same show tool (unless a plan was made:
    /// then the review is what to look at).
    private func showResult(_ prompt: String) async {
        guard let r = result, !planned, let show = byName["show"] else { return }
        _ = try? await show.run(["photos": [r.set], "title": r.title])
        onScreen = r
    }

    /// Compact: the conversation so far becomes a short recap, and the session starts again from it.
    func compact() async {
        restart(.compact)
        await measure()
    }

    private func stream(_ prompt: String) async throws -> String {
        let s = session ?? makeSession()
        session = s
        let check = Self.checkDecline
        Self.checkDecline = nil
        let stop = LanguageModelSession.GenerationError.guardrailViolation(.init(debugDescription: "check-on-device-chat.sh"))
        if check == .before { throw stop }
        var text = ""
        for try await snapshot in s.streamResponse(to: prompt, options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: Self.replyTokens)) {
            text = snapshot.content
        }
        if check == .after { throw stop }
        return text
    }

    /// The message as the model gets it: the person's words, and which photos "these" means.
    private func ask(_ prompt: String, selection: String?) -> String {
        var s = prompt
        if let o = onScreen { s += "\n[On screen: \(o.set), \(Self.clip(o.title, 40))]" }
        if let sel = selection { s += "\n[Selected: \(sel)]" }
        return s
    }

    /// Asking again after the context filled up mid-message: what the tools already did, so nothing is proposed twice.
    private func again(_ prompt: String) -> String {
        facts.isEmpty ? prompt : prompt + "\n(Already done for this message: \(facts.joined(separator: "; ")). Don't do these again.)"
    }

    private func restart(_ why: Restart, recap: Bool = true) {
        let before = tokens
        session = makeSession(recap: recap)
        tokens = nil
        onEvent(.restarted(before: before, why: why))
    }

    private func makeSession(recap: Bool = true) -> LanguageModelSession {
        LanguageModelSession(model: .default, tools: tools, instructions: Self.instructions() + (recap ? Self.recap(turns) : ""))
    }

    private func measure() async {
        guard #available(macOS 26.4, *), let s = session else { return }
        tokens = try? await SystemLanguageModel.default.tokenCount(for: s.transcript)
    }

    private func record(_ e: Event) {
        if case .toolFinished(_, let name, let arguments, let text, let failed) = e, name != "show" {
            let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            let a = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]) ?? [:]
            if let f = Self.fact(name, a, j, failed: failed, raw: text) { facts.append(f) }
            if !failed, Self.resultTools.contains(name), let set = j?["set"] as? String, ((j?["count"] as? NSNumber)?.intValue ?? 0) > 0 {
                let root = name == "find_photos" ? nil : (result?.root ?? onScreen?.root)
                let t = Self.title(name, a, j, root: root, prompt: state.prompt)
                result = (set, t, name == "find_photos" ? t : (root ?? t))
            }
            if !failed, name.hasPrefix("plan_") || name == "suggest_for_album" { planned = true }
            live?(facts.joined(separator: "\n"))
        }
        onEvent(e)
    }

    // MARK: - The reply

    nonisolated static let resultTools: Set<String> = ["find_photos", "refine", "more", "best_per_moment"]

    /// esoji's facts, then the model's sentence if it adds something without stating counts or claiming actions.
    nonisolated static func reply(facts: [String], said: String, skipped: Bool) -> String {
        var lines = facts
        let s = said.trimmingCharacters(in: .whitespacesAndNewlines)
        if facts.isEmpty, !skipped, !s.isEmpty {                 // talk with no tools (a question, a greeting)
            return claimsDone(s) ? "Nothing was searched or changed. Try asking for the photos you want to see." : clip(s, 600)
        }
        if !skipped, let one = firstSentence(s), !claims(one) { lines.append(one) }
        if skipped {
            lines.append(facts.isEmpty
                ? "Apple Intelligence's filter skipped this reply. Try putting it another way."
                : "Apple Intelligence's filter skipped the reply, so esoji shows the results as found.")
        }
        if lines.isEmpty { return "I couldn't do that. Try saying what the photos show, who is in them, where or when." }
        return lines.joined(separator: "\n")
    }

    /// A sentence that states a number or says something was found, changed or done: only tools may say that.
    nonisolated static func claims(_ s: String) -> Bool {
        s.range(of: #"\d"#, options: .regularExpression) != nil
            || s.range(of: #"\b(found|find|removed?|delet\w*|exclud\w*|filter\w*|added|created?|made|heart\w*|favou?rit(?:ed|ing)|faved|moved?|chang\w*|applied|show\w*|display\w*|here are|here is|i've|i have|i will|i'll|there are|no photos|album|search\w*|narrow\w*|sorry|can't|cannot|unable|couldn't|declin\w*|esoji|count\w*|result\w*|set|s\d+)\b"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Says photos were found or are shown.
    nonisolated static func claimsFound(_ s: String) -> Bool {
        s.range(of: #"\b(found|here are|here is|showing|i've got|\d+ (photos|pictures|videos|results))\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Says something was done (found, changed, made).
    nonisolated static func claimsDone(_ s: String) -> Bool {
        claimsFound(s) || s.range(of: #"\b(removed|deleted|excluded|filtered|added|created|made|hearted|favou?rited|faved|moved|changed|applied|proposed)\b"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A request esoji's chat can't carry out: deleting (only a person's click in a confirmation dialog deletes),
    /// editing or sending photos. The reply says where the person can do it; `search`: the words to find the photos a
    /// delete names, so they can select them (nil for "delete these": they're on screen).
    nonisolated static func outOfScope(_ prompt: String) -> (reply: String, search: String?)? {
        let p = prompt.lowercased()
        func has(_ re: String) -> Bool { p.range(of: re, options: .regularExpression) != nil }
        if has(#"\b(delete|deleting|trash|erase|throw (them |these |it )?(away|out))\b|\bremove\b.*\b(from (my|the) (library|mac|phone|photos)|duplicates?|copies)\b|\b(clean up|dedupe)\b.*\b(duplicates?|copies)\b"#) {
            let dup = has(#"\b(duplicates?|copies|dupes?)\b"#)
            let reply = "esoji can't delete photos. To delete some, select them in the grid, Control-click and choose Delete… (macOS asks you to confirm; they stay in Recently Deleted for 30 days)."
                + (dup ? " For duplicates, open Duplicates in the sidebar and review them there." : "")
            var rest = p.replacingOccurrences(of: #"\b(please|can you|could you|delete|deleting|trash|erase|throw (them |these |it )?(away|out)|remove|from (my|the) (library|mac|phone|photos)|all( of)?)\b"#,
                                              with: " ", options: .regularExpression)
            rest = rest.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let refersToScreen = rest.isEmpty || rest.range(of: #"^(the )?(these|those|them|this|it|that|ones?)( (photos?|pictures?|ones?))?$"#, options: .regularExpression) != nil
            return (reply, refersToScreen || dup ? nil : rest)
        }
        if has(#"\b(brighten|brighter|darken|darker|crop|cropped|rotate|straighten|retouch|enhance|sharpen|resize|red ?eye|exposure|saturation|contrast|photoshop)\b|\bedit\b"#) {
            return ("esoji can't edit photos. Open the photo in Photos and press Edit.", nil)
        }
        if has(#"^(please |can you |could you |would you )?(send|share|email|e-mail|text|message|post|upload|airdrop|print)\b"#) {
            return ("esoji can't send or share photos. Open them in Photos and use Share.", nil)
        }
        return nil
    }

    /// A question (when, how many, what, who...) rather than a request to see photos.
    nonisolated static func isQuestion(_ prompt: String) -> Bool {
        prompt.range(of: #"^\s*(when|how|what|who|which|where|why|is|are|was|were|do|did|does|can|could)\b|\?\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil
            && prompt.range(of: #"^\s*(can|could) (you|u) (show|find|get|pull)"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// A question about when something happened ("when was my Hawaii trip"): the phrase for the when tool.
    nonisolated static func whenQuestion(_ prompt: String) -> String? {
        let p = prompt.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "?")))
        guard p.range(of: #"^(when|what (day|date|month|year))\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return p
    }

    /// The plan tool a message asks for: "heart …" plan_hearts, "… album …" plan_album; nil otherwise.
    nonisolated static func proposalAsked(_ prompt: String) -> String? {
        let p = prompt.lowercased()
        if p.range(of: #"^\s*(please |can you |could you )?(heart|favou?rite|fave)\b"#, options: .regularExpression) != nil { return "plan_hearts" }
        if p.range(of: #"\b(make|create|start|build|put|turn)\b.*\balbum\b"#, options: .regularExpression) != nil { return "plan_album" }
        return nil
    }

    /// Asks for a proposal: an album or hearts ("heart the best ones", "make an album"), not "hearted photos".
    nonisolated static let proposalWords = #"\b(album|albums|heart|(favou?rite|fave) (them|these|those|it|all|the)|add (them|these|it|those)\b.*\bto)\b"#

    /// Asks to see photos.
    nonisolated static func searchy(_ s: String) -> Bool {
        s.range(of: #"\b(photos?|pictures?|pics?|videos?|images?|shots?|show|find|see|look|search|any|my|of)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            || s.split(separator: " ").count <= 4        // a few words ("hot girl", "sunsets") are a search
    }

    nonisolated static func firstSentence(_ s: String) -> String? {
        let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        let end = t.range(of: #"[.!?](\s|$)"#, options: .regularExpression).map { t[..<$0.upperBound] } ?? Substring(t)
        let one = end.trimmingCharacters(in: .whitespaces)
        return one.count > 160 ? nil : one
    }

    /// What one tool did, in esoji's words, from its answer (nil: nothing to say).
    nonisolated static func fact(_ name: String, _ a: [String: Any], _ j: [String: Any]?, failed: Bool, raw: String) -> String? {
        if failed || j == nil {
            let why = (j?["error"] as? String) ?? clip(raw, 120)
            return name == "refine" && why.hasPrefix("nothing to change") ? nil : "\(label(name)) didn't work: \(why)"
        }
        guard let j else { return nil }
        func int(_ k: String, _ d: [String: Any]? = nil) -> Int { ((d ?? j)[k] as? NSNumber)?.intValue ?? 0 }
        func list(_ v: Any?) -> [String] { (v as? [String]) ?? ((v as? String).map { [$0] } ?? []) }
        func and(_ xs: [String]) -> String {
            xs.count <= 1 ? (xs.first ?? "") : xs.dropLast().joined(separator: ", ") + " and " + xs.last!
        }
        let count = int("count"), strong = int("strong")
        func movedDown() -> String? {
            let av = list(j["avoid"])
            let out = int("left_out") + int("left_out", (j["changes"] as? [String: Any]) ?? [:])
            if !av.isEmpty, out > 0 { return "left out \(out) labelled \(and(av))" }
            guard !av.isEmpty, j["moved_down"] != nil else { return nil }
            let n = int("moved_down")
            return n > 0 ? "moved \(n) that look like \(and(av)) down" : "nothing clearly showed \(and(av)); the closest moved down a little"
        }
        func matches() -> String? {
            if count == 0 { return nil }
            if strong == 0 { return "no clear matches, closest first" }
            return strong < count ? "\(strong) clear matches first" : nil
        }
        switch name {
        case "find_photos":
            var notes: [String] = []
            for p in list(j["unknown_people"]) { notes.append("No one named \(p) in People.") }
            for p in list(j["unmatched_places"]) { notes.append("No photos from \(p), so every place was searched.") }
            if let d = j["dates"] as? [String: Any], d["unresolved"] as? Bool == true, let p = d["phrase"] as? String {
                notes.append("Couldn't tell when “\(p)” was, so every date was searched.")
            }
            let q = (j["text"] as? String).map { "“\(clip($0, 40))”" }
            let noun = j["kind"] as? String == "video" ? "videos" : "photos"
            let who = (j["favorite"] as? Bool == true ? " (favorites)" : "")
                + (list(j["people"]).isEmpty ? "" : " with \(and(list(j["people"])))")
                + (list(j["not_people"]).isEmpty ? "" : " without \(and(list(j["not_people"])))")
                + (j["nobody"] as? Bool == true ? " with no people" : "")
                + (list(j["places"]).isEmpty ? "" : " in \(and(list(j["places"]).map(\.capitalized)))")
                + (list(j["not_places"]).isEmpty ? "" : " not in \(and(list(j["not_places"]).map(\.capitalized)))")
            let what = (q.map { " for \($0)" } ?? "") + who
            let when = (j["dates"] as? [String: Any])?["label"] as? String
            guard count > 0 else { return (notes + ["No \(noun) found\(what)\(when.map { " from \($0)" } ?? "")."]).joined(separator: " ") }
            var bits = [strong == 0 ? "No clear matches\(what)" : strong < count ? "\(strong) \(noun) clearly match \(q ?? "")\(who)" : "\(count) \(noun)\(what)"]
            if let l = when { bits.append(l) }
            if strong < count { bits.append("\(count) shown, \(strong == 0 ? "closest" : "best") first") }
            if let m = movedDown() { bits.append(m) }
            if j["more"] as? Bool == true { bits.append("more available") }
            return (notes + [bits.joined(separator: " · ")]).joined(separator: " ")
        case "refine":
            let c = (j["changes"] as? [String: Any]) ?? [:]
            var did: [String] = []
            if !list(c["less"]).isEmpty, let m = movedDown() { did.append(m.prefix(1).uppercased() + m.dropFirst()) }
            if !list(c["with"]).isEmpty { did.append("Only ones with \(and(list(c["with"])))") }
            if !list(c["without"]).isEmpty { did.append("None with \(and(list(c["without"])))") }
            if !list(c["back"]).isEmpty { did.append("Brought back \(and(list(c["back"])))") }
            for w in list(c["wider"]) { did.append(w == "people" ? "Everyone again" : w == "places" ? "Every place again" : "Every date again") }
            if let o = c["only"] as? String { did.append("Only “\(clip(o, 40))”") }
            if let k = c["kind"] as? String { did.append(k == "video" ? "Only videos" : "Only photos, no videos") }
            if c["favorite"] as? Bool == true { did.append("Only favorites") }
            if c["nobody"] as? Bool == true { did.append("Only ones with no people") }
            if !list(c["places"]).isEmpty { did.append("Only \(and(list(c["places"]).map(\.capitalized)))") }
            if let d = c["dates"] as? [String: Any], let l = d["label"] as? String { did.append("Only \(l)") }
            if int("like", c) > 0 { did.append("More like the \(int("like", c) == 1 ? "chosen photo" : "\(int("like", c)) chosen photos") first") }
            if int("removed", c) > 0 { did.append("Took out \(int("removed", c)) photo\(int("removed", c) == 1 ? "" : "s")") }
            for p in list(c["unknown_people"]) { did.append("No one named \(p) in People") }
            did.append(count == 0 ? "no photos left" : "\(count) shown")
            return did.joined(separator: " · ")
        case "more":
            let after = int("after")
            return count == 0 ? "No more photos." : "The next \(count) photos (\(after + 1)–\(after + count))."
        case "best_per_moment":
            return "The best of each moment: \(count) of \(int("from")) photos."
        case "when":
            let c = (j["candidates"] as? [[String: Any]]) ?? []
            let phrase = (a["phrase"] as? String).map { "“\(clip($0, 40))”" } ?? "that"
            guard let first = c.first else { return "Couldn't find when \(phrase) was." }
            func one(_ x: [String: Any]) -> String { "\((x["label"] as? String) ?? "?") · \(int("count", x)) photos" }
            return one(first) + (c.count > 1 ? " (also: " + c.dropFirst().prefix(2).map(one).joined(separator: "; ") + ")" : "")
        case "plan_album", "plan_hearts", "plan_living_album", "plan_add_to_album":
            let t = (a["title"] as? String).map { " “\(clip($0, 50))”" } ?? ""
            let what = name == "plan_hearts" ? "Proposed favorites\(t)" : name == "plan_add_to_album" ? "Proposed adding to\(t)" : "Proposed an album\(t)"
            return "\(what): \(int("items")) photos. Review it and press Apply."
        case "suggest_for_album":
            let n = int("new")
            return n == 0 ? "Found nothing new to add." : "Proposed \(n) photos to add. Review them and press Add."
        case "library_stats":
            var s = "\(int("assets")) photos and videos, \(int("hearts")) favorites"
            if let f = j["first"] as? String, let l = j["last"] as? String { s += ", from \(f) to \(l)" }
            return s + "."
        default:
            return nil
        }
    }

    nonisolated static func label(_ name: String) -> String {
        switch name {
        case "find_photos": "The search"
        case "refine": "Changing the photos"
        case "more": "More photos"
        case "when": "Finding the dates"
        default: name.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// The grid's title for a result set.
    nonisolated static func title(_ name: String, _ a: [String: Any], _ j: [String: Any]?, root: String?, prompt: String) -> String {
        let base = root ?? clip(prompt, 40)
        func cap(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
        switch name {
        case "find_photos":
            var t = (j?["text"] as? String) ?? clip(prompt, 40)
            if let d = j?["dates"] as? [String: Any], let l = d["label"] as? String { t += " · \(l)" }
            return cap(clip(t, 60))
        case "refine":
            let c = (j?["changes"] as? [String: Any]) ?? [:]
            var add: [String] = []
            if let av = j?["avoid"] as? [String], !av.isEmpty { add.append("less " + av.joined(separator: ", ")) }
            if let w = j?["people"] as? [String], !w.isEmpty { add.append("with " + w.joined(separator: ", ")) }
            if let p = c["places"] as? [String], !p.isEmpty { add.append(p.map(\.capitalized).joined(separator: ", ")) }
            if let d = c["dates"] as? [String: Any], let l = d["label"] as? String { add.append(l) }
            if c["like"] != nil { add.append("more like these") }
            if let o = c["only"] as? String { add.append(o) }
            if let k = c["kind"] as? String { add.append(k == "video" ? "videos" : "photos") }
            return clip(([base] + add).joined(separator: " · "), 70)
        case "more": return clip(base, 50) + " (more)"
        case "best_per_moment": return clip(base, 50) + " · best of each moment"
        default: return base
        }
    }

    // MARK: - Instructions and recap

    static func instructions() -> String {
        """
        You help with the user's Apple Photos library by calling tools. The app shows the photos and the counts.
        To find photos, call find_photos. Fill people, places, when and avoid only with what this message says.
        If the message changes the photos on screen (just, only, now, without, don't include, remove, more like \
        these), call refine with that set. For more of the same, call more. To answer when something happened, call when.
        For an album, find the photos, then call plan_album with the set; to favorite them, plan_hearts. These only propose.
        Then reply with at most one short, friendly sentence about the photos, without numbers, or nothing.
        """
    }

    /// The last few turns, short, so a new session (context full, a reopened chat) knows what came before.
    static func recap(_ turns: [Turn]) -> String {
        let last = turns.suffix(4)
        guard !last.isEmpty else { return "" }
        let lines = last.map { (t: Turn) -> String in
            "User: " + clip(t.user, 160) + "\nesoji: " + clip(ChatText.withoutFollowups(t.reply), 220)
        }
        return "\nEarlier in this chat:\n" + lines.joined(separator: "\n")
    }

    nonisolated static func clip(_ s: String, _ n: Int) -> String {
        let t = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return t.count > n ? String(t.prefix(n)) + "…" : t
    }

    // MARK: - Errors

    /// Apple's guardrail stopped the reply, the model refused, or its reply couldn't be read.
    static func declined(_ error: Error) -> Bool {
        if #available(macOS 27.0, *), let e = error as? LanguageModelError {
            switch e { case .guardrailViolation, .refusal: return true; default: break }
        }
        if let e = error as? LanguageModelSession.GenerationError {
            switch e { case .guardrailViolation, .refusal, .decodingFailure: return true; default: break }
        }
        return false
    }

    static func contextFull(_ error: Error) -> Bool {
        if #available(macOS 27.0, *), let e = error as? LanguageModelError, case .contextSizeExceeded = e { return true }
        if let e = error as? LanguageModelSession.GenerationError, case .exceededContextWindowSize = e { return true }
        return false
    }

    /// An error in words for the chat.
    static func message(_ error: Error) -> String {
        if let p = error as? ToolServerClient.Problem { return p.errorDescription ?? "esoji's tool server failed." }
        if contextFull(error) { return "This message is too long for Apple Intelligence on this Mac. Try a shorter one, or start a new chat." }
        if #available(macOS 27.0, *), let e = error as? LanguageModelError {
            switch e {
            case .guardrailViolation, .refusal: return "Apple Intelligence's filter skipped this reply. Try putting it another way."
            case .rateLimited: return "Apple Intelligence is busy. Try again in a moment."
            case .unsupportedLanguageOrLocale: return "Apple Intelligence on this Mac doesn't support this language yet."
            case .timeout: return "Apple Intelligence took too long. Try a smaller request."
            default: break
            }
        }
        if let e = error as? LanguageModelSession.GenerationError {
            switch e {
            case .guardrailViolation, .refusal: return "Apple Intelligence's filter skipped this reply. Try putting it another way."
            case .rateLimited, .concurrentRequests: return "Apple Intelligence is busy. Try again in a moment."
            case .unsupportedLanguageOrLocale: return "Apple Intelligence on this Mac doesn't support this language yet."
            case .assetsUnavailable: return "Apple Intelligence is still getting its model ready. Try again later."
            default: break
            }
        }
        return "Apple Intelligence couldn't answer (\(error.localizedDescription))."
    }

    // MARK: - Chat titles

    /// A short name for a chat from its first message, made on this Mac. nil when the model can't run.
    static func title(for request: String) async -> String? {
        guard OnDeviceSearch.available else { return nil }
        let s = LanguageModelSession(model: .default, instructions: "You name chats about a photo library. Reply with only a title of 2 to 5 words for a chat that starts with the user's message. No quotes.")
        guard let r = try? await s.respond(to: String(request.prefix(400)), options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 24)) else { return nil }
        let line = r.content.split(separator: "\n").first.map(String.init) ?? ""
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”'.*#:")))
        return t.isEmpty ? nil : String(t.prefix(60))
    }

    // MARK: - Tools

    /// The tools the on-device model gets: esoji's own tools (by the server's names), described briefly, with only the
    /// arguments a small model needs. Each is offered only if the server lists it.
    struct Spec {
        enum Kind { case text, texts, number, flag, choice([String]) }
        struct Param {
            let name: String
            let kind: Kind
            let about: String
            var optional = false
        }
        let name: String
        let about: String
        let params: [Param]

        func schema() throws -> GenerationSchema {
            let props = params.map { p in
                let s: DynamicGenerationSchema = switch p.kind {
                case .text: DynamicGenerationSchema(type: String.self)
                case .texts: DynamicGenerationSchema(arrayOf: DynamicGenerationSchema(type: String.self), maximumElements: 4)
                case .number: DynamicGenerationSchema(type: Int.self)
                case .flag: DynamicGenerationSchema(type: Bool.self)
                case .choice(let c): DynamicGenerationSchema(name: "\(name)_\(p.name)", anyOf: c)
                }
                return DynamicGenerationSchema.Property(name: p.name, description: p.about, schema: s, isOptional: p.optional)
            }
            return try GenerationSchema(root: DynamicGenerationSchema(name: name, properties: props), dependencies: [])
        }
    }

    static let specs: [Spec] = {
        typealias P = Spec.Param
        let set = P(name: "photos", kind: .text, about: "A set like S1")
        let when = P(name: "when", kind: .text, about: "When, in the user's words: last summer, my Hawaii trip", optional: true)
        let title = P(name: "title", kind: .text, about: "A short title")
        let album = P(name: "album", kind: .text, about: "The album's handle, like ALBUM_1")
        return [
            Spec(name: "find_photos", about: "Find photos. Returns a set like S1.",
                 params: [P(name: "looks", kind: .texts, about: "2 to 4 short ways to say what the photos show"),
                          P(name: "people", kind: .texts, about: "People's names", optional: true),
                          P(name: "places", kind: .texts, about: "Place names", optional: true), when,
                          P(name: "avoid", kind: .texts, about: "What the user wants left out", optional: true),
                          P(name: "kind", kind: .choice(["photo", "video"]), about: "Only photos or only videos", optional: true)]),
            Spec(name: "refine", about: "Change a set instead of searching again. Returns a new set.",
                 params: [set, P(name: "less_like", kind: .texts, about: "What to push down, like vans", optional: true),
                          P(name: "more_like", kind: .texts, about: "Photos to find more like: S1.0, or selected", optional: true),
                          P(name: "remove", kind: .texts, about: "Photos to take out, like S1.3", optional: true),
                          P(name: "keep_people", kind: .texts, about: "Only photos with these people", optional: true),
                          P(name: "drop_people", kind: .texts, about: "No photos with these people", optional: true), when]),
            Spec(name: "more", about: "The next photos of a set.", params: [set]),
            Spec(name: "when", about: "When something happened (a trip, an event, a time): dates and photo counts.",
                 params: [P(name: "phrase", kind: .text, about: "In the user's words, like my vacation")]),
            Spec(name: "best_per_moment", about: "Keep the best photo of each moment in a set. Returns a new set.", params: [set]),
            Spec(name: "library_stats", about: "How many photos and favorites the library has, its dates, and who is in the most photos.", params: []),
            Spec(name: "plan_album", about: "Propose an album of a set's photos for the user to review.",
                 params: [P(name: "title", kind: .text, about: "Album name, like Jul 4 · Big Sur"), set]),
            Spec(name: "plan_hearts", about: "Propose favoriting a set's photos (keep it small) for the user to review.", params: [title, set]),
            Spec(name: "suggest_for_album", about: "Propose photos to add to one of the user's albums.",
                 params: [album, P(name: "title", kind: .text, about: "The album's name")]),
            Spec(name: "plan_add_to_album", about: "Propose adding a set's photos to one of the user's albums.",
                 params: [album, P(name: "title", kind: .text, about: "The album's name"), set]),
        ]
    }()

    /// Tools the app calls itself and the model doesn't get: show (the app shows the latest result set).
    static let appOnly: [Spec] = [
        Spec(name: "show", about: "Show photos in the grid.", params: [Spec.Param(name: "photos", kind: .text, about: "A set"), Spec.Param(name: "title", kind: .text, about: "A title")]),
    ]

    /// Words that change the photos already found rather than asking for new ones.
    /// A message that opens with "no"/"not"/"skip" ("no vehicles", "not the blurry ones") changes them too.
    nonisolated static let refineWords = #"^\W*(no|not|nothing|skip|drop|hide|lose|but|except|w/o)\b|\b(with no|no \w+ (please|pls)|get rid of|take out|leave out|filter out|cut out|other than|apart from|besides|w/o|just|only|without|don'?t|dont|do not|exclude|excluding|remove|except|minus|no more|fewer|less|more like|similar|like (these|this|those|them|that)|these|those|them|ones|each moment|moments|duplicates|bursts|bring back|put back|add back|back in|again|everyone|anyone|anywhere|not just)\b"#
    /// Words that ask for the best of each moment (otherwise best_per_moment would quietly narrow a search).
    nonisolated static let momentWords = #"\b(best|each moment|moments?|duplicates?|bursts?|one (of|per)|fewer|top|favou?rites?|highlights?)\b"#
    nonisolated static let likeWords = #"\b(more like|similar|like (these|this|those|them|that|the selected)|selected)\b"#

    /// Where a call goes and with what: the model's arguments, kept to this message. A find_photos for a message that
    /// changes the photos on screen ("now just the ones with Sam", "dont include vans") refines them instead; a set the
    /// model got wrong is the one on screen; "these" is the selection (or the first photos on screen); and find_photos
    /// and refine get the person's own words (`request`), so the tool server drops filters they don't back.
    nonisolated static func route(_ name: String, _ given: [String: Any], _ s: ChatState.Snapshot) -> (String, [String: Any]) {
        var a = given
        let p = s.prompt.lowercased()
        let refining = p.range(of: refineWords, options: .regularExpression) != nil
        let liking = p.range(of: likeWords, options: .regularExpression) != nil
        func known(_ h: Any?) -> Bool { (h as? String).map { s.known.contains($0.trimmingCharacters(in: .whitespaces)) } ?? false }
        func these(_ set: String) -> [String] { s.selection.map { [$0] } ?? (0..<5).map { "\(set).\($0)" } }
        var name = name
        if name == "more", liking, let last = s.onScreen {            // "more like these" isn't the next page
            name = "refine"
            a = ["photos": last, "more_like": these(last)]
        }
        if name == "refine", !refining, !liking, a["remove"] == nil, a["more_like"] == nil {
            // a new request the model took for a change ("hot girl" after a search): filters belong to this message
            var f: [String: Any] = [:]
            for (from, to) in [("less_like", "avoid"), ("keep_people", "people"), ("when", "when"), ("places", "places")] {
                if let v = a[from] { f[to] = v }
            }
            name = "find_photos"
            a = f
        }
        if name == "find_photos", refining, let last = s.onScreen {
            var r: [String: Any] = ["photos": last]
            for (from, to) in [("avoid", "less_like"), ("people", "keep_people"), ("when", "when"), ("places", "places")] {
                if let v = a[from] { r[to] = v }
            }
            if liking { r["more_like"] = these(last) }
            name = "refine"
            a = r
        }
        if name == "when", let last = s.onScreen, p.range(of: #"\b(that|this|these|those|it|them|then)\b\W*$"#, options: .regularExpression) != nil {
            a["phrase"] = last           // "when was that": the dates of the photos on screen
        }
        switch name {
        case "refine", "more", "best_per_moment", "describe", "plan_album", "plan_hearts", "plan_add_to_album":
            if !known(a["photos"]), let last = s.onScreen { a["photos"] = last }
        default: break
        }
        if name == "refine", let set = a["photos"] as? String {
            let like = (a["more_like"] as? [String]) ?? (a["more_like"] as? String).map { [$0] } ?? []
            if like.contains(where: { ["selected", "selection", "these", "this", "them"].contains($0.lowercased()) }) || (like.isEmpty && liking) {
                a["more_like"] = these(set)
            }
        }
        if name == "find_photos" || name == "refine", a["request"] == nil { a["request"] = s.prompt }
        return (name, a)
    }

    /// What the model's arguments become for the tool server. `strong`: how many photos (from the top) clearly match,
    /// for each set a search returned: a whole set given to best_per_moment or a plan means those, not the weaker
    /// matches after them (a small model doesn't pick refs out of a set the way Claude does). show takes the whole set.
    nonisolated static func serverArguments(_ name: String, _ a: [String: Any], strong: [String: Int] = [:]) -> [String: Any] {
        var a = a
        if let h = (a["photos"] as? String)?.trimmingCharacters(in: .whitespaces), let n = strong[h], n > 0 {
            let refs = (0..<min(n, 5000)).map { "\(h).\($0)" }
            switch name {
            case "best_per_moment": a["photos"] = refs
            case "plan_album", "plan_hearts", "plan_add_to_album": a["photos"] = nil; a["items"] = refs.map { ["ref": $0] }
            default: break
            }
        }
        switch name {
        case "describe":
            a["count"] = 8
        case "plan_living_album":
            var search: [String: Any] = [:]
            for k in ["text", "date_from", "date_to"] { if let v = a.removeValue(forKey: k) { search[k] = v } }
            if let p = a.removeValue(forKey: "person") as? String { search["people"] = [p] }
            if let p = a.removeValue(forKey: "place") as? String { search["places"] = [p] }
            a["search"] = search
        default: break
        }
        return a
    }

    /// A tool's answer cut down for the small model: the set's handle and a few words. The counts are esoji's to say.
    nonisolated static func brief(_ name: String, _ text: String) -> String {
        guard let d = text.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            return clip(text, 200)
        }
        if let e = j["error"] as? String { return "Error: \(e)" }
        func int(_ k: String) -> Int { (j[k] as? NSNumber)?.intValue ?? 0 }
        func words(_ v: Any?, _ n: Int) -> String {
            if let a = v as? [String] { return a.prefix(n).joined(separator: "; ") }
            if let m = v as? [String: Any] {
                return m.sorted { (($0.value as? Int) ?? 0) > (($1.value as? Int) ?? 0) }.prefix(n).map { "\($0.key) (\($0.value))" }.joined(separator: ", ")
            }
            return ""
        }
        let set = (j["set"] as? String) ?? "?"
        switch name {
        case "find_photos", "refine", "more", "best_per_moment":
            if int("count") == 0 { return "Nothing found." }
            let sample = words(j["samples"], 3)
            return "\(set), on screen." + (sample.isEmpty ? "" : " Like: \(sample).")
        case "when":
            let c = ((j["candidates"] as? [[String: Any]]) ?? []).prefix(3).map { "\(($0["from"] as? String) ?? "?") to \(($0["to"] as? String) ?? "?")" }
            return c.isEmpty ? "Unknown." : c.joined(separator: "; ")
        case "describe":
            let items = ((j["items"] as? [[String: Any]]) ?? []).prefix(8).map { i -> String in
                var parts = [(i["ref"] as? String) ?? "?", (i["date"] as? String) ?? ""]
                if i["kind"] as? String == "video" { parts.append("video") }
                let l = words(i["labels"], 4), p = words(i["places"], 1), who = words(i["people"], 3)
                for x in [l, p, who] where !x.isEmpty { parts.append(x) }
                return parts.filter { !$0.isEmpty }.joined(separator: " · ")
            }
            return items.isEmpty ? "No photos in that set." : items.joined(separator: "\n")
        case "plan_album", "plan_hearts", "plan_living_album", "plan_add_to_album", "suggest_for_album":
            return "Proposed. The user reviews it in the app."
        case "library_stats":
            let who = words(j["people"], 5)
            return "Done." + (who.isEmpty ? "" : " People in the most photos: \(who).")
        default:
            return clip(String(data: (try? JSONSerialization.data(withJSONObject: j, options: [.sortedKeys])) ?? Data(), encoding: .utf8) ?? "", 300)
        }
    }
}

/// One of esoji's tools as a FoundationModels Tool: the model's arguments (checked against `parameters`) go to the
/// sandboxed tool server, by way of `route`; the model gets a brief answer and the trace gets the whole one.
struct LibraryTool: Tool {
    typealias Arguments = GeneratedContent
    typealias Output = String

    let name: String
    let description: String
    let parameters: GenerationSchema
    let client: ToolServerClient
    let state: ChatState
    let report: @Sendable (OnDeviceChat.Event) async -> Void

    var includesSchemaInInstructions: Bool { true }

    func call(arguments: GeneratedContent) async throws -> String {
        let given = (try? JSONSerialization.jsonObject(with: Data(arguments.jsonString.utf8)) as? [String: Any]) ?? [:]
        return try await run(given)
    }

    /// The tool with these arguments (from the model, or the app itself): what the model is told back.
    func run(_ given: [String: Any]) async throws -> String {
        var clean = given.filter { !($0.value is NSNull) && !(($0.value as? [Any])?.isEmpty ?? false) && ($0.value as? String) != "" }
        let snap = state.snapshot
        // "make an album of the best beach photos" with no search first (a small model skips it): find them first,
        // from the person's words, unless the message is about the photos on screen ("heart these")
        if name == "best_per_moment", snap.prompt.range(of: OnDeviceChat.momentWords, options: [.regularExpression, .caseInsensitive]) == nil {
            return "Not needed: the photos are on screen."
        }
        // a proposal only when the person asks for one ("hearted beach photos" isn't "heart these"), and one per message
        var name = name
        if name.hasPrefix("plan_") || name == "suggest_for_album" {
            if snap.prompt.range(of: OnDeviceChat.proposalWords, options: [.regularExpression, .caseInsensitive]) == nil {
                return "Not asked for: the user wants to see photos, not a proposal. The photos are on screen."
            }
            if snap.proposedThisMessage { return "Done: already proposed for this message." }
            // adding to one of the person's albums needs its handle (ALBUM_1, from the app's context); otherwise it's a
            // new album of the photos found
            if ["plan_add_to_album", "suggest_for_album"].contains(name), snap.prompt.range(of: #"ALBUM_\d+"#, options: .regularExpression) == nil {
                name = "plan_album"
                clean = ["title": clean["title"] ?? "Album"]
            }
        }
        if ["plan_album", "plan_hearts", "plan_add_to_album", "best_per_moment"].contains(name), !snap.foundThisMessage,
           snap.prompt.range(of: OnDeviceChat.refineWords, options: [.regularExpression, .caseInsensitive]) == nil {
            let (text, failed) = try await serve("find_photos", ["request": snap.prompt])
            if !failed, let j = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               let set = j["set"] as? String, ((j["count"] as? NSNumber)?.intValue ?? 0) > 0 {
                clean["photos"] = set
            }
        }
        let (to, routed) = name == "show" ? (name, clean) : OnDeviceChat.route(name, clean, state.snapshot)
        let (text, failed) = try await serve(to, routed)
        if !failed, to.hasPrefix("plan_") || to == "suggest_for_album" { state.proposed() }
        // "now show me the cats" isn't a change to the photos on screen after all: search instead
        if to == "refine", ["find_photos", "refine"].contains(name), text.contains("nothing to change") {
            var a: [String: Any] = name == "find_photos" ? clean : [:]
            a["request"] = state.snapshot.prompt
            return OnDeviceChat.brief("find_photos", try await serve("find_photos", a).text)
        }
        return failed && !text.hasPrefix("{") ? "Error: \(OnDeviceChat.clip(text, 200))" : OnDeviceChat.brief(to, text)
    }

    private func serve(_ tool: String, _ given: [String: Any]) async throws -> (text: String, failed: Bool) {
        let args = OnDeviceChat.serverArguments(tool, given, strong: state.strong)
        let json = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let id = UUID()
        await report(.toolStarted(id: id, name: tool, arguments: json))
        do {
            let r = try await client.call(tool, arguments: args)
            let j = try? JSONSerialization.jsonObject(with: Data(r.text.utf8)) as? [String: Any]
            let failed = r.isError || j?["error"] != nil
            if !failed, let set = j?["set"] as? String {
                let some = ((j?["count"] as? NSNumber)?.intValue ?? 0) > 0
                state.found(set, strong: (j?["strong"] as? NSNumber)?.intValue, result: OnDeviceChat.resultTools.contains(tool) && some,
                            search: ["find_photos", "refine", "more"].contains(tool) && some)
            }
            await report(.toolFinished(id: id, name: tool, arguments: json, result: r.text, failed: failed))
            return (r.text, failed)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let why = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            await report(.toolFinished(id: id, name: tool, arguments: json, result: why, failed: true))
            return (why, true)
        }
    }
}

/// What the tools share in one conversation: the sets it has seen (and how many of each clearly match), the set on
/// screen, and this message's words and selection.
final class ChatState: @unchecked Sendable {
    struct Snapshot {
        var prompt = ""
        var selection: String?
        var onScreen: String?
        var known: Set<String> = []
        var foundThisMessage = false
        var proposedThisMessage = false
    }
    private let lock = NSLock()
    private var snap = Snapshot()
    private var counts: [String: Int] = [:]

    var snapshot: Snapshot { lock.withLock { snap } }
    var strong: [String: Int] { lock.withLock { counts } }
    var prompt: String { lock.withLock { snap.prompt } }

    func begin(prompt: String, selection: String?, onScreen: String?) {
        lock.withLock {
            snap.prompt = prompt
            snap.selection = selection
            snap.foundThisMessage = false
            snap.proposedThisMessage = false
            if let s = selection { snap.known.insert(s) }
            if let o = onScreen { snap.onScreen = o }
        }
    }

    func proposed() { lock.withLock { snap.proposedThisMessage = true } }

    /// A set a tool returned; a result set (find_photos, refine, more, best_per_moment) becomes the one on screen.
    func found(_ set: String, strong n: Int?, result: Bool, search: Bool) {
        lock.withLock {
            snap.known.insert(set)
            if let n { counts[set] = n }
            if result { snap.onScreen = set }
            if search { snap.foundThisMessage = true }
        }
    }
}
