import AppKit
import SwiftUI

struct ChatPanel: View {
    let searchPresented: Bool

    @Environment(AppState.self) private var state
    @State private var draft = ""
    @FocusState private var focused: Bool
    @State private var newlineKeys = NewlineKeys()

    static let examples = [
        "Make albums of my hikes this summer",
        "Find photos of me running",
        "Best pictures of my dog",
        "Favorite the best of this summer",
        "What did I photograph most in 2025?",
    ]

    var body: some View {
        let chat = state.chat
        VStack(spacing: 0) {
            PaneHeader {
                Spacer()
                Button { state.newChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .help("Start a new conversation")
                Button("Hide Assistant", systemImage: "sidebar.right") { state.showChat = false }
                    .labelStyle(.iconOnly)
                    .buttonBorderShape(.circle)
                    .help("Hide assistant (⌘K)")
            }
            .controlSize(.large)
            .buttonStyle(.glass)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if state.source == .removePerson { RemovePersonPanel() }
                        else if state.source == .albums { AlbumIdeasCard() }
                        else if state.assistant == .off { AssistantOffCard() }
                        else if !state.assistantInstalled {
                            switch state.assistant {
                            case .apple: AppleIntelligenceCard()
                            case .codex: CodexSetupCard()
                            default: ClaudeSetupCard()
                            }
                        }
                        else if !state.chatOn { CloudConsentView(inline: true) }
                        else if state.currentAlbumID != nil { AlbumModeCard(send: send) }
                        else if case .search = state.source { SearchTraceCard() }
                        else if chat.messages.isEmpty { welcome }
                        ChatTranscript()
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(14)
                }
                .scrollEdgeEffectStyle(.soft, for: .all)
                .onChange(of: chat.messages.last?.text) { _, _ in
                    withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: chat.messages.count) { _, _ in
                    withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
            if makingAlbums {
                albumComposer                                       // Suggested Albums: describe one, made on this Mac
            } else if state.source != .removePerson && state.chatOn {   // Remove a Person stays on this Mac: no assistant here
                if state.source == .albums { AlbumsModeSwitch() }
                if chat.contextTokens != nil || !chat.messages.isEmpty || chat.provider == .claude || chat.provider == .codex { ContextBar() }
                composer
            }
        }
        .onAppear { state.refreshAppleAvailability(); newlineKeys.start() }
        .onDisappear { newlineKeys.stop() }
        .onChange(of: focused, initial: true) { _, f in newlineKeys.active = f }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Ask about your library").font(.title3.weight(.semibold))
            Text("Review and apply suggestions to change your library in Photos.")
                .font(.callout).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Self.examples, id: \.self) { example in
                    Divider()
                    Button { send(example) } label: {
                        HStack(spacing: 8) {
                            Text(example)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.turn.down.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .font(.callout)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 6)
    }

    /// On Suggested Albums the box makes an album unless the person switched it to the assistant (only possible with it on).
    private var makingAlbums: Bool {
        state.source == .albums && !(state.albumsTalkToAssistant && state.chatOn && state.assistantInstalled)
    }

    private var albumComposer: some View {
        @Bindable var state = state
        let busy = state.suggestingAlbums
        return VStack(spacing: 0) {
            if state.chatOn && state.assistantInstalled { AlbumsModeSwitch() }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Describe an album: the dog's best beach days, sunsets from the van…", text: $state.albumPrompt, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .focused($focused)
                    .onSubmit(makeAlbum)
                    .disabled(busy)
                    .frame(minHeight: RoundSendButton.size)
                    .padding(.leading, 12)
                if busy { ProgressView().controlSize(.small).frame(height: RoundSendButton.size) }
                RoundSendButton(icon: "plus", prominent: true,
                                disabled: busy || state.albumPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                action: makeAlbum)
                    .keyboardShortcut(searchPresented ? nil : KeyboardShortcut(.return, modifiers: []))
                    .help("Make this album. It keeps itself up to date, and it's made on this Mac.")
            }
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
            .padding(12)
        }
    }

    private func makeAlbum() {
        let t = state.albumPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !state.suggestingAlbums else { return }
        state.suggestMoreAlbums("prompt", text: t)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            let ready = state.assistantInstalled
            TextField(state.currentAlbumID != nil ? "Ask about adding to “\(state.albumTitle ?? "this album")”…"
                      : state.source == .albums ? "Ask \(state.assistant.short) for album ideas…" : "Ask esoji…", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit { send(draft) }
                .disabled(!ready)
                .frame(minHeight: RoundSendButton.size)
                .padding(.leading, 12)
            if state.chat.busy {
                RoundSendButton(icon: "stop.fill", prominent: false, disabled: false) { state.chat.stop() }
                    .help("Stop")
            } else {
                RoundSendButton(icon: "arrow.up", prominent: true, disabled: draft.trimmingCharacters(in: .whitespaces).isEmpty) { send(draft) }
                    .keyboardShortcut(searchPresented ? nil : KeyboardShortcut(.return, modifiers: []))
                    .help("Send")
            }
        }
        .padding(6)
        .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary) }
        .padding(12)
    }

    private func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        draft = ""
        state.sendChat(t)
    }
}

/// Return sends; Shift-Return and Option-Return put a new line in the message box, where the cursor is.
@MainActor
final class NewlineKeys {
    /// The chat's message box has the focus.
    var active = false
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.active, e.keyCode == 36 || e.keyCode == 76 else { return e }      // Return, Enter
            let mods = e.modifierFlags.intersection([.shift, .option, .command, .control])
            guard mods == .shift || mods == .option, let tv = NSApp.keyWindow?.firstResponder as? NSTextView,
                  !tv.hasMarkedText() else { return e }
            tv.insertNewlineIgnoringFieldEditor(nil)
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// Suggested Albums: whether the message box makes an album here on this Mac or talks with the assistant.
struct AlbumsModeSwitch: View {
    @Environment(AppState.self) private var state

    var body: some View {
        @Bindable var state = state
        HStack {
            Picker("", selection: $state.albumsTalkToAssistant) {
                Label("Make an Album", systemImage: "plus.rectangle.on.rectangle").tag(false)
                Label("Ask \(state.assistant.short)", systemImage: "sparkles").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            .help("Make an Album: esoji makes it from your description, on this Mac. Ask \(state.assistant.short): talk it over with \(state.assistant.short).")
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }
}

/// How full the conversation is, with Compact and Clear. Claude Code also compacts by itself when it's nearly full.
/// Codex doesn't report its context size to esoji and compacts by itself: only Clear.
struct ContextBar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let chat = state.chat
        let used = chat.contextTokens ?? 0, window = chat.contextWindow ?? 0
        let frac = window > 0 ? min(1, Double(used) / Double(window)) : 0
        let tint: Color = frac > 0.9 ? .red : frac > 0.7 ? .orange : .accentColor
        HStack(spacing: 8) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 2.5)
                Circle().trim(from: 0, to: frac).stroke(tint, style: .init(lineWidth: 2.5, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: 14, height: 14)
            Group {
                if chat.provider == .codex { Text("Codex · context managed by Codex") }
                else if chat.provider == .apple && chat.contextTokens == nil { Text("On this Mac · context starts with your first message") }
                else if chat.contextTokens == nil { Text("Context: starts with your first message") }
                else if window > 0 { Text("\(ChatText.tokens(used)) of \(ChatText.tokens(window)) context · \(Int((frac * 100).rounded()))%") }
                else { Text("\(ChatText.tokens(used)) tokens of context") }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .help(help(used: used, window: window))
            Spacer(minLength: 4)
            if chat.provider == .claude || chat.provider == .codex {
                // the model Claude Code said it used, else what esoji asks for; change it in Settings > Assistant
                Text(AssistantModel.caption(chat.provider, reported: chat.provider == .claude ? chat.model : nil))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .help("The model and effort \(chat.provider.short) uses for this chat. Change them in Settings > Assistant.")
            }
            if chat.provider == .claude || chat.provider == .apple {
                Button("Compact") { state.chat.compact() }
                    .disabled(chat.busy || chat.contextTokens == nil)
                    .help(chat.provider == .apple
                          ? "Carry on from a short recap of the conversation so far. Frees context; the recap keeps the last few requests and replies. (/compact)"
                          : "Summarise the conversation so far and keep going from the summary. Frees context; Claude keeps the gist. (/compact)")
            }
            Button("Clear") { Task { await state.chat.reset() } }
                .disabled(chat.messages.isEmpty && chat.contextTokens == nil)
                .help("Start over with an empty context, and delete this conversation from this Mac, with its transcript. Its From Chat results stay. (/clear)")
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .font(.caption)
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }

    private func help(used: Int, window: Int) -> String {
        if state.chat.provider == .codex {
            return "Codex keeps this conversation's context and compacts it by itself when it gets long."
        }
        if state.chat.provider == .apple {
            return "Tokens Apple Intelligence holds for this conversation, on this Mac: esoji's instructions, the tools, your messages, its replies and short tool results. Its context is small; near the limit, esoji carries on from a short recap by itself."
        }
        var s = "Tokens Claude reads on every message in this conversation: esoji's instructions, the tools, your messages, its replies and what the tools returned."
        if window > 0 { s += " The model's limit is \(ChatText.tokens(window)); near it, Claude Code compacts by itself." }
        if state.chat.costUSD > 0 { s += String(format: " About $%.2f so far at API prices.", state.chat.costUSD) }
        return s
    }
}

struct MessageRow: View {
    @Environment(AppState.self) private var state
    let message: ChatMessage
    /// The newest reply: its follow-ups show as buttons (older ones just drop them).
    var latest = false

    /// Claude's reply and the follow-ups it offered (<followups> one per line </followups>, see the system prompt).
    /// While the block is still streaming in, it's hidden.
    static func splitFollowups(_ text: String) -> (body: String, followups: [String]) {
        guard let start = text.range(of: "<followups>") else { return (text, []) }
        let body = String(text[..<start.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: "</followups>") else { return (body, []) }
        let items = rest[..<end.lowerBound].split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-•*0123456789. ")) }
            .filter { !$0.isEmpty && $0.count <= 120 }
        return (body, Array(items.prefix(4)))
    }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 40)
                Text(Self.userText(message.text))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .glassEffect(.regular.tint(.accentColor.opacity(0.35)), in: .rect(cornerRadius: 16))
            }
        case .assistant:
            let parts = Self.splitFollowups(state.chat.shown(message.text))
            VStack(alignment: .leading, spacing: 6) {
                Text(Self.markdown(parts.body))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if latest && !parts.followups.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(parts.followups, id: \.self) { f in
                            Button { state.sendChat(f) } label: {
                                Label(f, systemImage: "arrow.turn.down.right")
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                            .help("Send this to the chat")
                        }
                    }
                    .padding(.top, 2)
                }
                if let step = message.undoStep {
                    Button { state.undoSetStep(step) } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(.glass).controlSize(.small)
                }
            }
        case .tool, .thinking:
            TraceStepRow(step: message)
        case .marker:
            MarkerRow(text: message.text)
        case .error:
            VStack(alignment: .leading, spacing: 4) {
                Label(message.text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                if let d = message.detail { Text(d).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(6) }
            }
            .font(.callout)
        }
    }

    /// Your message as you typed it, line breaks and all, with "- " or "* " list lines shown as bullets.
    static func userText(_ s: String) -> String {
        s.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let body = line.drop { $0 == " " || $0 == "\t" }
            guard body.hasPrefix("- ") || body.hasPrefix("* ") else { return String(line) }
            return String(line[..<body.startIndex]) + "• " + body.dropFirst(2)
        }.joined(separator: "\n")
    }

    /// Bold, italics and code from Claude's reply, but no links: a reply is shaped by text from the library (album
    /// titles, places) that could tell Claude to put names and places into a link, and one click would send them to
    /// that site. A link shows as its text followed by its address, so nothing is hidden and nothing opens.
    static func markdown(_ s: String) -> AttributedString {
        guard var a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(s)
        }
        for run in a.runs.reversed() {
            guard let url = run.link else { continue }
            a[run.range].link = nil
            if String(a[run.range].characters) != url.absoluteString {
                a.insert(AttributedString(" (\(url.absoluteString))"), at: run.range.upperBound)
            }
        }
        return a
    }
}


/// The chat panel while an album is open: what the album is about (inferred, and your words), and finding
/// photos that belong in it. Chat messages here are about this album.
struct AlbumModeCard: View {
    @Environment(AppState.self) private var state
    @FocusState private var descFocused: Bool
    let send: (String) -> Void

    var body: some View {
        @Bindable var state = state
        let title = state.albumTitle ?? "this album"
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Add to “\(title)”", systemImage: "plus.rectangle.on.rectangle").font(.headline)
                Spacer()
            }
            if let inferred = state.albumContext["inferred"] as? String, !inferred.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Looks like").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(inferred).font(.callout)
                }
            } else {
                Text("Reading the album…").font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("What belongs in it?").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                TextField(state.albumSuggestion ?? "Describe what belongs in this album", text: $state.albumDescription, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($descFocused)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .glassEffect(.regular, in: .rect(cornerRadius: 12))
                    .overlay(alignment: .bottomTrailing) {
                        if state.albumDescription.isEmpty && state.albumSuggestion != nil {
                            Button { _ = state.acceptAlbumSuggestion() } label: {
                                Text("⇥ to use").font(.caption2.weight(.semibold))
                            }
                            .buttonStyle(.glass).controlSize(.mini)
                            .padding(5)
                            .help("Use this suggestion (Tab)")
                        }
                    }
                    .onSubmit { state.findPhotosForAlbum() }
                    .onChange(of: descFocused) { _, f in state.descriptionFocused = f }
                    .onDisappear { state.descriptionFocused = false }
                Text(state.albumSuggestion != nil && state.albumDescription.isEmpty
                     ? "Suggested from the album's photos (metadata only). Tab to use it, or write your own."
                     : "Saved with the album. esoji uses it together with the album's photos.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Button { state.findPhotosForAlbum() } label: {
                HStack {
                    if state.findingForAlbum { ProgressView().controlSize(.small) }
                    Label("Find Photos to Add", systemImage: "sparkle.magnifyingglass")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(state.findingForAlbum)
            if !state.albumSuggestions.isEmpty { AlbumSuggestionsGrid() }
            GlassEffectContainer(spacing: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(["Only photos from this year", "More like the newest ones in it", "What's missing from this album?"], id: \.self) { e in
                        Button { send(e) } label: { Text(e).frame(maxWidth: .infinity, alignment: .leading) }
                            .buttonStyle(.glass)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}


/// Suggestions for the open album, in the side panel: click to untick, double-click to open, Add to finish.
struct AlbumSuggestionsGrid: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let all = state.albumSuggestions
        let items = Array(all.prefix(state.albumShown))
        let kept = items.filter { !state.unticked.contains($0.uuid) }.count
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    // Add adds the ticked ones you've seen; the rest of what was found waits for Show More
                    Text("\(kept) ticked to add").font(.subheadline.weight(.semibold)).monospacedDigit()
                    Text(all.count > items.count ? "Showing \(items.count) of \(all.count) found · click to untick · ask to refine (\"remove the ones with white frames\")"
                                                 : "Click to untick · double-click to open · ask to refine")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Review in Grid") { if let id = state.albumPlanID { state.select(.plan(id)) } }
                    .buttonStyle(.glass).controlSize(.small)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 180), spacing: 4)], spacing: 4) {
                ForEach(items) { a in SuggestionTile(asset: a, ticked: !state.unticked.contains(a.uuid)) }
            }
            .opacity(state.refiningSet ? 0.5 : 1)
            .overlay { if state.refiningSet { ProgressView().controlSize(.small) } }
            if all.count > items.count {
                Button("Show \(min(25, all.count - items.count)) More (\(all.count - items.count) left)") { state.albumShown += 25 }
                    .buttonStyle(.glass).controlSize(.small)
                    .frame(maxWidth: .infinity)
            }
            Button { state.addSuggestionsToAlbum() } label: {
                HStack {
                    if state.applying { ProgressView().controlSize(.small) }
                    Label("Add \(kept) to Album", systemImage: "plus")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .disabled(kept == 0 || state.applying)
            if let e = state.planError { Text(e).font(.caption).foregroundStyle(.red) }
        }
    }
}

private struct SuggestionTile: View {
    @Environment(AppState.self) private var state
    let asset: Asset
    let ticked: Bool
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 6))
            .opacity(ticked ? 1 : 0.3)
            .overlay(alignment: .topLeading) {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ticked ? Color.accentColor : .black.opacity(0.3))
                    .padding(4)
            }
            .contentShape(.rect)
            .onTapGesture(count: 2) { state.viewer = asset }
            .onTapGesture { state.toggleTick(asset.uuid) }
            .task(id: asset.uuid) { image = await ThumbCache.shared.image(asset.uuid, side: 300) }
    }
}


/// Shown instead of the chat when Claude Code is the chosen assistant but isn't on this Mac: what it's for, and how to install it.
struct ClaudeSetupCard: View {
    @State private var copied: String?
    private let claude = ClaudeCode.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("The chat needs Claude Code", systemImage: "terminal").font(.headline)
            Text("esoji's chat runs Claude Code on this Mac and sends your questions and photo details (dates, places, scene words, and names if you allow it) to Anthropic, never the photos themselves. It stays off until you turn it on. Search, suggestions, albums and duplicates all work without it.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            step(1, "Open Terminal and paste this:", command: ClaudeCode.installCommand)
            HStack(spacing: 8) {
                Button { ClaudeCode.openTerminal() } label: { Label("Open Terminal", systemImage: "apple.terminal") }
                    .buttonStyle(.glass)
                Link("Other ways to install", destination: ClaudeCode.guide).font(.caption)
            }
            step(2, "Or, with Homebrew:", command: ClaudeCode.brewCommand)
            step(3, "Then type claude in Terminal once and sign in with your Claude account.", command: nil)
            Text("Prefer Codex? Choose it in Settings > Assistant.").font(.caption).foregroundStyle(.tertiary)
            HStack(spacing: 8) {
                Button { Task { await claude.check() } } label: {
                    HStack {
                        if claude.checking { ProgressView().controlSize(.small) }
                        Label("Check Again", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.glassProminent)
                if claude.checked && !claude.installed {
                    Text("Not found yet.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private func step(_ n: Int, _ text: String, command: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(n). \(text)").font(.callout)
            if let command {
                HStack(spacing: 6) {
                    Text(command).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: .rect(cornerRadius: 8))
                    Button { ClaudeCode.copy(command); copied = command } label: {
                        Image(systemName: copied == command ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy")
                }
            }
        }
    }
}

/// Shown instead of the chat when Codex is the chosen assistant but isn't on this Mac (or is too old, or signed out).
struct CodexSetupCard: View {
    @State private var copied: String?
    private let codex = CodexCLI.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("The chat needs Codex", systemImage: "terminal").font(.headline)
            Text("With Codex chosen, esoji's chat runs OpenAI's Codex on this Mac and sends your questions and photo details (dates, places, scene words, and names if you allow it) to OpenAI, never the photos themselves. It stays off until you turn it on. Search, suggestions, albums and duplicates all work without it.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            SetupStep(n: 1, text: "Open Terminal and paste one of these:", command: CodexCLI.npmCommand, copied: $copied)
            SetupStep(n: nil, text: nil, command: CodexCLI.brewCommand, copied: $copied)
            SetupStep(n: nil, text: nil, command: CodexCLI.installCommand, copied: $copied)
            HStack(spacing: 8) {
                Button { ClaudeCode.openTerminal() } label: { Label("Open Terminal", systemImage: "apple.terminal") }
                    .buttonStyle(.glass)
                Link("Other ways to install", destination: CodexCLI.guide).font(.caption)
            }
            SetupStep(n: 2, text: "Then run codex login in Terminal once and sign in with your ChatGPT account.", command: "codex login", copied: $copied)
            HStack(spacing: 8) {
                Button { Task { await codex.check() } } label: {
                    HStack {
                        if codex.checking { ProgressView().controlSize(.small) }
                        Label("Check Again", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.glassProminent)
                if codex.checked && !codex.installed {
                    Text("Not found yet.").font(.caption).foregroundStyle(.secondary)
                } else if codex.checked && !codex.versionOK {
                    Text("Needs Codex \(CodexCLI.minimumVersion.map(String.init).joined(separator: ".")) or newer.").font(.caption).foregroundStyle(.secondary)
                } else if codex.checked && codex.signedIn == false {
                    Text("Not signed in yet.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Prefer Claude Code? Choose it in Settings > Assistant.").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

/// One install step: a sentence and a command to copy.
struct SetupStep: View {
    let n: Int?
    let text: String?
    let command: String?
    @Binding var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let text { Text((n.map { "\($0). " } ?? "") + text).font(.callout) }
            if let command {
                HStack(spacing: 6) {
                    Text(command).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: .rect(cornerRadius: 8))
                    Button { ClaudeCode.copy(command); copied = command } label: {
                        Image(systemName: copied == command ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy")
                }
            }
        }
    }
}

/// Shown instead of the chat when the assistant is Apple Intelligence but it can't run on this Mac right now.
struct AppleIntelligenceCard: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("The chat needs Apple Intelligence", systemImage: "apple.intelligence").font(.headline)
            Text(OnDeviceSearch.unavailableReason ?? "Apple Intelligence is ready.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("With Apple Intelligence, esoji's chat runs entirely on this Mac: nothing leaves it, and it works with Wi-Fi off. It needs a Mac with Apple silicon and Apple Intelligence turned on in System Settings > Apple Intelligence & Siri. Search, suggestions, albums and duplicates all work without it.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button { state.refreshAppleAvailability() } label: { Label("Check Again", systemImage: "arrow.clockwise") }
                    .buttonStyle(.glassProminent)
                if !state.appleAvailable { Text("Not available yet.").font(.caption).foregroundStyle(.secondary) }
            }
            Text("Prefer Claude Code or Codex? Choose one in Settings > Assistant.").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }
}

/// Shown instead of the chat when no assistant is chosen.
struct AssistantOffCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("No assistant is chosen", systemImage: "sparkles").font(.headline)
            Text("esoji's chat can run on Apple Intelligence on this Mac, where nothing leaves the Mac, or use Claude Code (Anthropic) or Codex (OpenAI) if you have one. Those two ask before anything is sent, and get text only, never your photos. Search, suggestions, albums and duplicates all work without a chat.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            AssistantPicker(includeOff: false).pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .padding(.vertical, 4)
    }
}

/// The composer's round button (send, stop, make): a circle exactly as tall as one line of the field, so with the
/// bar's even padding it sits centred; when the text grows to more lines it stays at the bottom, by the last line.
struct RoundSendButton: View {
    static let size: CGFloat = 30
    let icon: String
    let prominent: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(prominent && !disabled ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .frame(width: Self.size, height: Self.size)
                .background(Circle().fill(prominent && !disabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .animation(.smooth(duration: 0.15), value: disabled)
    }
}
