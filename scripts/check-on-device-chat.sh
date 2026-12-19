#!/bin/zsh
# Runs a few turns of the chat on Apple Intelligence (App/Sources/Library/Services/OnDeviceChat.swift) against the real
# sandboxed tool server (ToolServerClient: `taste mcp` inside sandbox.sb, started exactly as the app starts it) on a
# SYNTHETIC 63-photo index in a throwaway folder (scripts/fixtures/on-device-chat-index.py). Prints each turn's tool
# calls, reply, latency and context use, the proposals the tools wrote, and any network socket esoji's processes held.
# Touches no photos, not the real index, and sends nothing anywhere.
# Usage: scripts/check-on-device-chat.sh ["a message" ...]
#   "/new" starts a new chat; "/compact" compacts; a message starting "!stop-before " or "!stop-after " has Apple's
#   guardrail stop the reply before the model calls a tool, or after its tools ran (to check the fallback).
#   ESOJI_CHECK_EVAL=scripts/fixtures/on-device-chat-eval.txt: the messages from a file (a blank line: a new chat).
#   ESOJI_CHECK_OLD=<commit>: the chat (OnDeviceChat.swift) as it was at that commit, to compare toolsets.
#   ESOJI_CHECK_WINDOW=2600: plan against a smaller context, to see the session carry on from a recap.
#   ESOJI_CHECK_BENCH=cases.json ESOJI_CHECK_JSONL=out.jsonl ESOJI_CHECK_SUPPORT=<folder>: the benchmark's cases
#   (scripts/bench/chat_bench.py runs this; each case a new chat), one JSON line per turn, on the folder's index.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
# not under $TMPDIR (the sandbox lets the server write there; the real index never lives there)
if [[ -n "${ESOJI_CHECK_SUPPORT:-}" ]]; then       # a folder the benchmark prepared (index.sqlite, truth.json): kept
  support=$ESOJI_CHECK_SUPPORT
  trap 'rm -rf "$tmp"' EXIT
else
  support=$(mktemp -d "$HOME/Library/Caches/esoji-on-device-check-XXXXXX")
  trap 'rm -rf "$tmp" "$support"' EXIT
  (cd "$root/taste" && uv run --quiet python ../scripts/fixtures/on-device-chat-index.py "$support") 2>/dev/null
fi
echo '{"provider": "apple", "claude": false, "codex": false, "names": false}' > "$support/cloud.json"

cat > "$tmp/main.swift" <<'SWIFT'
import Foundation
import FoundationModels

/// The app's Paths, pointed at the synthetic index and this checkout (the real one reads Application Support).
enum Paths {
    static let support = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CHECK_SUPPORT"]!)
    static let repo = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CHECK_REPO"]!)
    static var bundledTaste: URL? { nil }
    static var tasteProject: URL { repo.appendingPathComponent("taste") }
    static var tasteEnvironment: URL { repo.appendingPathComponent("taste/.venv") }
    static let index = support.appendingPathComponent("index.sqlite")
    static var schema: URL { repo.appendingPathComponent("schema/index.sql") }
    static var uv: String? { nil }                                  // (Subprocess.taste, unused here)
    static var workerEnvironment: [String: String] { [:] }
}

func s(_ t: TimeInterval) -> String { String(format: "%.1fs", t) }

@main struct Check {
    @MainActor static func main() async {
        if let why = OnDeviceSearch.unavailableReason { print("unavailable: \(why)"); exit(2) }
        var prompts = Array(CommandLine.arguments.dropFirst())
        if let f = ProcessInfo.processInfo.environment["ESOJI_CHECK_EVAL"], let text = try? String(contentsOfFile: f, encoding: .utf8) {
            prompts = text.components(separatedBy: "\n").filter { !$0.hasPrefix("#") }.map { $0.trimmingCharacters(in: .whitespaces) }
                .map { $0.isEmpty ? "/new" : $0 }
        }
        let defaults = prompts.isEmpty
        if defaults {
            prompts = ["pictures of the beach", "dont include pictures of vans", "now just the ones with Sam in them", "/compact",
                       "/new", "how many photos of dogs do I have", "show me sunsets from last summer",
                       "make an album of the best beach photos"]
        }
        if let w = ProcessInfo.processInfo.environment["ESOJI_CHECK_WINDOW"].flatMap(Int.init) {
            OnDeviceChat.windowOverride = w
            print("planning against a \(w)-token window (ESOJI_CHECK_WINDOW)")
        }
        if #available(macOS 27.0, *) { print("model: \(SystemLanguageModel.default.variant.displayName)") }
        print("context: \(SystemLanguageModel.default.contextSize) tokens")
        // the same environment ChatService gives every tool server (toolServerEnv)
        let conv = UUID().uuidString
        var env = ["LIBRARY_INDEX": Paths.index.path, "LIBRARY_SCHEMA": Paths.schema.path, "TOKENIZERS_PARALLELISM": "false",
                   "ESOJI_CONVERSATION": conv, "HF_HUB_OFFLINE": "1", "PYTHONDONTWRITEBYTECODE": "1"]
        if let today = ProcessInfo.processInfo.environment["ESOJI_TODAY"] { env["ESOJI_TODAY"] = today }    // the benchmark's fixed day
        let t0 = Date()
        do {
            let client = try ToolServerClient.launch(env: env).get()
            try await client.start()
            print("tool server: started in \(s(Date().timeIntervalSince(t0))), offers \(client.tools.map(\.name).joined(separator: ", "))")
            var started: [UUID: Date] = [:]
            let report: (OnDeviceChat.Event) -> Void = { e in
                switch e {
                case .toolStarted(let id, let name, let args):
                    started[id] = Date()
                    print("  → \(name) \(args)")
                case .toolFinished(let id, let name, _, let result, let failed):
                    let took = started[id].map { s(Date().timeIntervalSince($0)) } ?? "?"
                    print("  ← \(name) \(failed ? "FAILED " : "")(\(took)): \(OnDeviceChat.clip(failed ? result : OnDeviceChat.brief(name, result), 300))")
                case .restarted(let before, let why):
                    print("  ⟳ session restarted from a recap (\(why); was \(before.map(String.init) ?? "?") tokens)")
                }
            }
            var chat = try OnDeviceChat(client: client, earlier: [], onEvent: report)
            if #available(macOS 26.4, *) {
                let m = SystemLanguageModel.default
                let i = (try? await m.tokenCount(for: Instructions(OnDeviceChat.instructions()))) ?? -1
                let tools = (try? await m.tokenCount(for: OnDeviceChat.specs.map { spec in
                    FixedTool(name: spec.name, description: spec.about, parameters: try! spec.schema()) as any Tool })) ?? -1
                print("fixed cost: instructions \(i) tokens, tool definitions \(tools) tokens")
            }
            if let bench = ProcessInfo.processInfo.environment["ESOJI_CHECK_BENCH"] {
                try await Bench.run(cases: bench, out: ProcessInfo.processInfo.environment["ESOJI_CHECK_JSONL"]!, client: client, conv: conv)
                client.close()
                return
            }
            for var p in prompts {
                if p == "/new" {
                    chat = try OnDeviceChat(client: client, earlier: [], onEvent: report)
                    print("\n──── new chat")
                    continue
                }
                #if NEW_TOOLS
                if p.hasPrefix("!stop-before ") { OnDeviceChat.checkDecline = .before; p = String(p.dropFirst(13)); print("\n(Apple's guardrail will stop this reply before any tool)") }
                if p.hasPrefix("!stop-after ") { OnDeviceChat.checkDecline = .after; p = String(p.dropFirst(12)); print("\n(Apple's guardrail will stop this reply after its tools)") }
                #endif
                if p == "/compact" {
                    print("\n» /compact")
                    await chat.compact()
                    print("  context after compact: \(chat.tokens.map(String.init) ?? "?") of \(chat.window)")
                    continue
                }
                print("\n» \(p)")
                let t = Date()
                var first: TimeInterval?
                let reply: String
                do {
                    reply = try await chat.respond(to: p) { text in if first == nil && !text.isEmpty { first = Date().timeIntervalSince(t) } }
                } catch {
                    print("  error (\(s(Date().timeIntervalSince(t)))): \(OnDeviceChat.message(error)) [\(String(describing: error).prefix(300))]")
                    continue
                }
                print("  reply: \(reply)")
                print("  took \(s(Date().timeIntervalSince(t))) (first text after \(first.map(s) ?? "-")); context \(chat.tokens.map(String.init) ?? "?") of \(chat.window) tokens")
            }
            if defaults, let first = prompts.first {
                let t = Date()
                print("\nchat title: \(await OnDeviceChat.title(for: first) ?? "-") (\(s(Date().timeIntervalSince(t))))")
            }
            client.close()
        } catch {
            print("FAILED: \(OnDeviceChat.message(error))")
            exit(1)
        }
    }
}

/// The benchmark (scripts/bench/chat_bench.py): each case a new chat, each turn one JSON line with the tool calls,
/// the reply, timings and context. A turn may select photos first ("select": positions in the grid's latest set), as
/// a person does before "more like these"; the set is made the way the app makes it (IndexStore.photoSet).
enum Bench {
    struct Call: Encodable { var name: String; var args: String; var result: String; var failed: Bool; var secs: Double }
    struct Line: Encodable {
        var id: String; var turn: Int; var say: String; var t0: Double; var t1: Double; var first: Double?
        var calls: [Call]; var reply: String; var error: String?; var tokens: Int?; var window: Int
        var restarted: [String]; var selection: [String]?
    }

    @MainActor static func run(cases path: String, out: String, client: ToolServerClient, conv: String) async throws {
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [[String: Any]]
        FileManager.default.createFile(atPath: out, contents: nil)
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: out))
        for c in cases {
            let id = c["id"] as! String
            var calls: [Call] = [], restarted: [String] = [], started: [UUID: Date] = [:]
            var grid: String?          // the set the grid shows (the app's show call)
            let chat = try OnDeviceChat(client: client, earlier: [], onEvent: { e in
                switch e {
                case .toolStarted(let id, _, _): started[id] = Date()
                case .toolFinished(let id, let name, let args, let result, let failed):
                    calls.append(Call(name: name, args: args, result: String(result.prefix(4000)), failed: failed,
                                      secs: started[id].map { Date().timeIntervalSince($0) } ?? 0))
                    if name == "show", !failed, let a = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any] {
                        grid = a["photos"] as? String
                    }
                case .restarted(_, let why): restarted.append("\(why)")
                }
            })
            print("\n──── \(id)")
            for (n, t) in ((c["turns"] as? [[String: Any]]) ?? []).enumerated() {
                let say = t["say"] as! String
                calls = []; restarted = []
                var selection: (handle: String, uuids: [String])?
                if let pos = t["select"] as? [Int], let g = grid { selection = select(pos, from: g, conv: conv) }
                if say == "/compact" { await chat.compact(); continue }
                print("» \(say)\(selection.map { " [selected \($0.handle)]" } ?? "")")
                let t0 = Date()
                var first: Double?
                var reply = "", err: String?
                do {
                    reply = try await chat.respond(to: say, selection: selection?.handle) { text in
                        if first == nil && !text.isEmpty { first = Date().timeIntervalSince(t0) }
                    }
                } catch { err = OnDeviceChat.message(error) }
                let t1 = Date()
                for k in calls { print("  \(k.name) \(k.args.prefix(200))") }
                print("  reply: \(reply.isEmpty ? err ?? "" : reply)")
                let line = Line(id: id, turn: n, say: say, t0: t0.timeIntervalSince1970, t1: t1.timeIntervalSince1970, first: first,
                                calls: calls, reply: reply, error: err, tokens: chat.tokens, window: chat.window,
                                restarted: restarted, selection: selection?.uuids)
                var data = try JSONEncoder().encode(line)
                data.append(0x0A)
                file.write(data)
            }
        }
        try file.close()
    }

    /// A set of the photos at these positions of a set, as the app makes one for the grid's selection.
    static func select(_ positions: [Int], from set: String, conv: String) -> (String, [String])? {
        func sql(_ q: String) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            p.arguments = [Paths.index.path, q]
            let pipe = Pipe()
            p.standardOutput = pipe
            try? p.run()
            p.waitUntilExit()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let value = sql("SELECT value FROM chat_handles WHERE conv = '\(conv)' AND kind = 'set' AND handle = '\(set)'")
        guard let ids = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String] else { return nil }
        let pick = positions.filter { $0 < ids.count }.map { ids[$0] }
        guard !pick.isEmpty, let d = try? JSONSerialization.data(withJSONObject: pick), let json = String(data: d, encoding: .utf8) else { return nil }
        let n = Int(sql("SELECT COUNT(*) FROM chat_handles WHERE conv = '\(conv)' AND kind = 'set'")) ?? 0
        let h = "S\(n + 1)"
        _ = sql("INSERT INTO chat_handles(conv, handle, kind, value, created) VALUES ('\(conv)', '\(h)', 'set', '\(json)', \(Date().timeIntervalSince1970))")
        return (h, pick)
    }
}

/// A tool definition only, to count what the tool list costs in context.
struct FixedTool: Tool {
    typealias Arguments = GeneratedContent
    let name: String
    let description: String
    let parameters: GenerationSchema
    func call(arguments: GeneratedContent) async throws -> String { "" }
}
SWIFT

S=$root/App/Sources/Library/Services
chat="$S/OnDeviceChat.swift"; flags=(-D NEW_TOOLS)
if [[ -n "${ESOJI_CHECK_OLD:-}" ]]; then
  git -C "$root" show "${ESOJI_CHECK_OLD}:App/Sources/Library/Services/OnDeviceChat.swift" > "$tmp/OnDeviceChat.swift"
  chat="$tmp/OnDeviceChat.swift"; flags=()
  echo "comparing: the chat as it was at $ESOJI_CHECK_OLD"
fi
xcrun swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos26.0 ${flags[@]} \
  "$chat" "$S/OnDeviceSearch.swift" "$S/ToolServerClient.swift" "$S/AgentSandbox.swift" "$S/Subprocess.swift" \
  "$S/ChatMessage.swift" "$tmp/main.swift" -o "$tmp/check"

# every network socket held by the check or anything it started, sampled while it runs
CHECK_SUPPORT=$support CHECK_REPO=$root "$tmp/check" "$@" &
pid=$!
: > "$tmp/sockets"
while kill -0 $pid 2>/dev/null; do
  pids=$( { echo $pid; for c in $(pgrep -P $pid); do echo $c; pgrep -P $c; done; } 2>/dev/null || true)
  lsof -nP -a -i -p "$(echo $pids | tr ' \n' ',,' | sed 's/,*$//')" 2>/dev/null | tail -n +2 >> "$tmp/sockets" || true
  sleep 0.5
done
wait $pid || rc=$?

echo "\nproposals the tools wrote (nothing in Photos changes without a person's click):"
sqlite3 "$support/index.sqlite" "SELECT '  plan ' || id || ': ' || kind || ' “' || title || '”, ' || json_array_length(items) || ' photos' FROM plans; SELECT '  view ' || id || ': “' || title || '”, ' || json_array_length(uuids) || ' photos' FROM views;"
if [[ -s "$tmp/sockets" ]]; then echo "network sockets seen:"; sort -u "$tmp/sockets"; else echo "network sockets seen: none (only the stdio pipe)"; fi
exit ${rc:-0}
