import AppKit

/// Asks GitHub for the latest release of esoji and offers to open its page. Two ways in:
/// - esoji > Check for Updates…: always answers (a new version, up to date, or why it couldn't check).
/// - automatically (Settings > Updates, on by default): at launch and when esoji comes to the front, at most once every
///   24 hours, quietly: only a newer version shows anything, and "Later" keeps that version quiet for 3 days.
/// Either way the only thing sent is one HTTPS request for GitHub's public latest-release page of this repository
/// (api.github.com), with an "esoji/<version>" User-Agent: nothing about the person, their Mac or their photos.
/// scripts/check-safety.sh (section 10) holds this file to that.
@MainActor
enum UpdateCheck {
    static let repo = "santekotturi/esoji"
    static let autoKey = "EsojiCheckForUpdates"            // Settings > Updates; on unless turned off
    private static let lastCheckKey = "EsojiUpdateLastCheck", laterKey = "EsojiUpdateLaterVersion", laterUntilKey = "EsojiUpdateLaterUntil"
    static let interval: TimeInterval = 24 * 60 * 60
    static let quietAfterLater: TimeInterval = 3 * 24 * 60 * 60

    static var automatic: Bool { (UserDefaults.standard.object(forKey: autoKey) as? Bool) ?? true }
    static var current: String { (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0" }
    /// The git commit this build came from ("dda4c51", "dda4c51-dirty"), or nil for a build without one.
    static var commit: String? { (Bundle.main.object(forInfoDictionaryKey: "EsojiCommit") as? String).flatMap { $0.isEmpty ? nil : $0 } }
    /// "0.1 (dda4c51)": what About esoji and the log show, so a report says exactly which build it came from.
    static var versionAndCommit: String { commit.map { "\(current) (\($0))" } ?? current }

    static func run() {
        Task {
            let result = await latest()
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
            let alert = NSAlert()
            switch result {
            case .success(let r) where isNewer(r.version, than: current):
                offer(r)
                return
            case .success, .failure(.noReleases):
                alert.messageText = "esoji is up to date"
                alert.informativeText = "You have \(current), the latest version."
            case .failure(let e):
                alert.messageText = "Couldn't check for updates"
                alert.informativeText = e.message
                alert.alertStyle = .warning
            }
            alert.runModal()
        }
    }

    private static var checking = false

    /// The automatic check: at launch and whenever esoji comes to the front. Does nothing if it's turned off or ran in
    /// the last 24 hours (a failed check counts, so a Mac offline doesn't retry every time). Says nothing unless
    /// there's a newer version the person hasn't put off with Later in the last 3 days.
    static func checkAutomatically(now: Date = Date()) {
        guard automatic, !checking, NSApp.isActive else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date, now.timeIntervalSince(last) < interval, last <= now { return }
        checking = true
        UserDefaults.standard.set(now, forKey: lastCheckKey)
        Task {
            defer { checking = false }
            guard case .success(let r) = await latest(), isNewer(r.version, than: current) else { return }
            if UserDefaults.standard.string(forKey: laterKey) == r.version,
               let until = UserDefaults.standard.object(forKey: laterUntilKey) as? Date, Date() < until { return }
            AppLog.write("update: esoji \(r.version) is available (have \(current))")
            offer(r)
        }
    }

    /// "esoji X is available — Download / Later". Later keeps the automatic check quiet about X for 3 days.
    private static func offer(_ r: Release) {
        let alert = NSAlert()
        alert.messageText = "esoji \(r.version) is available"
        alert.informativeText = "You have \(current). Download the new version, then drag it into Applications to replace this one. Your index and settings stay."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(r.page)
        } else {
            UserDefaults.standard.set(r.version, forKey: laterKey)
            UserDefaults.standard.set(Date().addingTimeInterval(quietAfterLater), forKey: laterUntilKey)
        }
    }

    struct Release { let version: String; let page: URL }
    struct Failure: Error, Equatable {
        let message: String
        static let noReleases = Failure(message: "No release has been published yet.")
    }

    static func latest() async -> Result<Release, Failure> {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("esoji/\(current)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { return .failure(.noReleases) }
            guard code == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String,
                  let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
                  page.host == "github.com" else {
                return .failure(.init(message: "GitHub answered with something unexpected (\(code)). Try again later."))
            }
            return .success(Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, page: page))
        } catch {
            return .failure(.init(message: error.localizedDescription))
        }
    }

    /// "0.10" is newer than "0.9"; missing parts count as 0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }
}
