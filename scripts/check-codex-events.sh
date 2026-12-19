#!/bin/zsh
# Feeds recorded `codex exec --json` streams (scripts/fixtures/codex-exec-*.jsonl) through the chat's Codex event
# mapper (App/Sources/Library/Services/CodexEvents.swift) and checks the messages the panel would show.
# codex-exec-tools.jsonl: recorded from Codex 0.166 running esoji's real sandboxed tool server on a synthetic 3-photo
# index; codex-exec-failed-tool.jsonl: recorded against a throwaway tool server whose `broken` tool always fails;
# codex-exec-turn-failed.jsonl: written by hand in Codex's format (a run that retries, then fails signed out).
# Touches no photos, no index and no network.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String) { if !ok { failures += 1; print("FAIL: \(what)") } else { print("ok: \(what)") } }

/// Replays a fixture one second per line, so durations are predictable.
func replay(_ name: String) -> (messages: [ChatMessage], effects: [CodexEvents.Effect], mapper: CodexEvents) {
    let dir = CommandLine.arguments[1]
    let lines = try! String(contentsOfFile: "\(dir)/\(name)", encoding: .utf8).split(separator: "\n").map(String.init)
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var m = CodexEvents(now: t0), messages: [ChatMessage] = [], effects: [CodexEvents.Effect] = []
    for (i, l) in lines.enumerated() { effects += m.handle(l, messages: &messages, now: t0.addingTimeInterval(Double(i + 1))) }
    return (messages, effects, m)
}

do {   // real tool server, synthetic index
    let (ms, fx, m) = replay("codex-exec-tools.jsonl")
    check(fx.first == .thread("00000000-0000-7000-8000-000000000002"), "thread id becomes the session")
    let tools = ms.filter { $0.role == .tool }
    check(tools.map(\.toolName) == ["library_stats", "search", "show", "describe"], "four tool steps, by esoji's tool names")
    check(tools.allSatisfy { $0.status == .done }, "every step done")
    check(tools.map(\.text) == ["Checked the library", "Searched sunset", "Showed “Sunsets”", "Looked at details of 0 photos"], "step titles: \(tools.map(\.text))")
    check(tools[0].output.contains("assets: 3") && tools[0].output.contains("first: 2025-07-01"), "library_stats result summarised: \(tools[0].output)")
    check(!tools.contains { $0.output.joined().contains("Sam Example") }, "aliases, not names, in what came back")
    check(tools[1].input == ["kind: photo", "text: sunset"] && tools[1].detail == "0 found", "search input and result: \(tools[1].input) \(tools[1].detail ?? "-")")
    check(tools[2].detail == "0 in the grid", "show result")
    check(tools.allSatisfy { ($0.seconds ?? 0) == 1 }, "each step timed from its start event")
    let replies = ms.filter { $0.role == .assistant }.map(\.text)
    check(replies.count == 2 && replies[1].hasPrefix("The library has 3 assets"), "two replies, whole")
    check(fx.filter { if case .toolDone = $0 { return true } else { return false } }.count == 4, "a toolDone per step")
    check(fx.last == .finished(.init(input: 91928, cached: 70016, output: 196, reasoning: 0)), "usage at turn end")
    check(m.hadSteps, "turn had steps (so: Worked for …)")
}

do {   // a tool that fails, and a thinking summary
    let (ms, fx, _) = replay("codex-exec-failed-tool.jsonl")
    let tools = ms.filter { $0.role == .tool }
    check(tools.map(\.status) == [.done, .failed, .done], "the broken tool failed, the others didn't")
    check(tools[1].text == "Couldn't use broken" && tools[1].detail == nil && tools[1].output == ["Error executing tool broken"], "failed step: \(tools[1].text) \(tools[1].output)")
    let thinking = ms.filter { $0.role == .thinking }
    check(thinking.count == 1 && thinking[0].output == ["**Listing tool namespaces and names**"] && thinking[0].text == "Thought for 1s", "thinking: \(thinking.map(\.text))")
    if case .finished(let u)? = fx.last { check(u?.reasoning == 24, "reasoning tokens") } else { check(false, "finished") }
}

do {   // retries, then a fatal failure
    let (ms, fx, m) = replay("codex-exec-turn-failed.jsonl")
    check(ms.isEmpty, "retries show nothing")
    check(m.lastError?.hasPrefix("Reconnecting... 2/5") == true, "last retry remembered")
    check(fx.last == .failed("unexpected status 401 Unauthorized"), "turn.failed gives the reason")
    check(!m.hadSteps, "no steps")
}

// the chat's "Worked for" marker uses the same words as for Claude
check(ChatText.duration(72) == "1m 12s" && ChatText.duration(4.4) == "4s", "durations")
print(failures == 0 ? "codex events: all checks passed" : "codex events: \(failures) failed")
exit(failures == 0 ? 0 : 1)
SWIFT
xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 \
  "$root/App/Sources/Library/Services/ChatMessage.swift" "$root/App/Sources/Library/Services/CodexEvents.swift" "$tmp/main.swift" -o "$tmp/check"
"$tmp/check" "$root/scripts/fixtures"
