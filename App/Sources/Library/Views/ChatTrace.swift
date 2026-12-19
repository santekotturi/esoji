import SwiftUI

/// The conversation, with Claude's work shown as a trace (after shadcn's Trace): every step is one line with an icon
/// and a title that says what happened, in the tense of its state: "Searching sunset…" shimmers while it runs,
/// "Searched sunset · 136 found · 2s" when done, "Couldn't search sunset" in red when it failed. Steps between two
/// pieces of text fold under one summary line, open while Claude works and closed once it's done (a click wins).
struct ChatTranscript: View {
    @Environment(AppState.self) private var state

    enum Segment: Identifiable {
        case message(ChatMessage)
        case steps([ChatMessage])
        var id: UUID {
            switch self {
            case .message(let m): m.id
            case .steps(let s): s[0].id
            }
        }
    }

    static func segments(_ messages: [ChatMessage]) -> [Segment] {
        var out: [Segment] = [], run: [ChatMessage] = []
        for m in messages {
            if m.isStep { run.append(m); continue }
            if !run.isEmpty { out.append(.steps(run)); run = [] }
            if m.role == .assistant && m.text.isEmpty { continue }      // a text block that hasn't started yet
            out.append(.message(m))
        }
        if !run.isEmpty { out.append(.steps(run)) }
        return out
    }

    /// The newest reply, once Claude has finished: only its follow-ups are offered as buttons.
    private var latestReply: UUID? {
        state.chat.busy ? nil : state.chat.messages.last(where: { $0.role == .assistant })?.id
    }

    var body: some View {
        let chat = state.chat
        ForEach(Self.segments(chat.messages)) { seg in
            switch seg {
            case .message(let m): MessageRow(message: m, latest: m.id == latestReply).id(m.id)
            case .steps(let s): TraceGroup(steps: s).id(s[0].id)
            }
        }
        if chat.busy && waiting(chat.messages) {
            TraceLine(icon: chat.compacting ? "arrow.down.right.and.arrow.up.left" : "sparkle",
                      title: chat.compacting ? "Compacting the conversation…" : "Thinking…", status: .running, started: chat.turnStarted)
                .id("busy")
        }
    }

    /// Nothing visibly happening yet: no running step and no reply streaming in.
    private func waiting(_ ms: [ChatMessage]) -> Bool {
        guard let last = ms.last(where: { !($0.role == .assistant && $0.text.isEmpty) }) else { return true }
        switch last.role {
        case .user, .marker: return true
        case .tool, .thinking: return last.status != .running
        case .assistant, .error: return false
        }
    }
}

/// Steps that ran together. One step shows as itself; more fold under a summary that follows their state.
struct TraceGroup: View {
    @Environment(AppState.self) private var state
    let steps: [ChatMessage]
    @State private var open: Bool?

    private var running: ChatMessage? { steps.last { $0.status == .running } }
    private var isOpen: Bool { open ?? (running != nil) }

    var body: some View {
        if steps.count == 1 {
            TraceStepRow(step: steps[0])
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Button { withAnimation(.smooth(duration: 0.2)) { open = !isOpen } } label: {
                    TraceLine(icon: running.map(TraceStepRow.icon) ?? "list.bullet", title: summary, description: total,
                              status: running != nil ? .running : failedCount > 0 ? .failed : .done,
                              started: running?.started, chevron: isOpen)
                }
                .buttonStyle(.plain)
                if isOpen {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(steps) { TraceStepRow(step: $0) }
                    }
                    .padding(.leading, 7)
                    .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 1).padding(.vertical, 4) }
                    .padding(.leading, 6)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var tools: [ChatMessage] { steps.filter { $0.role == .tool } }
    private var failedCount: Int { steps.filter { $0.status == .failed }.count }

    /// "Searching sunset…" while it runs (the running step's own title); then "Used 3 tools, 1 failed".
    private var summary: String {
        if let r = running { return state.chat.shown(r.text) }
        if tools.isEmpty { return steps.last.map { state.chat.shown($0.text) } ?? "Thought" }
        var s = "Used \(tools.count) tool\(tools.count == 1 ? "" : "s")"
        if steps.contains(where: { $0.role == .thinking }) { s = "Thought, then " + s.lowercasedFirst }
        if failedCount > 0 { s += ", \(failedCount) failed" }
        return s
    }

    private var total: String? {
        guard running == nil else { return nil }
        let t = steps.compactMap(\.seconds).reduce(0, +)
        return t > 0 ? ChatText.duration(t) : nil
    }
}

/// One step. With details (what it was asked, what came back), it opens to show them. A done "Showed …" step is a
/// link instead: it puts those photos back in the grid.
struct TraceStepRow: View {
    @Environment(AppState.self) private var state
    let step: ChatMessage
    @State private var open: Bool?

    static func icon(_ m: ChatMessage) -> String {
        if m.role == .thinking { return "sparkle" }
        return switch m.toolName ?? "" {
        case "search": "magnifyingglass"
        case "show": "square.grid.2x2"
        case "describe": "text.magnifyingglass"
        case "best_per_moment": "star"
        case "suggest_hearts": "heart.text.square"
        case "plan_album", "plan_living_album": "rectangle.stack.badge.plus"
        case "plan_hearts": "heart"
        case "suggest_for_album", "plan_add_to_album": "plus.rectangle.on.rectangle"
        case "album_context": "rectangle.stack"
        case "library_stats": "chart.bar"
        default: "wrench.and.screwdriver"
        }
    }

    private var hasDetails: Bool { !step.input.isEmpty || !step.output.isEmpty }
    private var isOpen: Bool { open ?? (step.role == .thinking && step.status == .running && !step.output.isEmpty) }

    var body: some View {
        let text = state.chat.shown(step.text)
        let shown = step.status == .done ? state.views.first { "Showed “\($0.title)”" == text } : nil   // newest with that title
        VStack(alignment: .leading, spacing: 4) {
            if let v = shown {
                Button { state.select(.view(v.id)) } label: {
                    TraceLine(icon: Self.icon(step), title: text, description: description, status: step.status, link: true)
                }
                .buttonStyle(.plain)
                .help("Show these photos in the grid again (also under From Chat in the sidebar)")
            } else if hasDetails {
                Button { withAnimation(.smooth(duration: 0.2)) { open = !isOpen } } label: {
                    TraceLine(icon: Self.icon(step), title: text, description: description, status: step.status,
                              started: step.started, chevron: isOpen)
                }
                .buttonStyle(.plain)
            } else {
                TraceLine(icon: Self.icon(step), title: text, description: description, status: step.status, started: step.started)
            }
            if isOpen && hasDetails && shown == nil {
                TraceDetails(step: step)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    /// "136 found · 2s", or just the time.
    private var description: String? {
        guard step.status != .running else { return nil }
        let parts = [step.role == .tool ? step.detail : nil, step.seconds.map { ChatText.duration($0) }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// What a step was asked and what came back, muted, under the line.
struct TraceDetails: View {
    @Environment(AppState.self) private var state
    let step: ChatMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !step.input.isEmpty { section(step.role == .thinking ? nil : "Asked", step.input) }
            if !step.output.isEmpty { section(step.role == .thinking ? nil : "Returned", step.output) }
        }
        .padding(.leading, 22)
        .padding(.bottom, 4)
    }

    private func section(_ title: String?, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title { Text(title).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).textCase(.uppercase) }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                Text(state.chat.shown(l)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The line itself: icon, title (one line, shimmering while running), a quiet description, and a trailing chevron or
/// link arrow. Status is in the words too, not only the colour: "Searching…", "Couldn't search…".
struct TraceLine: View {
    let icon: String
    let title: String
    var description: String? = nil
    var status: ChatMessage.Status = .done
    var started: Date? = nil
    var chevron: Bool? = nil
    var link = false
    /// Long titles wrap (up to 3 lines) with the description underneath, instead of squeezing it.
    var wraps = false

    var body: some View {
        if wraps {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: status == .failed ? "exclamationmark.circle" : icon)
                    .font(.caption).frame(width: 15)
                    .foregroundStyle(status == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(3)
                        .foregroundStyle(status == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                    if let description { Text(description).font(.caption).foregroundStyle(.tertiary).monospacedDigit() }
                }
                if let chevron {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(chevron ? 90 : 0))
                }
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.vertical, 3)
            .contentShape(.rect)
            .accessibilityElement(children: .combine)
        } else {
            line
        }
    }

    private var line: some View {
        HStack(spacing: 7) {
            Image(systemName: status == .failed ? "exclamationmark.circle" : icon)
                .font(.caption)
                .frame(width: 15)
                .foregroundStyle(status == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            Text(title)
                .lineLimit(1).truncationMode(.tail)
                .foregroundStyle(status == .failed ? AnyShapeStyle(.red) : status == .running ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .shimmer(status == .running)
            if status == .running, let started {
                TimelineView(.periodic(from: started, by: 1)) { ctx in
                    let s = ctx.date.timeIntervalSince(started)
                    if s >= 2 { Text(ChatText.duration(s)).foregroundStyle(.tertiary).monospacedDigit() }
                }
            } else if let description {
                Text(description).foregroundStyle(.tertiary).monospacedDigit().lineLimit(1).layoutPriority(-1)
            }
            if let chevron {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(chevron ? 90 : 0))
            }
            if link { Image(systemName: "arrow.up.forward").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary) }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(.vertical, 3)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// A quiet note between turns: "Worked for 34s", "Compacted the conversation".
struct MarkerRow: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Rectangle().fill(.quaternary).frame(height: 1)
            Text(text).font(.caption).foregroundStyle(.tertiary).fixedSize()
            Rectangle().fill(.quaternary).frame(height: 1)
        }
        .padding(.vertical, 2)
    }
}

/// A band of light that sweeps across text while something is running. Still under Reduce Motion: the words
/// already say it's running.
struct Shimmer: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active && !reduceMotion {
            content.overlay {
                TimelineView(.animation) { ctx in
                    let t = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, .white.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: max(40, g.size.width * 0.35))
                            .offset(x: (t * 1.7 - 0.35) * g.size.width)
                    }
                }
                .mask(content)
                .blendMode(.plusLighter)
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

extension View {
    func shimmer(_ active: Bool) -> some View { modifier(Shimmer(active: active)) }
}

/// The side panel while a search is open: what the search box did with your words, as a trace. The quick search on
/// this Mac, then (with search understanding on) how Apple Intelligence or Claude read them, and the chat's own picks
/// for the same words when there are some. Messages below go to the chat as usual.
struct SearchTraceCard: View {
    @Environment(AppState.self) private var state
    @State private var openPlan = false

    var body: some View {
        let t = state.searchTrace
        VStack(alignment: .leading, spacing: 4) {
            Label("This search", systemImage: "magnifyingglass").font(.headline)
            Text("What the search box did with “\(t.query)”. Ask below to go further with \(state.assistant == .off ? "the chat" : state.assistant.short).")
                .font(.caption).foregroundStyle(.secondary).padding(.bottom, 6)

            if let n = t.instantCount {
                TraceLine(icon: "magnifyingglass", title: "Searched on this Mac",
                          description: "\(n.formatted()) matches" + (t.instantSeconds.map { " · " + ChatText.duration($0) } ?? ""))
            } else {
                TraceLine(icon: "magnifyingglass", title: "Searching on this Mac…", status: .running, started: Date())
            }

            if let p = t.planner {
                let ai = p == "assistant" || p == "claude"
                let who = ai ? state.assistant.short : "Apple Intelligence"
                if state.refining {
                    TraceLine(icon: "sparkle", title: "Asking \(who) how to read “\(t.query)”…", status: .running, started: t.refineStarted)
                } else if let u = t.understood {
                    Button { withAnimation(.smooth(duration: 0.2)) { openPlan.toggle() } } label: {
                        TraceLine(icon: "sparkle", title: u, description: refinedDescription(t, who: ai ? state.assistant.short : "on this Mac"),
                                  chevron: openPlan, wraps: true)
                    }
                    .buttonStyle(.plain)
                    if !t.queries.isEmpty {
                        // the on-device model's fan-out: each phrasing was searched too, and every photo kept its best match
                        TraceLine(icon: "arrow.triangle.branch", title: "Also searched \(t.queries.count) other \(t.queries.count == 1 ? "way" : "ways")",
                                  description: t.queries.map { "“\($0)”" }.joined(separator: " · "), wraps: true)
                    }
                    if openPlan {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(t.planLines.enumerated()), id: \.offset) { _, l in
                                Text(l).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            Button("Refine Again") { state.refineAgain() }
                                .buttonStyle(.link).controlSize(.small).padding(.top, 2)
                                .help("Ask \(who) for a new take on these words")
                        }
                        .padding(.leading, 22).padding(.bottom, 4)
                    }
                } else if let e = t.error {
                    TraceLine(icon: "sparkle", title: "Couldn't refine with \(who)", status: .failed)
                    Text(e).font(.caption).foregroundStyle(.secondary).padding(.leading, 22)
                }
            } else if t.instantCount != nil, state.effectivePlanner == "off" {
                if state.searchPlanner == "apple", let why = OnDeviceSearch.unavailableReason {
                    TraceLine(icon: "sparkle", title: "Didn't refine: \(why)", wraps: true)
                } else {
                    TraceLine(icon: "sparkle", title: "Didn't refine: search understanding is off")
                }
                HStack(spacing: 10) {
                    if state.cloudOn && state.assistantInstalled {
                        Button("Refine with \(state.assistant.short)") { state.refineOnce(with: "assistant") }
                            .help("Ask \(state.assistant.short) how to read these words, this once (sends the search text\(state.cloudNames ? " and names" : "") to \(state.assistant.company))")
                        Button("Always Refine") { state.searchPlanner = "assistant"; state.refineOnce(with: "assistant") }
                            .help("Turn search understanding on with \(state.assistant.short) (also in the ↑↓ menu)")
                    } else {
                        Text("Turn it on in the ↑↓ menu for better results.").foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.link).controlSize(.small).font(.caption).padding(.leading, 22)
            }

            if let p = state.pendingRefined {
                Button { state.showRefined() } label: {
                    TraceLine(icon: "arrow.up.circle", title: "Held the refined results while you looked · Show \(p.strong.formatted())", link: true)
                }
                .buttonStyle(.plain)
            }

            if let v = state.chatResultForSearch {
                Button { state.select(.view(v.id)) } label: {
                    TraceLine(icon: "bubble.left.and.text.bubble.right", title: "The chat picked \(v.uuids.count) for “\(v.title)”", link: true)
                }
                .buttonStyle(.plain)
                .help("Open the chat's results for these words, as they were, with the conversation that made them")
            }
        }
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    /// "Codex · 3s · 412 matches", or "as before · Codex" when the earlier understanding was reused.
    private func refinedDescription(_ t: AppState.SearchTrace, who: String) -> String {
        var parts = [state.searchRemembered != nil ? "as before · \(who)" : who]
        if state.searchRemembered == nil, let s = t.refineSeconds { parts.append(ChatText.duration(s)) }
        if let n = t.refinedCount { parts.append("\(n.formatted()) matches") }
        return parts.joined(separator: " · ")
    }
}
