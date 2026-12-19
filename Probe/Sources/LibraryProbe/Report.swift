import Foundation

/// A Markdown report built up section by section, plus a pass/fail list for the PRD's *verify* items.
final class Report {
    enum Verdict: String { case yes = "✅ yes", no = "❌ no", blocked = "⚠️ blocked", partial = "🟡 partly" }

    private var lines: [String] = []
    private var verdicts: [(item: String, verdict: Verdict, note: String)] = []

    func h2(_ title: String) { lines.append(""); lines.append("## \(title)"); lines.append("") }
    func line(_ text: String) { lines.append(text) }
    func bullet(_ text: String) { lines.append("- \(text)") }

    func table(_ header: [String], _ rows: [[String]]) {
        guard !rows.isEmpty else { lines.append("_(none)_"); return }
        lines.append("| " + header.joined(separator: " | ") + " |")
        lines.append("|" + header.map { _ in " --- " }.joined(separator: "|") + "|")
        for row in rows { lines.append("| " + row.joined(separator: " | ") + " |") }
    }

    func verify(_ item: String, _ verdict: Verdict, _ note: String) {
        verdicts.append((item, verdict, note))
    }

    func markdown(title: String) -> String {
        var out = ["# \(title)", "", "Generated \(ISO8601DateFormatter().string(from: Date())). Read-only: nothing in Photos was changed.", ""]
        out.append("## Verify items from the PRD")
        out.append("")
        out.append("| Item | Result | Note |")
        out.append("| --- | --- | --- |")
        for v in verdicts { out.append("| \(v.item) | \(v.verdict.rawValue) | \(v.note) |") }
        return (out + lines).joined(separator: "\n") + "\n"
    }
}

func fmt(_ seconds: Double) -> String {
    if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
    if seconds < 120 { return String(format: "%.1f s", seconds) }
    if seconds < 7200 { return String(format: "%.0f min", seconds / 60) }
    return String(format: "%.1f h", seconds / 3600)
}
