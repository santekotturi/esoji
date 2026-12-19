import Foundation

/// A plain-text log of what esoji did (index steps, counts, errors) at
/// ~/Library/Application Support/Library/esoji.log. No photos or file names, just steps and numbers,
/// so someone testing esoji can send it when something goes wrong.
enum AppLog {
    static let url = Paths.support.appendingPathComponent("esoji.log")
    private static let lock = NSLock()
    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    /// A worker's last error output, made fit for a log people send on: the home folder becomes "~", and a Python
    /// error keeps where it happened and its type but not its message, which can quote a search or a name. The
    /// message can run over several lines and the tail can start partway through a traceback, so from the first
    /// sign of one only the traceback's own lines are kept: its header, its indented frames, and each error's type.
    static func safeTail(_ tail: String, limit: Int) -> String {
        let errorLine = /^([A-Za-z_][A-Za-z0-9_.]*(?:Error|Exception|Warning|Exit|Interrupt|Failure))\b/
        var python = false          // a traceback has been seen
        var frames = false          // inside one: indented lines are its frames, not an error's message
        var kept: [String] = []
        for raw in tail.replacingOccurrences(of: NSHomeDirectory(), with: "~").split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            if line.hasPrefix("Traceback (most recent call last)") {
                python = true; frames = true; kept.append(line)
            } else if line.hasPrefix("  File \"") {
                python = true; frames = true; kept.append(line)
            } else if frames, line.hasPrefix(" ") {
                kept.append(line)                                   // the source line under a frame
            } else if let m = line.firstMatch(of: errorLine) {
                python = true; frames = false
                kept.append("\(m.1) (message left out)")
            } else if python {
                frames = false                                      // the rest of an error's message
            } else {
                kept.append(line)                                   // not Python: uv's own output and the like
            }
        }
        return String(kept.joined(separator: "\n").suffix(limit))
    }

    static func write(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int, size > 2_000_000 {
            try? fm.removeItem(at: url.deletingPathExtension().appendingPathExtension("old.log"))
            try? fm.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("old.log"))
        }
        let text = "\(stamp.string(from: Date()))  \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(text.data(using: .utf8)!); try? h.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}
