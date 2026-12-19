import Foundation
import Observation

/// The sidebar chat: one run of the chosen assistant per message, resumed by session id, with only Library's tools.
/// Claude Code: `claude -p --output-format stream-json`. Codex: `codex exec --json` (CodexCommand, CodexEvents).
/// Either way the same trace, the same sandboxed tool server, the same handles and aliases, and consent first.
/// Apple Intelligence (OnDeviceChat): the model on this Mac, with the same sandboxed tool server through esoji's own
/// MCP client (ToolServerClient), the same trace and handles; no consent and real names, as nothing leaves the Mac.
@MainActor
@Observable
final class ChatService {
    var messages: [ChatMessage] = []
    var busy = false
    /// Saved conversations, newest first (Recent Chats in the sidebar).
    var recent: [SavedChat] = ChatArchive.all()
    /// The conversation open in the panel, by session id (nil before its first reply starts).
    var openSession: String? { sessionID ?? savedSession }
    /// This conversation's key for its handles and aliases (chat_handles): new for every conversation, so the same
    /// person or photo has a different handle in another one.
    @ObservationIgnored private(set) var conv = UUID().uuidString
    /// Handle → what the panel shows for it ("PERSON_A" → "Alex Rivera", "ALBUM_1" → the album's name).
    var names: [String: String] = [:]
    /// Reads this conversation's handles (set by AppState, which has the index).
    @ObservationIgnored var lookup: ((String) -> [String: String])?
    /// A conversation's handles are no longer needed (Clear, Delete Chat).
    @ObservationIgnored var onForget: ((String) -> Void)?
    /// A set handle for the photos selected in the grid, in this conversation (Apple Intelligence's "more like these").
    @ObservationIgnored var selectedSet: ((String) -> String?)?
    /// Asks for a short name for this chat from what you asked (AppState: Haiku through the worker, with names as
    /// aliases). Called once, after the first reply; nil keeps the first message as the name.
    @ObservationIgnored var nameChat: ((_ request: String, _ conv: String) async -> String?)?
    @ObservationIgnored private var chatName: String?
    @ObservationIgnored private var naming = false

    private func requestName() {
        guard chatName == nil, !naming, let f = nameChat,
              let first = messages.first(where: { $0.role == .user })?.text else { return }
        naming = true
        let c = conv
        Task {
            let t = await f(first, c)
            naming = false
            guard conv == c, let t, !t.isEmpty else { return }
            chatName = shown(t)          // stored with names, like everything esoji keeps on this Mac
            persist()
        }
    }

    func refreshNames() { names = lookup?(conv) ?? [:] }

    /// Claude's words with handles shown as what they stand for, for the panel (what's stored keeps the handles).
    func shown(_ s: String) -> String {
        guard !names.isEmpty, s.contains("PERSON_") || s.contains("ALBUM_") else { return s }
        var out = s
        for (h, v) in names.sorted(by: { $0.key.count > $1.key.count }) { out = out.replacingOccurrences(of: h, with: v) }
        return out
    }
    /// When the current message was sent (the waiting line counts from here).
    var turnStarted: Date?
    @ObservationIgnored private var sessionID: String?
    /// The assistant this conversation is with (a conversation never moves to another one).
    @ObservationIgnored private(set) var provider: AssistantProvider = CloudPolicy.provider
    /// Codex's events for the current message (nil for Claude Code).
    @ObservationIgnored private var codexTurn: CodexEvents?
    /// Apple Intelligence: this conversation's on-device session and tool server (made with its first message), the
    /// running message, and which trace step each tool call is.
    @ObservationIgnored private var onDevice: OnDeviceChat?
    @ObservationIgnored private var onDeviceRun: Task<Void, Never>?
    @ObservationIgnored private var onDeviceSteps: [UUID: UUID] = [:]
    @ObservationIgnored private var onDeviceToolResult: (@MainActor (String) -> Void)?
    @ObservationIgnored private var current: Subprocess?
    @ObservationIgnored private var streamingIndex: Int?
    /// The message each content block of the current API response became (stream events carry the block's index).
    @ObservationIgnored private var blockItems: [Int: UUID] = [:]
    @ObservationIgnored private var turnHadSteps = false
    /// Which conversation callbacks belong to: after New Chat, late output from the old process is ignored.
    @ObservationIgnored private var runID = UUID()
    /// From Chat results this conversation made, and whether Claude may pick it up again (see SavedChat).
    @ObservationIgnored private var viewIDs: [Int] = []
    @ObservationIgnored private var resumable = true
    /// The conversation saved on this Mac when there is no Claude session to name it after (read-only reopen).
    @ObservationIgnored private var savedSession: String?

    static let systemPrompt = """
    You are esoji, an assistant inside a Mac app over the user's Apple Photos library. You can only use the \
    library tools. Work cheapest first: filter with search (dates, people, Apple's labels, places, favorites), \
    then rank (best_per_moment, or sort taste: photo quality and how the user's favorites stand out), and only then \
    refine. An album's photos come from what was asked (a place, trip, time or theme); quality only picks the better \
    shot within that. When a tool returns `why` for its picks, you can quote it. \
    Always call show to put the set you are discussing in the grid. \
    To add photos to an album the user already has, use album_context, then suggest_for_album (or search and \
    plan_add_to_album); never make a new album for that. For an album defined by what is in the photos ("the dog at the beach", or a series like "dog albums: beach, forest, \
    car, snow"), use plan_living_album once per album: it keeps itself up to date. For one-off albums (a trip, an event) \
    or favorites, write a plan with plan_album or plan_hearts: give each item a \
    confidence and a short reason, and list what you left out and why. Then say the plan is ready to review; \
    the user applies it with a button. Never claim you changed Photos. Keep replies short: counts, what you \
    did, what you left out. Today is \(Date().formatted(date: .complete, time: .omitted)). "This summer" means \
    June 1 to August 31 of the current year unless the user says otherwise. Call library_stats to see the \
    people: the person in the most photos is usually the user ("me"), and a named pet is "my dog". \
    You can read where photos were taken: photos carry Apple's place names (city, region, country, landmarks), so \
    find_photos with places, or search with place, finds them, and when("Lisbon") finds a trip there. When names \
    don't find a place, search with near (its latitude and longitude, and a radius in km) uses the photos' own GPS. \
    library_stats says how many photos have place names and a location. \
    Photos are only ever handles: a search returns a set like S3, and S3.12 is one photo in it; pass these to the \
    other tools. People may be aliases like PERSON_A and the open album a handle like ALBUM_1: use them exactly as \
    given, in tools and in your replies (the app shows the user the real names). Don't guess who an alias is. \
    When there are useful next steps, don't list them in your reply: end it with up to 4 of them, each a short \
    request in the user's own voice ("Make these into an album", "Only the 2025 ones"), one per line between \
    <followups> and </followups>. The app shows them as buttons that send that request. Nothing after the block.
    """

    /// Claude Code names MCP tools with their server: told only the short names above, Claude sometimes calls `when`
    /// or `library_stats` as they are, which fails ("No such tool available") before it tries again.
    static let claudeToolNames = """
     In Claude Code the library tools' full names start with mcp__library__ (mcp__library__find_photos, \
    mcp__library__when, mcp__library__search, mcp__library__library_stats, mcp__library__show, …): always call them \
    by their full names.
    """

    /// Codex also has a few built-in tools esoji can't turn off (sub-agents, patches in a read-only sandbox).
    static let codexInstructions = systemPrompt + """
     Use only the library tools: there are no files to read or edit, no shell and no web here, so don't start \
    sub-agents or write patches.
    """

    /// What the tool server gets of the environment: the index, and this conversation's key for its handles.
    private var toolServerEnv: [String: String] {
        ["LIBRARY_INDEX": Paths.index.path, "LIBRARY_SCHEMA": Paths.schema.path, "TOKENIZERS_PARALLELISM": "false",
         "ESOJI_CONVERSATION": conv, "HF_HUB_OFFLINE": "1", "PYTHONDONTWRITEBYTECODE": "1"]
    }

    /// Library's tool server, inside the sandbox (AgentSandbox), as Claude Code's MCP config file. Fails when it can't
    /// be confined: then no chat.
    private func mcpConfig() -> Result<URL, AgentSandbox.Failure> {
        AgentSandbox.toolServer().flatMap { server in
            let url = Paths.support.appendingPathComponent("mcp.json")
            let cfg: [String: Any] = ["mcpServers": ["library": [
                "command": server.command,
                "args": server.args,
                "env": toolServerEnv,
            ]]]
            guard let d = try? JSONSerialization.data(withJSONObject: cfg, options: [.prettyPrinted]),
                  (try? d.write(to: url, options: .atomic)) != nil else { return .failure(.noProfile) }
            LocalData.makePrivate(url)
            return .success(url)
        }
    }

    /// The longest one message may run before esoji stops it, and the most it may cost at API prices.
    static let runLimit: Duration = .seconds(600)
    static let budgetUSD = "3"

    /// How full the conversation's context is: tokens in the latest request, out of the model's window.
    var contextTokens: Int?
    var contextWindow: Int?
    var compacting = false
    /// Spent in this conversation at API prices (Claude Code's own estimate; a subscription isn't billed per token).
    var costUSD: Double = 0
    /// The model Claude Code said it's using (its first event); the chat panel's caption shows it.
    private(set) var model: String?
    @ObservationIgnored private var paysPerToken = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"] != nil

    /// context: what the user is looking at (e.g. an album), given to Claude with the message but not shown.
    /// outbound: what goes to Claude in place of your words (People names as this conversation's aliases); your
    /// words as you typed them are what the panel shows.
    func send(_ text: String, context: String? = nil, outbound: String? = nil, onToolResult: @escaping @MainActor (String) -> Void) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        switch text.lowercased() {        // Claude Code's own commands, for people used to them (Codex: /clear only)
        case "/compact": compact(); return
        case "/clear": Task { await reset() }; return     // deletes this conversation
        default: break
        }
        guard let ready = preflight() else { return }
        messages.append(.init(role: .user, text: text))
        let words = outbound ?? text
        refreshNames()
        launch(ready, prompt: context.map { "[\($0)]\n\n\(words)" } ?? words, onToolResult: onToolResult)
    }

    /// Compact: Claude Code summarises the conversation so far and carries on from the summary, freeing context.
    /// (Codex compacts by itself when it needs to; `codex exec` has no command for it.) Apple Intelligence starts its
    /// session again from a short recap of the conversation (OnDeviceChat.compact).
    func compact() {
        guard !busy else { return }
        if provider == .apple {
            guard let chat = onDevice else {
                messages.append(.init(role: .assistant, text: "Nothing to compact yet."))
                return
            }
            let run = runID
            busy = true
            compacting = true
            Task {
                await chat.compact()
                guard self.runID == run else { return }
                self.busy = false
                self.compacting = false
                self.contextTokens = chat.tokens
                self.persist()
            }
            return
        }
        guard provider == .claude else {
            messages.append(.init(role: .assistant, text: "Codex compacts the conversation by itself when it gets long. To start over, use Clear or New Chat."))
            return
        }
        guard sessionID != nil else {
            messages.append(.init(role: .assistant, text: "Nothing to compact yet."))
            return
        }
        guard let ready = preflight() else { return }
        compacting = true
        launch(ready, prompt: "/compact", onToolResult: { _ in })
    }

    /// What a run needs: the assistant's command and the sandboxed tool server, or nil after saying what's missing.
    private enum Ready {
        case claude(String, config: URL)
        case codex(String, server: (command: String, args: [String]))
        case apple
    }

    private func preflight() -> Ready? {
        let chosen = CloudPolicy.provider
        guard chosen != .off else {
            messages.append(.init(role: .error, text: "No assistant is chosen. Choose Apple Intelligence, Claude Code or Codex in Settings > Assistant."))
            return nil
        }
        guard sessionID == nil || provider == chosen else {     // a conversation never moves to another assistant
            messages.append(.init(role: .error, text: "This conversation is with \(provider.short). Start a new chat to use \(chosen.short)."))
            return nil
        }
        if chosen == .apple {        // on this Mac: no consent to ask, nothing to install; the tool server starts at launch()
            if let why = OnDeviceSearch.unavailableReason {
                messages.append(.init(role: .error, text: "The chat needs Apple Intelligence. \(why)"))
                return nil
            }
            provider = .apple
            return .apple
        }
        guard let exe = chosen == .claude ? ClaudeCode.shared.path : CodexCLI.shared.path else {
            messages.append(.init(role: .error, text: "The chat needs \(chosen.title). The steps to install it are at the top of this panel."))
            return nil
        }
        guard CloudPolicy.allowed else {   // the person hasn't agreed to send anything to this assistant
            messages.append(.init(role: .error, text: "\(chosen.short) is off. Turn it on at the top of this panel or in Settings > Assistant."))
            return nil
        }
        provider = chosen
        switch chosen {
        case .claude:
            switch mcpConfig() {
            case .success(let u): return .claude(exe, config: u)
            case .failure(let f):    // never a chat whose tools aren't sandboxed
                messages.append(.init(role: .error, text: f.message))
                return nil
            }
        default:
            switch AgentSandbox.toolServer() {
            case .success(let server): return .codex(exe, server: server)
            case .failure(let f):    // never a chat whose tools aren't sandboxed
                messages.append(.init(role: .error, text: f.message))
                return nil
            }
        }
    }

    private func launch(_ ready: Ready, prompt: String, onToolResult: @escaping @MainActor (String) -> Void) {
        busy = true
        stopRequested = false
        streamingIndex = nil
        blockItems = [:]
        turnHadSteps = false
        turnStarted = Date()
        codexTurn = nil

        switch ready {
        case .claude(let claude, let config):
            var args = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                        "--mcp-config", config.path, "--strict-mcp-config",
                        "--tools", "", "--allowedTools", "mcp__library",
                        "--setting-sources", "",
                        "--append-system-prompt", Self.systemPrompt + Self.claudeToolNames]
            if paysPerToken { args += ["--max-budget-usd", Self.budgetUSD] }   // a runaway run can't run up an API bill
            args += AssistantModel.claudeArgs()          // Settings > Assistant: model and effort (Default: none)
            if let s = sessionID { args += ["--resume", s] }
            args += ["--", prompt]      // after --, so a message that starts with a dash is never read as an option
            start(Subprocess(claude, args, cwd: ChatHistory.workingDirectory, onlyClaudeEnv: true), onToolResult: onToolResult)
        case .apple:
            runOnDevice(prompt, onToolResult: onToolResult)
        case .codex(let codex, let server):
            // Signed out, codex retries for a long while before failing: ask first (and check the version).
            let run = runID
            Task {
                if let problem = await CodexCLI.shared.problem() {
                    guard self.runID == run else { return }
                    self.busy = false
                    self.messages.append(.init(role: .error, text: problem))
                    return
                }
                guard self.runID == run, !self.stopRequested else { self.busy = false; return }
                let args = CodexCommand.chat(server: server, env: self.toolServerEnv, instructions: Self.codexInstructions,
                                             resume: self.sessionID, prompt: prompt, options: AssistantModel.codexArgs())
                self.codexTurn = CodexEvents()
                self.start(Subprocess(codex, args, cwd: CodexHistory.workingDirectory, onlyCodexEnv: true), onToolResult: onToolResult)
            }
        }
    }

    private func start(_ p: Subprocess, onToolResult: @escaping @MainActor (String) -> Void) {
        let run = runID
        p.onLine = { [weak self] line in Task { @MainActor in
            guard let self, self.runID == run else { return }
            self.handle(line, onToolResult: onToolResult)
        } }
        p.onExit = { [weak self] code, tail in
            Task { @MainActor in
                guard let self, self.runID == run else { return }
                self.busy = false
                self.compacting = false
                if self.current === p { self.current = nil }
                self.finishSteps(code == 0 ? nil : "Stopped")
                defer { self.persist() }
                // Stopped on purpose (Stop, a new chat, the 10-minute limit): SIGTERM or SIGKILL, raw (15, 9) or as
                // a shell reports them (143, 137). A quiet note, not an error.
                let stoppedByUs = self.stopRequested || [15, 9, 143, 137].contains(code)
                if stoppedByUs && code != 0 {
                    if self.stopRequested { self.messages.append(.init(role: .marker, text: "Stopped")) }
                } else if code != 0 && !self.reportedError {
                    let tail = [tail, self.codexTurn?.lastError ?? ""].joined(separator: "\n")
                    if Self.needsSignIn(tail) {
                        self.messages.append(.init(role: .error, text: Self.signInMessage(self.provider), detail: String(tail.suffix(300))))
                    } else {
                        self.messages.append(.init(role: .error, text: "\(self.provider.short) stopped (exit \(code)).", detail: String(tail.suffix(600))))
                    }
                }
                self.reportedError = false
            }
        }
        current = p
        do { try p.start() } catch {
            busy = false
            compacting = false
            messages.append(.init(role: .error, text: "Could not start \(provider.short): \(error.localizedDescription)"))
            return
        }
        Task { [weak self] in      // a run that loops (or was steered into looping) stops by itself
            try? await Task.sleep(for: Self.runLimit)
            guard let self, self.current === p, self.busy else { return }
            self.messages.append(.init(role: .error, text: "Stopped: this took over 10 minutes. Ask again, or try a smaller request."))
            self.stop()
        }
    }
    @ObservationIgnored private var reportedError = false
    /// Claude Code said its sign-in failed (an expired or revoked login can still look signed in).
    @ObservationIgnored private var authFailed = false

    /// What the person does when the assistant's sign-in has run out.
    static func signInMessage(_ p: AssistantProvider) -> String {
        p == .codex ? "Codex needs you to sign in again: run `codex login` in Terminal."
                    : "Claude Code needs you to sign in again: run `claude` in Terminal and type /login."
    }

    /// The assistant's words say its sign-in failed: Claude Code's "Failed to authenticate. API Error: 401 …", "Invalid
    /// API key · Please run /login", "OAuth token has expired", "Not logged in"; Codex's 401 Unauthorized or a refresh
    /// token it can't use.
    nonisolated static func needsSignIn(_ text: String) -> Bool {
        let t = text.lowercased()
        let phrases = ["/login", "failed to authenticate", "authentication_failed", "authentication_error", "invalid api key",
                       "oauth token has expired", "oauth access token", "token has expired", "not logged in", "codex login",
                       "refresh token", "sign in again", "log in again", "logged out", "unauthorized"]
        return phrases.contains(where: t.contains) || t.range(of: #"\b401\b"#, options: .regularExpression) != nil
    }

    /// Stop: SIGTERM to claude and its tool server, SIGKILL after 3 seconds for whatever is still running.
    @ObservationIgnored private var stopRequested = false

    func stop() {
        stopRequested = true             // also stops a Codex run that hasn't started yet (still checking sign-in)
        onDeviceRun?.cancel()
        guard let p = current else { return }
        Task.detached { p.stopAndWait() }
    }

    /// A turn handled on this Mac (no Claude): the user's words and what happened.
    func note(user: String?, reply: String, undoStep: UUID? = nil) {
        if let user { messages.append(.init(role: .user, text: user)) }
        messages.append(.init(role: .assistant, text: reply, undoStep: undoStep))
    }

    func clearUndo(_ steps: Set<UUID>) {
        for i in messages.indices where messages[i].undoStep.map(steps.contains) == true { messages[i].undoStep = nil }
    }

    /// Saves this conversation on this Mac (ChatArchive) so its From Chat results can reopen it.
    func persist() {
        guard let session = sessionID ?? savedSession, !messages.isEmpty else { return }
        let lines = messages.map { m -> SavedChat.Line in
            let role = switch m.role {
            case .user: "user"; case .assistant: "assistant"; case .tool: "tool"; case .thinking: "thinking"; case .marker: "marker"; case .error: "error"
            }
            return .init(role: role, text: m.text, detail: m.detail, failed: m.status == .failed ? true : nil, seconds: m.seconds,
                         toolName: m.toolName, input: m.input.isEmpty ? nil : m.input, output: m.output.isEmpty ? nil : m.output)
        }
        let views = Array(Set(viewIDs + (ChatArchive.load(session)?.views ?? []))).sorted()
        ChatArchive.save(SavedChat(session: session, lines: lines, views: views, contextTokens: contextTokens,
                                   contextWindow: contextWindow, resumable: resumable && sessionID != nil, updated: Date(), conv: conv,
                                   name: chatName, provider: provider.rawValue))
        refreshRecent()
    }

    func refreshRecent() { recent = ChatArchive.all() }

    /// Delete Chat (Recent Chats): this conversation and its transcript. The open one is cleared first.
    func delete(session: String) async {
        if openSession == session { await reset() }
        else {
            if let c = ChatArchive.load(session)?.conv { onForget?(c) }
            await Task.detached { ChatArchive.delete(session) }.value
        }
        refreshRecent()
    }

    /// A From Chat result this conversation made.
    func attach(view id: Int) {
        if !viewIDs.contains(id) { viewIDs.append(id) }
        persist()
    }

    /// Opening a From Chat result: brings back the conversation that made it, unless that one is already open or
    /// a reply is still coming. Claude picks it up again when it's resumable and its transcript is still here;
    /// otherwise it opens to read, and a new message starts a fresh conversation.
    func reopen(forView id: Int) {
        guard !viewIDs.contains(id), let saved = ChatArchive.owner(ofView: id) else { return }
        reopen(session: saved.session)
    }

    /// Opening a conversation from Recent Chats (or one of its results): it comes back in the panel.
    func reopen(session: String) {
        guard !busy, openSession != session, let saved = ChatArchive.load(session) else { return }
        persist()
        runID = UUID()
        current = nil
        streamingIndex = nil
        // only the assistant it was with can pick it up again, and only while that one is still the chosen one
        let canResume = saved.resumable && saved.assistant == CloudPolicy.provider
            && (saved.assistant == .apple || ChatHistory.exists(saved.session))     // on-device: esoji's own copy is the transcript
        if let server = closeOnDevice() { Task.detached { server.close() } }
        provider = saved.assistant
        sessionID = canResume ? saved.session : nil
        savedSession = canResume ? nil : saved.session
        conv = saved.conv ?? UUID().uuidString
        chatName = saved.name
        refreshNames()
        if chatName == nil && canResume { Task { @MainActor in self.requestName() } }   // older chats get a name when opened
        resumable = canResume
        viewIDs = saved.views
        contextTokens = canResume ? saved.contextTokens : nil
        contextWindow = canResume ? saved.contextWindow : nil
        compacting = false
        costUSD = 0
        model = nil
        messages = saved.lines.map { l in
            let role: ChatMessage.Role = switch l.role {
            case "user": .user; case "tool": .tool; case "thinking": .thinking; case "marker": .marker; case "error": .error; default: .assistant
            }
            return ChatMessage(role: role, text: l.text, detail: l.detail, status: l.failed == true ? .failed : .done, seconds: l.seconds,
                               toolName: l.toolName, input: l.input ?? [], output: l.output ?? [])
        }
        if !canResume {
            messages.append(.init(role: .marker, text: "Reopened to read: \(CloudPolicy.provider == .off ? "the assistant" : CloudPolicy.provider.short) won't see these earlier messages"))
        }
    }

    /// New Chat (`keep`): this conversation stays saved to reopen from its From Chat results.
    /// Clear, /clear and privacy changes: also deletes it, with the transcript Claude Code saved on this Mac, after
    /// its Claude process has exited (so it can't write the file again). `note` is shown in the new conversation.
    /// Returns once the transcript is gone (or couldn't be deleted: then it's retried at quit).
    @discardableResult
    func reset(note: String? = nil, keep: Bool = false) async -> Bool {
        if keep { persist() }
        let old = keep ? nil : (sessionID ?? savedSession), process = current
        if !keep { onForget?(conv) }
        conv = UUID().uuidString
        names = [:]
        chatName = nil
        viewIDs = []
        resumable = true
        savedSession = nil
        runID = UUID()                  // late output from the old process is ignored from here on
        current = nil
        busy = false
        sessionID = nil
        provider = CloudPolicy.provider
        codexTurn = nil
        let onDeviceServer = closeOnDevice()
        contextTokens = nil
        contextWindow = nil
        compacting = false
        costUSD = 0
        model = nil
        messages = note.map { [.init(role: .assistant, text: $0)] } ?? []
        let gone = await Task.detached {
            process?.stopAndWait()
            onDeviceServer?.close()
            guard let old else { return true }
            ChatArchive.delete(old)
            return !ChatHistory.exists(old)
        }.value
        refreshRecent()
        return gone
    }

    private func index(of id: UUID?) -> Int? { id.flatMap { id in messages.firstIndex { $0.id == id } } }

    // MARK: - Apple Intelligence (on this Mac)

    /// One message on the on-device model: starts this conversation's sandboxed tool server and session the first time
    /// (picking up a reopened conversation from a recap of what the panel shows), streams the reply into the panel and
    /// shows each tool call as a step.
    private func runOnDevice(_ prompt: String, onToolResult: @escaping @MainActor (String) -> Void) {
        let run = runID
        if sessionID == nil { sessionID = UUID().uuidString }      // its id in ChatArchive (no transcript anywhere else)
        onDeviceToolResult = onToolResult
        onDeviceSteps = [:]
        persist()        // saved from the start, so a run cut short (quit, crash) still reopens
        let task = Task { [weak self] in
            guard let self else { return }
            var failure: Error?
            do {
                let chat = try await self.onDeviceChat()
                guard self.runID == run else { return }
                var shown: Int?
                _ = try await chat.respond(to: prompt, selection: self.selectedSet?(self.conv)) { text in
                    guard self.runID == run else { return }
                    if let i = shown, i < self.messages.count { self.messages[i].text = text }
                    else if !text.isEmpty { self.messages.append(.init(role: .assistant, text: text)); shown = self.messages.count - 1 }
                }
                self.contextTokens = chat.tokens
                self.contextWindow = chat.window
            } catch {
                failure = error
            }
            guard self.runID == run else { return }
            self.busy = false
            self.compacting = false
            let stopped = self.stopRequested || failure is CancellationError
            self.finishSteps(failure == nil ? nil : "Stopped")
            if let failure {
                self.messages.append(stopped ? .init(role: .marker, text: "Stopped") : .init(role: .error, text: OnDeviceChat.message(failure)))
            } else {
                self.requestName()
            }
            if self.turnHadSteps, let t = self.turnStarted {
                self.messages.append(.init(role: .marker, text: "Worked for \(ChatText.duration(Date().timeIntervalSince(t)))"))
            }
            self.onDeviceRun = nil
            self.persist()
        }
        onDeviceRun = task
        Task { [weak self] in      // a run that loops stops by itself, as with the other assistants
            try? await Task.sleep(for: Self.runLimit)
            guard let self, self.onDeviceRun == task, self.busy else { return }
            self.messages.append(.init(role: .error, text: "Stopped: this took over 10 minutes. Ask again, or try a smaller request."))
            self.stop()
        }
    }

    /// This conversation's on-device chat, started with its first message.
    private func onDeviceChat() async throws -> OnDeviceChat {
        if let c = onDevice { return c }
        let client = try ToolServerClient.launch(env: toolServerEnv).get()      // the sandboxed tool server (AgentSandbox)
        do {
            try await client.start()
            let c = conv
            let chat = try OnDeviceChat(client: client, earlier: Self.turns(messages.dropLast())) { [weak self] e in
                guard let self, self.conv == c else { return }
                self.handleOnDevice(e)
            }
            guard conv == c else { await Task.detached { client.close() }.value; throw CancellationError() }
            onDevice = chat
            return chat
        } catch {
            await Task.detached { client.close() }.value
            throw error
        }
    }

    /// The conversation so far as turns (your words, the reply), for a recap when it's picked up again.
    static func turns(_ lines: some Sequence<ChatMessage>) -> [OnDeviceChat.Turn] {
        var out: [OnDeviceChat.Turn] = []
        for m in lines {
            switch m.role {
            case .user: out.append(.init(user: m.text, reply: ""))
            case .assistant where !out.isEmpty: out[out.count - 1].reply += (out[out.count - 1].reply.isEmpty ? "" : " ") + m.text
            default: break
            }
        }
        return out
    }

    /// Stops using this conversation's on-device chat; returns its tool server to close off the main thread.
    private func closeOnDevice() -> ToolServerClient? {
        onDeviceRun?.cancel()
        onDeviceRun = nil
        let server = onDevice?.client
        onDevice = nil
        return server
    }

    private func handleOnDevice(_ e: OnDeviceChat.Event) {
        switch e {
        case .toolStarted(let id, let name, let arguments):
            turnHadSteps = true
            let input = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]) ?? [:]
            let m = ChatMessage(role: .tool, text: ChatText.step(name, input, .running), status: .running, started: Date(),
                                toolUseID: id.uuidString, toolName: name, input: ChatText.lines(input))
            onDeviceSteps[id] = m.id
            messages.append(m)
        case .toolFinished(let id, let name, _, let result, let failed):
            guard let i = index(of: onDeviceSteps[id]) else { return }
            let input = ChatText.parsedInput(messages[i].input)
            messages[i].status = failed ? .failed : .done
            messages[i].seconds = messages[i].started.map { Date().timeIntervalSince($0) }
            messages[i].text = ChatText.step(name, input, failed ? .failed : .done)
            messages[i].detail = failed ? nil : ChatText.resultSummary(result)
            messages[i].output = ChatText.resultLines(result)
            refreshNames()
            onDeviceToolResult?(messages[i].text)
            persist()
        case .restarted(let before, let why):
            let note = switch why {
            case .full: "Context was nearly full, so Apple Intelligence carried on from a short recap"
            case .compact: "Compacted the conversation to a short recap"
            case .declined: "Apple Intelligence's safety check stopped the reply, so it tried again from a short recap"
            }
            messages.append(.init(role: .marker, text: note + (why == .declined ? "" : before.map { " (was \(ChatText.tokens($0)) tokens)" } ?? "")))
        }
    }

    /// Steps still running when the run ends: stopped (or cut short), so nothing spins forever.
    private func finishSteps(_ why: String?) {
        for i in messages.indices where messages[i].status == .running {
            messages[i].status = why == nil || stopRequested ? .done : .failed      // your Stop isn't a failure
            if let t = messages[i].started { messages[i].seconds = Date().timeIntervalSince(t) }
            if messages[i].role == .thinking { messages[i].text = ChatText.thought(messages[i].seconds) }
            else if let why, let name = messages[i].toolName { messages[i].text = "\(why) while " + ChatText.step(name, ChatText.parsedInput(messages[i].input), .running).lowercasedFirst }
        }
    }

    /// One line of Codex's events: CodexEvents updates the messages; this does what the conversation needs.
    private func handleCodex(_ line: String, onToolResult: @MainActor (String) -> Void) {
        guard var turn = codexTurn else { return }
        let effects = turn.handle(line, messages: &messages)
        codexTurn = turn
        for effect in effects {
            switch effect {
            case .thread(let id):
                guard UUID(uuidString: id) != nil else { continue }
                CodexHistory.remember(id)          // remembered before anything else, so it's always deleted later
                sessionID = id
                persist()        // saved from the start, so a run cut short (quit, crash) still reopens
            case .toolDone(let i):
                refreshNames()
                if i < messages.count { onToolResult(messages[i].text) }
                persist()
            case .finished:
                finishSteps(nil)
                requestName()
                if turn.hadSteps, let t = turnStarted {
                    messages.append(.init(role: .marker, text: "Worked for \(ChatText.duration(Date().timeIntervalSince(t)))"))
                }
            case .failed(let why):
                messages.append(Self.needsSignIn(why) ? .init(role: .error, text: Self.signInMessage(.codex), detail: why)
                                                      : .init(role: .error, text: why))
                reportedError = true
            }
        }
    }

    private func handle(_ line: String, onToolResult: @MainActor (String) -> Void) {
        if codexTurn != nil { handleCodex(line, onToolResult: onToolResult); return }
        guard let d = line.data(using: .utf8), let e = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        switch e["type"] as? String {
        case "system":
            if let s = e["session_id"] as? String { sessionID = s; ChatHistory.remember(s) }
            if e["subtype"] as? String == "init" {
                persist()        // saved from the start, so a run cut short (quit, crash) still reopens
                model = e["model"] as? String
                authFailed = false
                if let k = e["apiKeySource"] as? String, k != "none" { paysPerToken = true }
            }
            if e["subtype"] as? String == "compact_boundary", let m = e["compact_metadata"] as? [String: Any] {
                let before = m["pre_tokens"] as? Int, after = m["post_tokens"] as? Int
                if let after { contextTokens = after }
                let auto = m["trigger"] as? String == "auto"
                messages.append(.init(role: .marker, text: (auto ? "Context was nearly full, so Claude compacted it" : "Compacted the conversation")
                    + (before.flatMap { b in after.map { " (\(ChatText.tokens(b)) → \(ChatText.tokens($0)) tokens)" } } ?? "")))
            }
        case "stream_event":
            guard let ev = e["event"] as? [String: Any] else { return }
            let at = ev["index"] as? Int ?? -1
            switch ev["type"] as? String {
            case "message_start":
                blockItems = [:]            // block indexes restart with every API response
            case "content_block_start":
                guard let block = ev["content_block"] as? [String: Any] else { return }
                switch block["type"] as? String {
                case "text":
                    messages.append(.init(role: .assistant, text: ""))
                    streamingIndex = messages.count - 1
                    blockItems[at] = messages[messages.count - 1].id
                case "thinking", "redacted_thinking":
                    turnHadSteps = true
                    messages.append(.init(role: .thinking, text: "Thinking", status: .running, started: Date()))
                    blockItems[at] = messages[messages.count - 1].id
                case "tool_use":
                    turnHadSteps = true
                    let name = ((block["name"] as? String) ?? "").replacingOccurrences(of: "mcp__library__", with: "")
                    messages.append(.init(role: .tool, text: ChatText.step(name, [:], .running), status: .running, started: Date(),
                                          toolUseID: block["id"] as? String, toolName: name))
                    blockItems[at] = messages[messages.count - 1].id
                default: break
                }
            case "content_block_delta":
                guard let delta = ev["delta"] as? [String: Any] else { return }
                switch delta["type"] as? String {
                case "text_delta":
                    let t = (delta["text"] as? String) ?? ""
                    if let i = streamingIndex, i < messages.count { messages[i].text += t }
                    else { messages.append(.init(role: .assistant, text: t)); streamingIndex = messages.count - 1 }
                case "thinking_delta":      // empty when the model keeps its thinking to itself
                    if let i = index(of: blockItems[at]), let t = delta["thinking"] as? String, !t.isEmpty {
                        if messages[i].output.isEmpty { messages[i].output = [t] } else { messages[i].output[0] += t }
                    }
                default: break
                }
            case "content_block_stop":
                if let i = index(of: blockItems[at]) {
                    if messages[i].role == .assistant { streamingIndex = nil }
                    if messages[i].role == .thinking {
                        messages[i].status = .done
                        messages[i].seconds = messages[i].started.map { Date().timeIntervalSince($0) }
                        messages[i].text = ChatText.thought(messages[i].seconds)
                    }
                } else { streamingIndex = nil }
            default: break
            }
        case "assistant":
            // A failed sign-in arrives as a made-up reply ("Failed to authenticate…") with error authentication_failed
            if e["error"] as? String == "authentication_failed" || e["api_error_status"] as? Int == 401 { authFailed = true }
            // Text and steps arrive through stream events; here: a tool's full input (its goal), and context size.
            if let u = (e["message"] as? [String: Any])?["usage"] as? [String: Any] {
                let n = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"].compactMap { u[$0] as? Int }.reduce(0, +)
                if n > 0 { contextTokens = n }
            }
            let content = ((e["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            for c in content where c["type"] as? String == "tool_use" {
                let name = ((c["name"] as? String) ?? "").replacingOccurrences(of: "mcp__library__", with: "")
                let input = c["input"] as? [String: Any] ?? [:]
                if let i = messages.lastIndex(where: { $0.toolUseID != nil && $0.toolUseID == c["id"] as? String }) {
                    if messages[i].status == .running { messages[i].text = ChatText.step(name, input, .running) }
                    messages[i].input = ChatText.lines(input)
                } else {          // no stream events for it: show it now
                    turnHadSteps = true
                    messages.append(.init(role: .tool, text: ChatText.step(name, input, .running), status: .running, started: Date(),
                                          toolUseID: c["id"] as? String, toolName: name, input: ChatText.lines(input)))
                }
            }
        case "user":
            let content = ((e["message"] as? [String: Any])?["content"] as? [[String: Any]]) ?? []
            for c in content where c["type"] as? String == "tool_result" {
                let id = c["tool_use_id"] as? String
                guard let i = messages.lastIndex(where: { $0.toolUseID != nil && $0.toolUseID == id })
                        ?? messages.lastIndex(where: { $0.role == .tool && $0.status == .running }) else { continue }
                let failed = c["is_error"] as? Bool == true
                // Claude called a tool by its short name ("when"), which Claude Code doesn't know; it tries again with
                // the full one at once. Not a failure the person needs to see.
                if failed, ChatText.resultLines(c["content"]).joined().contains("No such tool available") {
                    messages.remove(at: i)
                    if let s = streamingIndex, s > i { streamingIndex = s - 1 }
                    continue
                }
                let input = ChatText.parsedInput(messages[i].input)
                messages[i].status = failed ? .failed : .done
                messages[i].seconds = messages[i].started.map { Date().timeIntervalSince($0) }
                messages[i].text = ChatText.step(messages[i].toolName ?? "", input, failed ? .failed : .done)
                messages[i].detail = failed ? nil : ChatText.resultSummary(c["content"])      // the title already says it failed
                messages[i].output = ChatText.resultLines(c["content"])
                refreshNames()
                onToolResult(messages[i].text)
                persist()
            }
        case "result":
            if let s = e["session_id"] as? String { sessionID = s; ChatHistory.remember(s) }
            if let c = e["total_cost_usd"] as? Double { costUSD += c }
            if let usage = e["modelUsage"] as? [String: [String: Any]] {
                let main = model.flatMap { usage[$0] } ?? usage.values.max { ($0["outputTokens"] as? Int ?? 0) < ($1["outputTokens"] as? Int ?? 0) }
                if let w = main?["contextWindow"] as? Int, w > 0 { contextWindow = w }
            }
            finishSteps(nil)
            requestName()
            if turnHadSteps, let ms = e["duration_ms"] as? Double ?? (e["duration_ms"] as? Int).map(Double.init) {
                messages.append(.init(role: .marker, text: "Worked for \(ChatText.duration(ms / 1000))"))
            }
            switch e["subtype"] as? String {
            case "error_max_budget_usd":
                messages.append(.init(role: .error, text: "Stopped: this request reached esoji's $\(Self.budgetUSD) limit per message. Try a smaller request."))
                reportedError = true
            case "error_max_turns":
                messages.append(.init(role: .error, text: "Stopped: this request took too many steps. Try a smaller request."))
                reportedError = true
            default:
                if e["is_error"] as? Bool == true, let r = e["result"] as? String {
                    if authFailed || e["api_error_status"] as? Int == 401 || Self.needsSignIn(r) {
                        messages.append(.init(role: .error, text: Self.signInMessage(.claude), detail: r))
                    } else {
                        messages.append(.init(role: .error, text: r))
                    }
                    reportedError = true
                }
            }
        default: break
        }
    }
}
