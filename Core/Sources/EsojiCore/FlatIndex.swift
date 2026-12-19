import Foundation

/// The iPhone test app's first index format, converted once into an IndexStore:
/// `vectors.f32` (row-major float32, `dim` per row), `ids.txt` (one PhotoKit localIdentifier per line, same order) and
/// `meta.txt` (the embedder's signature). A vector was written before its id, so the shorter of the two files decides
/// the row count, as the app read them.
///
/// The conversion only reads the flat files and never changes or deletes them. It builds the index in a temporary file
/// next to the destination, verifies it (row count, the set of photos, and a sample of vectors within float16 rounding
/// of the originals), marks it, and only then renames it into place: interrupted at any point, the next run starts
/// over, and a destination that exists is always a verified one.
public enum FlatIndex {
    public static let vectorsFile = "vectors.f32"
    public static let idsFile = "ids.txt"
    public static let metaFile = "meta.txt"
    /// meta key set in a converted index: how many rows came over, as JSON.
    public static let migratedKey = "flat_migration"

    public struct Report: Sendable, Equatable {
        public var rows: Int               // rows in the flat files
        public var written: Int            // distinct photos in the new index
        public var skipped: Int            // rows with a non-finite value (not converted)
        public var duplicates: Int         // rows whose photo came again later (the later row wins)
        public var checked: Int            // vectors compared with the originals
        public var maxError: Float         // largest |new - old| among them
        public var seconds: Double
    }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case missing
        case otherEmbedder(String)
        case destinationExists
        case verification(String)

        public var description: String {
            switch self {
            case .missing: "No old index files to convert."
            case .otherEmbedder(let s): "The old index was made by another embedder (\(s)); it was not converted."
            case .destinationExists: "A new index already exists; nothing was converted."
            case .verification(let s): "The converted index didn't match the old one (\(s)), so it isn't used."
            }
        }
    }

    /// The asset UUID: a PhotoKit localIdentifier up to its first "/".
    public static func uuid(_ localIdentifier: String) -> String {
        String(localIdentifier.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    /// Whether `dir` holds a flat index (both files present).
    public static func exists(in dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent(vectorsFile).path)
            && fm.fileExists(atPath: dir.appendingPathComponent(idsFile).path)
    }

    /// The signature in meta.txt, if any.
    public static func signature(in dir: URL) -> String? {
        (try? String(contentsOf: dir.appendingPathComponent(metaFile), encoding: .utf8))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// The flat files as the app read them: ids and the mapped vector bytes, `n` rows.
    struct Flat {
        let ids: [String]
        let data: Data
        let dim: Int
        var count: Int { ids.count }

        init(_ dir: URL, dim: Int) throws {
            guard FlatIndex.exists(in: dir) else { throw Failure.missing }
            let text = try String(contentsOf: dir.appendingPathComponent(idsFile), encoding: .utf8)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            data = try Data(contentsOf: dir.appendingPathComponent(vectorsFile), options: .alwaysMapped)
            let n = min(lines.count, data.count / (dim * 4))
            ids = Array(lines.prefix(n))
            self.dim = dim
        }

        /// Row i as float32 (copied out of the mapped file; rows needn't be aligned).
        func row(_ i: Int, into out: inout [Float]) {
            let rowBytes = dim * 4
            out.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: src[(i * rowBytes)..<((i + 1) * rowBytes)]))
                }
            }
        }
    }

    /// Converts the flat index in `dir` into a new IndexStore at `dest`, tagging every row with `signature`.
    /// `progress(done, total)` is called every few thousand rows. Throws `Failure` when there is nothing to convert,
    /// the files belong to another embedder, or the result doesn't verify (the destination is then never created).
    @discardableResult
    public static func migrate(from dir: URL, to dest: URL, signature: String, dim: Int = Vectors.defaultDim,
                               sample: Int = 2_000, progress: ((Int, Int) -> Void)? = nil) throws -> Report {
        let t0 = Date()
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dest.path) else { throw Failure.destinationExists }
        if let found = Self.signature(in: dir), found != signature { throw Failure.otherEmbedder(found) }
        let flat = try Flat(dir, dim: dim)
        let temp = dest.deletingLastPathComponent().appendingPathComponent(dest.lastPathComponent + ".converting")
        removeDatabase(temp)
        defer { removeDatabase(temp) }      // gone after the rename; on failure, nothing half-made is left

        var report = Report(rows: flat.count, written: 0, skipped: 0, duplicates: 0, checked: 0, maxError: 0, seconds: 0)
        var kept: [String: Int] = [:]       // uuid -> the flat row it came from (the last one)
        do {
            let store = try IndexStore(path: temp)
            var row = [Float](repeating: 0, count: dim)
            try store.db.transaction {
                let st = try store.db.statement("INSERT OR REPLACE INTO embeddings(uuid, model, vec) VALUES (?, ?, ?)")
                for i in 0..<flat.count {
                    flat.row(i, into: &row)
                    guard row.allSatisfy(\.isFinite) else { report.skipped += 1; continue }
                    let u = uuid(flat.ids[i])
                    guard !u.isEmpty else { report.skipped += 1; continue }
                    if kept[u] != nil { report.duplicates += 1 }
                    kept[u] = i
                    try st.run(u, signature, Vectors.float16Data(row))
                    if i % 2_000 == 0 { progress?(i, flat.count) }
                }
            }
            progress?(flat.count, flat.count)
            let v = try verify(store, flat: flat, expected: kept, signature: signature, sample: sample)
            report.checked = v.checked
            report.maxError = v.maxError
            report.written = kept.count
            let json = "{\"rows\": \(flat.count), \"written\": \(kept.count), \"skipped\": \(report.skipped), "
                + "\"at\": \(Date().timeIntervalSince1970)}"
            try store.setMeta(migratedKey, json)
            // Everything into the main file before it moves (a WAL left beside the old name would be lost).
            try store.db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        guard !fm.fileExists(atPath: dest.path) else { throw Failure.destinationExists }
        for suffix in ["-wal", "-shm"] { try? fm.removeItem(atPath: temp.path + suffix) }
        try fm.moveItem(at: temp, to: dest)
        // Once more where it now lives: the file in place is the one that was checked.
        let final = try IndexStore(path: dest)
        _ = try verify(final, flat: flat, expected: kept, signature: signature, sample: min(sample, 200))
        report.seconds = Date().timeIntervalSince(t0)
        return report
    }

    /// Row count, the set of photos, one model tag, and `sample` vectors (spread over the file, plus the first and
    /// last) each within float16 rounding of the original: |new - old| <= |old| * 2^-11 + 2^-25.
    static func verify(_ store: IndexStore, flat: Flat, expected: [String: Int], signature: String,
                       sample: Int) throws -> (checked: Int, maxError: Float) {
        let count = store.db.scalarInt("SELECT COUNT(*) FROM embeddings")
        guard count == expected.count else { throw Failure.verification("\(count) rows, expected \(expected.count)") }
        let models = store.embeddingModels()
        guard models.isEmpty || models == [signature] else { throw Failure.verification("model tag \(models)") }
        var have = Set<String>()
        have.reserveCapacity(count)
        try store.db.each("SELECT uuid FROM embeddings") { c in if let u = c.string(0) { have.insert(u) } }
        guard have.count == expected.count, expected.keys.allSatisfy(have.contains) else {
            throw Failure.verification("a different set of photos")
        }
        let uuids = expected.keys.sorted()
        guard !uuids.isEmpty else { return (0, 0) }
        var picks = Set([0, uuids.count - 1])
        let n = min(sample, uuids.count)
        for k in 0..<n { picks.insert(k * uuids.count / n) }
        let chosen = picks.sorted().map { uuids[$0] }
        let got = try store.loadVectors(chosen)
        guard got.count == chosen.count else { throw Failure.verification("\(got.count) of \(chosen.count) sampled rows readable") }
        var orig = [Float](repeating: 0, count: flat.dim)
        var maxError: Float = 0
        for (r, u) in got.ids.enumerated() {
            flat.row(expected[u]!, into: &orig)
            for d in 0..<flat.dim {
                let a = orig[d], b = got.storage[r * flat.dim + d]
                let err = abs(a - b)
                guard err <= abs(a) * 0x1p-11 + 0x1p-25 else {
                    throw Failure.verification("a vector differs by \(err) at one value")
                }
                maxError = max(maxError, err)
            }
        }
        return (got.count, maxError)
    }

    /// Removes a SQLite file with its WAL and shared-memory files.
    static func removeDatabase(_ url: URL) {
        for suffix in ["", "-wal", "-shm", "-journal"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }
}
