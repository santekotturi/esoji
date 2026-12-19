import Foundation
import XCTest
@testable import EsojiCore

/// Daily esoji (Digest, the daily digest's hearts) on a small made-up library: always runs.
final class DigestTests: XCTestCase {

    /// Each rule of digest.hearts: the window (first_seen, else created), favorites, screenshots, videos, the 60th
    /// percentile, one per moment unless the second is above the 85th, one per near-duplicate group, turned down in
    /// "hearts" or a lens, already in a hearts plan, a look-alike of a favorite in its moment, and the cap.
    func testHeartsFollowEveryRule() throws {
        let (store, now) = try library()
        let got = try Digest.hearts(store, since: now - 86400, until: now)
        XCTAssertEqual(got, ["best", "second", "dupB", "other", "late"])
        // the cap
        var r = Digest.daily
        r.heartsCap = 2
        XCTAssertEqual(try Digest.hearts(store, since: now - 86400, until: now, rules: r), ["best", "second"])
        // a "Not this one" from the deck (hearts) leaves; taken back, it returns
        try Feedback.reject(store, ["other"], context: "hearts")
        XCTAssertFalse(try Digest.hearts(store, since: now - 86400, until: now).contains("other"))
        try Feedback.undoReject(store, ["other"], context: "hearts")
        XCTAssertTrue(try Digest.hearts(store, since: now - 86400, until: now).contains("other"))
        // nothing was written by asking
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM digests"), 0)
    }

    func testWindowStartsWhereTheLastDigestEndedAndNeverReachesPastAWeek() throws {
        let (store, now) = try library()
        let first = try Digest.window(store, period: "2026-11-18", now: now)
        XCTAssertEqual(first.since, now - 86400)
        XCTAssertEqual(first.until, now)
        try store.db.run("INSERT INTO digests(kind, period, since, until, sections, counts, created) VALUES ('daily', '2026-11-16', 0, ?, '{}', '{}', 0)", now - 2 * 86400)
        XCTAssertEqual(try Digest.window(store, period: "2026-11-18", now: now).since, now - 2 * 86400)
        try store.db.run("UPDATE digests SET until = ?", now - 30 * 86400)
        XCTAssertEqual(try Digest.window(store, period: "2026-11-18", now: now).since, now - 7 * 86400)
        // a weekly digest or a later daily one doesn't count
        try store.db.run("INSERT INTO digests(kind, period, since, until, sections, counts, created) VALUES ('weekly', '2026-11-17', 0, ?, '{}', '{}', 0)", now - 3600)
        try store.db.run("INSERT INTO digests(kind, period, since, until, sections, counts, created) VALUES ('daily', '2026-11-19', 0, ?, '{}', '{}', 0)", now - 60)
        XCTAssertEqual(try Digest.window(store, period: "2026-11-18", now: now).since, now - 7 * 86400)
    }

    func testPrepareStoresOncePerDayAndPrunesWhatLeftTheLibrary() throws {
        let (store, now) = try library()
        let made = try Digest.prepare(store, period: "2026-11-18", now: now)
        XCTAssertEqual(made.hearts, ["best", "second", "dupB", "other", "late"])
        XCTAssertNil(made.opened)
        // made once: a second call (even later, with more photos) returns the stored one
        try store.db.run("INSERT INTO assets(uuid, created, first_seen, kind, favorite, moment, suggest, suggest_pct) VALUES ('newer', ?, ?, 0, 0, 40, 9, 0.99)", now, now + 10)
        XCTAssertEqual(try Digest.prepare(store, period: "2026-11-18", now: now + 20).hearts, made.hearts)
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM digests"), 1)
        XCTAssertEqual(store.db.scalarInt("SELECT json_extract(counts, '$.hearts') FROM digests"), 5)
        // the next day starts where it ended
        let next = try Digest.prepare(store, period: "2026-11-19", now: now + 86400)
        XCTAssertEqual(next.since, now)
        XCTAssertEqual(next.hearts, ["newer"])
        XCTAssertEqual(try Digest.latest(store)?.period, "2026-11-19")
        try Digest.markOpened(store, id: next.id, now: now + 86401)
        try Digest.markOpened(store, id: next.id, now: now + 99999)
        XCTAssertEqual(try Digest.latest(store)?.opened, now + 86401)
        // an empty day is stored too (the day counts as done), with no hearts section
        let empty = try Digest.prepare(store, period: "2026-11-20", now: now + 2 * 86400)
        XCTAssertEqual(empty.hearts, [])
        XCTAssertEqual(store.db.scalarInt("SELECT COUNT(*) FROM digests WHERE period = '2026-11-20' AND sections = '{}'"), 1)
        // a photo that left the library leaves every digest
        try store.db.run("DELETE FROM assets WHERE uuid = 'second'")
        XCTAssertEqual(try Digest.prune(store), 1)
        XCTAssertEqual(try Digest.get(store, period: "2026-11-18")?.hearts, ["best", "dupB", "other", "late"])
        XCTAssertEqual(store.db.scalarInt("SELECT json_extract(counts, '$.hearts') FROM digests WHERE period = '2026-11-18'"), 4)
        XCTAssertEqual(try Digest.prune(store), 0)
        // digests older than 120 days go when the next one is made
        try store.db.run("UPDATE digests SET created = ? WHERE period = '2026-11-18'", now - 121 * 86400)
        try Digest.prepare(store, period: "2026-11-21", now: now + 3 * 86400)
        XCTAssertNil(try Digest.get(store, period: "2026-11-18"))
    }

    func testPendingCountsWindowPhotosWithoutAScore() throws {
        let (store, now) = try library()
        XCTAssertEqual(Digest.pending(store, since: now - 86400, until: now), 1)          // "unscored"
        try store.db.run("UPDATE assets SET suggest = 0, suggest_pct = 0 WHERE uuid = 'unscored'")
        XCTAssertEqual(Digest.pending(store, since: now - 86400, until: now), 0)
    }

    func testCurrentPeriodFromTwoInTheMorning() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let at = { (h: Int) in cal.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: h, minute: 30))!.timeIntervalSince1970 }
        XCTAssertNil(Digest.currentPeriod(now: at(1), calendar: cal))
        XCTAssertEqual(Digest.currentPeriod(now: at(2), calendar: cal), "2026-11-18")
        XCTAssertEqual(Digest.currentPeriod(now: at(23), calendar: cal), "2026-11-18")
    }

    // MARK: helpers

    /// Photos of one day; suggest is the score, the pct its percentile. Moment 1: "best", a weaker "weak" (one per
    /// moment) and "second" above the 85th; moment 2: "dupA" and "dupB" in one near-duplicate group (only the best);
    /// moment 3: a favorite and "lookalike", the same picture; moment 4: "other"; plus photos each rule leaves out.
    private func library() throws -> (IndexStore, Double) {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-digest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        let store = try IndexStore(path: d.appendingPathComponent("index.sqlite"))
        let now = 1_795_000_000.0
        // uuid, created offset, first_seen offset (nil: none), kind, favorite, screenshot, moment, dup, suggest, pct
        let rows: [(String, Double, Double?, Int, Int, Int, Int, Int?, Double?, Double?)] = [
            ("best", -3600, nil, 0, 0, 0, 1, nil, 3.0, 0.99),
            ("weak", -3500, nil, 0, 0, 0, 1, nil, 2.0, 0.70),
            ("second", -3400, nil, 0, 0, 0, 1, nil, 2.5, 0.90),
            ("dupA", -3000, nil, 0, 0, 0, 2, 7, 1.0, 0.80),
            ("dupB", -2990, nil, 0, 0, 0, 2, 7, 1.5, 0.82),
            ("fav", -2000, nil, 0, 1, 0, 3, nil, 2.8, 0.95),
            ("lookalike", -1990, nil, 0, 0, 0, 3, nil, 2.7, 0.94),
            ("other", -1000, nil, 0, 0, 0, 4, nil, 1.2, 0.75),
            ("late", -90 * 86400, -600, 0, 0, 0, 5, nil, 1.1, 0.65),      // taken long ago, first seen today
            ("seenBefore", -500, -3 * 86400, 0, 0, 0, 6, nil, 5.0, 0.999), // first seen before the window
            ("old", -2 * 86400, nil, 0, 0, 0, 7, nil, 5.0, 0.999),
            ("video", -900, nil, 1, 0, 0, 8, nil, 5.0, 0.999),
            ("shot", -800, nil, 0, 0, 1, 9, nil, 5.0, 0.999),
            ("low", -700, nil, 0, 0, 0, 10, nil, 4.0, 0.59),
            ("rejected", -600, nil, 0, 0, 0, 11, nil, 4.0, 0.98),
            ("planned", -500, nil, 0, 0, 0, 12, nil, 4.0, 0.98),
            ("unscored", -400, nil, 0, 0, 0, 13, nil, nil, nil),
        ]
        try store.db.transaction {
            for r in rows {
                try store.db.run("""
                    INSERT INTO assets(uuid, created, first_seen, kind, favorite, is_screenshot, moment, dup_group, suggest, suggest_pct)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, r.0, now + r.1, r.2.map { now + $0 }, r.3, r.4, r.5, r.6, r.7, r.8, r.9)
            }
        }
        var a = [Float](repeating: 0.01, count: Vectors.defaultDim); a[0] = 1
        var b = [Float](repeating: 0.01, count: Vectors.defaultDim); b[1] = 1
        try store.writeEmbeddings([("fav", Vectors.normalized(a)), ("lookalike", Vectors.normalized(a)), ("other", Vectors.normalized(b))], model: "test")
        try Feedback.reject(store, ["rejected"], context: "lens:nature")
        try store.db.run("INSERT INTO plans(kind, title, items, created) VALUES ('hearts', 'Morning esoji', ?, 0)", #"[{"uuid": "planned"}]"#)
        return (store, now)
    }
}
