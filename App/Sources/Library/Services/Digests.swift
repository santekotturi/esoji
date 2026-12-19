import AppKit
import CoreGraphics
import Foundation
import IOKit.ps
import ServiceManagement
import UserNotifications

/// Morning esoji and Weekly esoji: when to prepare and deliver them. What's in them is the worker's
/// (taste/digest.py, `taste digest`): it computes the current period's digest once and says which notifications are due.
///
/// How a digest gets made (see docs/digests.md):
/// - Nightly, while esoji is open: an NSBackgroundActivityScheduler offers work about hourly at background priority,
///   so macOS picks a quiet moment. Only between 2 am and the morning delivery, on AC power, with the Mac idle, and once
///   a night, it updates the index (new photos embedded and ranked). When that finishes, the digest is computed.
/// - Whenever the index finishes updating (launch, new photos, the nightly run), `taste digest` runs: if the current
///   period's digest isn't made yet (from 2 am on its day) it's made now, which is also the catch-up after a night
///   with esoji closed. A digest is made once per day or week and notified once.
/// - At the delivery time (a timer) and on wake: a digest made overnight is notified; one not made yet first gets an
///   index update.
/// Nothing here wakes the Mac or keeps it awake, and nothing here can change Photos: digests are proposals until the
/// person opens a section and applies it (scripts/check-safety.sh).
@MainActor
final class DigestScheduler: NSObject, UNUserNotificationCenterDelegate {
    static let shared = DigestScheduler()

    var onOpen: (() -> Void)?                  // a notification was clicked: show the page
    var onChange: (() -> Void)?                // a digest was made or notified: refresh the page and sidebar
    var reindex: (() -> Void)?                 // bring the index up to date (AppState.reindex)
    var indexing: (() -> Bool)?                // the index is updating right now

    private var timer: Timer?
    private var nightly: NSBackgroundActivityScheduler?
    private var ticking = false
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        UNUserNotificationCenter.current().delegate = self
        let a = NSBackgroundActivityScheduler(identifier: "com.santekotturi.esoji.nightly")
        a.repeats = true
        a.interval = 60 * 60
        a.tolerance = 30 * 60
        a.qualityOfService = .background       // macOS holds background work for a good moment and never wakes for it
        a.schedule { done in
            Task { @MainActor in
                DigestScheduler.shared.nightlyOffer()
                done(.finished)
            }
        }
        nightly = a
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in DigestScheduler.shared.deliveryTime() }
        }
        scheduleTimer()
    }

    /// Settings changed: new delivery times.
    func settingsChanged() { scheduleTimer() }

    // MARK: When

    /// The index is up to date: make what's due and post what's due.
    func indexFinished() { Task { await tick(prepare: true) } }

    /// A delivery time (or the Mac woke): post a digest made overnight; one not made yet waits for an index update,
    /// and indexFinished makes and posts it.
    func deliveryTime() {
        Task {
            let waiting = await tick(prepare: false)
            if !waiting.isEmpty && indexing?() != true { reindex?() }
            scheduleTimer()
        }
    }

    /// Offered by NSBackgroundActivityScheduler about hourly. Works at most once a night, after 2 am and before the
    /// earliest delivery, only on AC power, with the Mac idle for 10 minutes and Low Power Mode off.
    private func nightlyOffer() {
        guard DigestSettings.anyOn, indexing?() != true else { return }
        let now = Date(), cal = Calendar.current
        let minutes = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)
        let night = Self.dayKey(now)
        guard minutes >= 2 * 60, minutes < DigestSettings.earliestDelivery,
              UserDefaults.standard.string(forKey: "DigestNightlyRan") != night,
              Self.onACPower, Self.idleSeconds >= 600, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        UserDefaults.standard.set(night, forKey: "DigestNightlyRan")
        AppLog.write("digest: nightly index update")
        reindex?()          // when it finishes, indexFinished makes the digest
    }

    private func scheduleTimer() {
        timer?.invalidate()
        guard let next = DigestSettings.nextDelivery(after: Date()) else { return }
        let t = Timer(fire: next.addingTimeInterval(5), interval: 0, repeats: false) { _ in
            Task { @MainActor in DigestScheduler.shared.deliveryTime() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Runs `taste digest`; posts its notifications. Returns the kinds waiting for an index update.
    @discardableResult
    private func tick(prepare: Bool) async -> [String] {
        guard DigestSettings.anyOn, !ticking else { return [] }
        ticking = true
        defer { ticking = false }
        guard let r = await Self.run(DigestSettings.arguments + [prepare ? "--prepare" : "--no-prepare"]) else { return [] }
        let notes = (r["notify"] as? [[String: Any]]) ?? []
        for n in notes {
            guard let title = n["title"] as? String, let body = n["body"] as? String, let id = n["id"] as? Int else { continue }
            await post(id: id, title: title, body: body)
        }
        let prepared = (r["prepared"] as? [[String: Any]]) ?? []
        if !prepared.isEmpty || !notes.isEmpty {
            AppLog.write("digest: made \(prepared.compactMap { $0["kind"] as? String }), notified \(notes.count)")
            onChange?()
        }
        return (r["waiting"] as? [String]) ?? []
    }

    private static func run(_ args: [String]) async -> [String: Any]? {
        guard let p = Subprocess.taste(["digest"] + args) else { return nil }
        let box = LastLine()
        p.onLine = { box.set($0) }
        let exited = AsyncStream<(Int32, String)> { cont in p.onExit = { cont.yield(($0, $1)); cont.finish() } }
        do { try p.start() } catch { AppLog.write("digest: could not start: \(error)"); return nil }
        for await (code, tail) in exited {
            guard code == 0, let d = box.get()?.data(using: .utf8) else {
                AppLog.write("digest: exit \(code): \(AppLog.safeTail(tail, limit: 400))")
                return nil
            }
            return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        }
        return nil
    }

    // MARK: Notifications

    /// Asked only when the person turns a digest on. Alerts and a badge, no sound: a quiet morning note.
    static func askPermission() async -> Bool {
        let c = UNUserNotificationCenter.current()
        let s = await c.notificationSettings()
        if s.authorizationStatus == .authorized || s.authorizationStatus == .provisional { return true }
        if s.authorizationStatus == .denied { return false }
        return (try? await c.requestAuthorization(options: [.alert, .badge])) ?? false
    }

    static func permissionDenied() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    /// Counts only (the worker writes them): no names, places or photo content on the lock screen.
    private func post(id: Int, title: String, body: String) async {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.threadIdentifier = "esoji-digest"
        c.userInfo = ["digest": id]
        do { try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "digest-\(id)", content: c, trigger: nil)) }
        catch { AppLog.write("digest: notification not posted: \(error.localizedDescription)") }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            NSApp.activate()
            DigestScheduler.shared.onOpen?()
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    // MARK: The Mac's state

    static var onACPower: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return true }
        return (type as String) == kIOPMACPowerKey
    }

    /// Seconds since the last keyboard, mouse or trackpad event.
    static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0) ?? .mouseMoved)
    }

    static func dayKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    // MARK: Open at login

    static var opensAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    static func setOpensAtLogin(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}

private final class LastLine: @unchecked Sendable {
    private let lock = NSLock()
    private var line: String?
    func set(_ s: String) { lock.withLock { line = s } }
    func get() -> String? { lock.withLock { line } }
}

/// The person's choices (Settings > Morning esoji). Off by default.
enum DigestSettings {
    static let dailyOnKey = "DigestDailyOn", dailyMinutesKey = "DigestDailyMinutes"
    static let weeklyOnKey = "DigestWeeklyOn", weeklyDayKey = "DigestWeeklyDay", weeklyMinutesKey = "DigestWeeklyMinutes"

    static var dailyOn: Bool { UserDefaults.standard.bool(forKey: dailyOnKey) }
    static var weeklyOn: Bool { UserDefaults.standard.bool(forKey: weeklyOnKey) }
    static var anyOn: Bool { dailyOn || weeklyOn }
    /// Minutes after midnight; daily 8:00 and weekly 18:00 unless changed.
    static var dailyMinutes: Int { (UserDefaults.standard.object(forKey: dailyMinutesKey) as? Int) ?? 8 * 60 }
    static var weeklyMinutes: Int { (UserDefaults.standard.object(forKey: weeklyMinutesKey) as? Int) ?? 18 * 60 }
    /// Calendar weekday: Sunday 1 ... Saturday 7. Sunday unless changed.
    static var weeklyDay: Int { (UserDefaults.standard.object(forKey: weeklyDayKey) as? Int) ?? 1 }

    /// The nightly run stops at the earliest delivery of the day (7 am at the latest).
    static var earliestDelivery: Int { min(7 * 60, dailyOn ? dailyMinutes : 24 * 60, weeklyOn ? weeklyMinutes : 24 * 60) }

    static func hm(_ m: Int) -> String { String(format: "%02d:%02d", m / 60, m % 60) }

    /// `taste digest` options. Python counts weekdays from Monday 0 to Sunday 6.
    static var arguments: [String] {
        [dailyOn ? "--daily-on" : "--no-daily-on", "--daily-at", hm(dailyMinutes),
         weeklyOn ? "--weekly-on" : "--no-weekly-on", "--weekly-day", String((weeklyDay + 5) % 7), "--weekly-at", hm(weeklyMinutes)]
    }

    static func nextDelivery(after now: Date) -> Date? {
        let cal = Calendar.current
        var next: [Date] = []
        if dailyOn, let d = cal.nextDate(after: now, matching: DateComponents(hour: dailyMinutes / 60, minute: dailyMinutes % 60),
                                         matchingPolicy: .nextTime) { next.append(d) }
        if weeklyOn, let d = cal.nextDate(after: now, matching: DateComponents(hour: weeklyMinutes / 60, minute: weeklyMinutes % 60, weekday: weeklyDay),
                                          matchingPolicy: .nextTime) { next.append(d) }
        return next.min()
    }
}
