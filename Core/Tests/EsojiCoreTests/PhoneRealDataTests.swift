import Darwin
import Foundation
import XCTest
@testable import EsojiCore

/// The phone's real flat index, copied read-only to ~/Library/Caches/esoji-phone-index/ (vectors.f32, ids.txt,
/// meta.txt; see iPhone/README.md). It holds private photo ids, so it lives outside the repo and this test skips
/// without it. Prints timings and sizes only, never ids.
final class PhoneRealDataTests: XCTestCase {
    static let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/esoji-phone-index")

    func testRealPhoneIndex() async throws {
        try XCTSkipUnless(FlatIndex.exists(in: Self.dir), "no copy of the phone's index in \(Self.dir.path)")
        let signature = try XCTUnwrap(FlatIndex.signature(in: Self.dir))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-phone-real-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let dest = work.appendingPathComponent("index.sqlite")

        let before = try FileManager.default.attributesOfItem(atPath: Self.dir.appendingPathComponent(FlatIndex.vectorsFile).path)
        let r = try FlatIndex.migrate(from: Self.dir, to: dest, signature: signature)
        print(String(format: "REAL migration: %d rows -> %d photos (%d skipped, %d duplicates) in %.2f s; verified %d vectors, max |error| %.2e",
                     r.rows, r.written, r.skipped, r.duplicates, r.seconds, r.checked, r.maxError))
        let after = try FileManager.default.attributesOfItem(atPath: Self.dir.appendingPathComponent(FlatIndex.vectorsFile).path)
        XCTAssertEqual(before[.modificationDate] as? Date, after[.modificationDate] as? Date)
        XCTAssertEqual(r.written + r.skipped + r.duplicates, r.rows)
        let size = (try FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int) ?? 0
        print(String(format: "REAL index file: %.1f MB (flat vectors %.1f MB)", Double(size) / 1e6, Double(r.rows * 768 * 4) / 1e6))

        // Same top results: the old search (float32 dot product) and the converted index, 30 photos as queries.
        let flat = try FlatIndex.Flat(Self.dir, dim: 768)
        let store = try IndexStore(path: dest)
        var top1 = 0, overlap = 0.0
        var q = [Float](repeating: 0, count: 768)
        let flatMat = Vectors(ids: flat.ids.map(FlatIndex.uuid), storage: flat.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(flat.count * 768)) })
        let m0 = footprintMB()
        let t0 = Date()
        var all = try store.loadVectors()
        let loadSeconds = Date().timeIntervalSince(t0)
        print(String(format: "REAL loadVectors: %d x 768 in %.2f s, footprint +%.0f MB", all.count, loadSeconds, footprintMB() - m0))
        for k in 0..<30 {
            flat.row(k * flat.count / 30, into: &q)
            let a = flatMat.topK(q, k: 20).map { flatMat.ids[$0.index] }, b = all.topK(q, k: 20).map { all.ids[$0.index] }
            if a.first == b.first { top1 += 1 }
            overlap += Double(Set(a).intersection(b).count) / 20
        }
        print(String(format: "REAL search parity (30 queries): same top-1 %d/30, top-20 overlap %.3f", top1, overlap / 30))
        XCTAssertGreaterThanOrEqual(top1, 29)
        all = Vectors()

        // Asset rows for every photo (synthetic dates and favorites; PhotoKit isn't here): the launch reconcile's SQL part.
        let uuids = flat.ids.map(FlatIndex.uuid)
        var seed: UInt64 = 7
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }
        var recs = uuids.enumerated().map { i, u in
            AssetRecord(uuid: u, created: 1.5e9 + Double(i) * 6000 * rnd(), kind: 0, isScreenshot: rnd() < 0.05, favorite: rnd() < 0.04,
                        width: 4032, height: 3024, duration: 0, lat: rnd() < 0.7 ? 37 + rnd() : nil, lon: -122 + rnd(), burst: nil)
        }
        for i in 0..<1500 { recs.append(AssetRecord(uuid: "VIDEO-\(i)", created: 1.5e9 + rnd() * 2e8, kind: 1, isScreenshot: false, favorite: false,
                                                     width: 1920, height: 1080, duration: 30 * rnd())) }
        var t = Date()
        var rec = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 500))
        print(String(format: "REAL reconcile, first: %d rows in %.2f s", rec.inserted, Date().timeIntervalSince(t)))
        t = Date()
        rec = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 500))
        print(String(format: "REAL reconcile, nothing changed: %.2f s (%d written)", Date().timeIntervalSince(t), rec.updated + rec.inserted))
        for i in stride(from: 0, to: 3000, by: 30) { recs[i].favorite.toggle() }
        t = Date()
        rec = try store.reconcileAssets(recs, missing: .remove(maxEmbeddings: 500))
        print(String(format: "REAL reconcile, 100 favorites changed: %.2f s (%d written)", Date().timeIntervalSince(t), rec.updated))
        try store.saveQuality(uuids.prefix(20000).map { ($0, QualityScore(overall: rnd() * 2 - 1, utility: rnd() < 0.03), nil) })

        // The library search loads once, and the ranking pass reuses its matrix.
        let m1 = footprintMB()
        t = Date()
        let lib = try SearchLibrary(store: store, screenshotPictures: true)
        print(String(format: "REAL SearchLibrary: %d items in %.2f s, footprint +%.0f MB", lib.ids.count, Date().timeIntervalSince(t), footprintMB() - m1))
        var texts: [String: [Float]] = [:]
        for (i, s) in (Taste.beautyPositive + Taste.beautyNegative + Engine.generic + ["query"]).enumerated() {
            flat.row(i * 997 % flat.count, into: &q); texts[s] = q
        }
        let tv = TextVectors(texts)
        let m2 = footprintMB()
        t = Date()
        let s = try Taste.rankAndWrite(store, vectors: tv, matrix: lib.mat)
        print(String(format: "REAL ranking pass (taste, beauty, suggest, percentiles, dup groups): %d photos in %.2f s, keeper %@, footprint +%.0f MB",
                     s.ids.count, Date().timeIntervalSince(t), s.keeper == nil ? "no" : "yes", footprintMB() - m2))
        let plan = Plan.normalize(["text": .string("query")])
        t = Date()
        let ranked = try lib.rank(plan, vectors: tv)
        print(String(format: "REAL engine rank of one query over %d items: %.0f ms, %d strong", lib.ids.count, Date().timeIntervalSince(t) * 1000, ranked.strong))
        print(String(format: "REAL process footprint at the end: %.0f MB", footprintMB()))
    }

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
