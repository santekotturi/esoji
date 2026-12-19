import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Builds the index: PhotoKit metadata (layer 1), Apple's extras from Photos' database, moments,
/// then Gemma embeddings and taste via the Python worker. Safe to run repeatedly; only new photos get embedded.
actor Indexer {
    enum Phase: Equatable {
        case idle, setup(String), reading, extras, embedding(done: Int, total: Int), ranking, faces(done: Int, total: Int), finished
        /// Scoring photos indexed before esoji judged photo quality itself (PhotoQuality), a low-priority pass at the end.
        case quality(done: Int, total: Int)
        /// First run: the search engine (engine) or the image model downloading, bytes so far of about `expected`.
        case downloading(engine: Bool, bytes: Int64, expected: Int64)
        case failed(String)
    }

    private let report: @Sendable (Phase, String?) -> Void
    private var running = false
    /// A run was asked for while one was going (new photos in Photos): the quality backfill steps aside for it, and
    /// it runs as soon as this one ends. true = with embedding.
    private var again: Bool?

    init(report: @escaping @Sendable (Phase, String?) -> Void) { self.report = report }

    func run(embed: Bool = true) async {
        guard !running else { again = (again ?? false) || embed; return }
        running = true
        defer { running = false }
        var embed = embed
        while true {
            await runOnce(embed: embed)
            guard let next = again else { break }
            again = nil
            embed = next
        }
    }

    private func runOnce(embed: Bool) async {
        do {
            let envReady = FileManager.default.isExecutableFile(atPath: Paths.tasteEnvironment.appendingPathComponent("bin/taste").path)
            if Paths.bundledTaste != nil, !UserDefaults.standard.bool(forKey: "LibrarySetupDone") || !envReady {
                // First launch of a distributed build: install the search engine and download the model (one time)
                report(.downloading(engine: true, bytes: 0, expected: Self.engineBytes), nil)
                // Progress is measured, not guessed: the folders the downloads land in, every 1.5 s. Setup prints
                // "downloading model" once the engine is installed and the model download starts.
                let stage = SetupStage()
                let base = (engine: Self.bytes(in: [Paths.tasteEnvironment, Self.uvCache]), model: Self.bytes(in: [Self.hfCache]))
                let report = self.report
                let watcher = Task.detached {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(1500))
                        guard !Task.isCancelled else { break }
                        let model = stage.model
                        let now = model ? Self.bytes(in: [Self.hfCache]) - base.model
                                        : Self.bytes(in: [Paths.tasteEnvironment, Self.uvCache]) - base.engine
                        report(.downloading(engine: !model, bytes: max(0, now), expected: model ? Self.modelBytes : Self.engineBytes), nil)
                    }
                }
                let code = await runTaste(["setup"]) { line in if line.contains("downloading model") { stage.model = true } }
                watcher.cancel()
                guard code == 0 else {
                    report(.failed("Setup didn't finish. Check the internet connection and press refresh to try again."), nil)
                    return
                }
                UserDefaults.standard.set(true, forKey: "LibrarySetupDone")
            }
            let db = try IndexStore()
            report(.reading, nil)
            let assets = PhotoLibrary.shared.fetchAll()

            report(.extras, nil)
            var extras = PhotosDatabase.Extras()
            var note: String?
            // Full Disk Access is optional. What it imported is replaced on every read, cleared when macOS refuses
            // (the person turned it off), and kept only when the read failed for some other reason.
            var keepOld = false, clearedImports = false
            do { extras = try PhotosDatabase().read() }
            catch PhotosDatabase.Failure.noAccess {
                if UserDefaults.standard.bool(forKey: "EsojiPhotosDBImported") {
                    AppLog.write("Full Disk Access is off: clearing People names, places and scene words imported earlier")
                    UserDefaults.standard.set(false, forKey: "EsojiPhotosDBImported")
                    clearedImports = true
                }
            } catch {
                keepOld = true
                note = "Couldn't read Photos' database this time; kept what was imported before."
            }
            if let n = extras.notes.first { note = n }
            if !extras.people.isEmpty || !extras.labels.isEmpty { UserDefaults.standard.set(true, forKey: "EsojiPhotosDBImported") }

            try write(assets: assets, extras: extras, keepOld: keepOld, into: db)
            if clearedImports { try db.bumpPrivacyGeneration() }   // running worker and tool server drop them from memory
            // everything derived from photos that are gone, hidden or out of reach
            if await runTaste(["prune"]) != 0 {
                note = "Couldn't finish removing data of photos you deleted or hid; it's retried on the next update."
            }
            report(.extras, note)

            if embed {
                try await embedMissing(db: db, assets: assets)     // new photos get their quality score here too
                report(.ranking, nil)
                _ = await runTaste(["rank"])
                try await scanFaces(db: db, assets: assets)
                // photos indexed before quality was scored on this Mac; ranked again once some are done (or by the
                // run that's waiting, if it stepped aside)
                if try await scoreQuality(db: db, assets: assets) > 0, again == nil {
                    report(.ranking, nil)
                    _ = await runTaste(["rank"])
                }
            }
            report(.finished, note)
        } catch {
            report(.failed(String(describing: error)), nil)
        }
    }

    // MARK: Layer 1 + Apple's extras

    private func write(assets: PHFetchResult<PHAsset>, extras x: PhotosDatabase.Extras, keepOld: Bool, into store: IndexStore) throws {
        // Apple's extras: this read's values, or (only after a failed read) the earlier ones where this read has none.
        func fresh(_ c: String) -> String { keepOld ? "COALESCE(excluded.\(c), assets.\(c))" : "excluded.\(c)" }
        struct R { let a: PHAsset; let uuid: String; let t: Double }
        var rows: [R] = []
        rows.reserveCapacity(assets.count)
        assets.enumerateObjects { a, _, _ in rows.append(R(a: a, uuid: PhotoLibrary.uuid(a), t: a.creationDate?.timeIntervalSince1970 ?? 0)) }
        rows.sort { $0.t < $1.t }

        let db = store.db
        let now = Date().timeIntervalSince1970
        var moment = -1, last = -Double.infinity
        let visible = Set(rows.map(\.uuid))
        // first_seen: when esoji first saw a photo, so Morning esoji knows what's new (taste/digest.py). Left empty on
        // the first read of a library: everything would look new.
        let initial = db.scalarInt("SELECT COUNT(*) FROM assets") == 0
        let seen: Double? = initial ? nil : now
        try db.transaction {
            for r in rows {
                if r.t - last > 30 * 60 { moment += 1 }
                last = r.t
                let a = r.a
                let scores = x.scores[r.uuid].flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) }
                let labels = x.labels[r.uuid]?.joined(separator: " ")
                let places = x.places[r.uuid]?.joined(separator: "|")
                let people = x.people[r.uuid]?.joined(separator: "|")
                try db.run("""
                    INSERT INTO assets(uuid, created, kind, is_screenshot, favorite, width, height, duration, lat, lon, burst, moment,
                                       aesthetic, scores, labels, places, people, updated, file_type, first_seen)
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    ON CONFLICT(uuid) DO UPDATE SET created=excluded.created, kind=excluded.kind, is_screenshot=excluded.is_screenshot,
                      favorite=excluded.favorite, width=excluded.width, height=excluded.height, duration=excluded.duration,
                      lat=excluded.lat, lon=excluded.lon, burst=excluded.burst, moment=excluded.moment,
                      aesthetic=\(fresh("aesthetic")), scores=\(fresh("scores")),
                      labels=\(fresh("labels")), places=\(fresh("places")),
                      people=\(fresh("people")), updated=excluded.updated,
                      file_type=COALESCE(excluded.file_type, assets.file_type)
                    """,
                    [r.uuid, r.t, a.mediaType == .video ? 1 : 0, a.mediaSubtypes.contains(.photoScreenshot), a.isFavorite,
                     a.pixelWidth, a.pixelHeight, a.duration, a.location?.coordinate.latitude, a.location?.coordinate.longitude,
                     a.burstIdentifier, moment, x.aesthetic[r.uuid], scores, labels, places, people, now, x.fileType[r.uuid], seen] as [SQLBindable])
            }
            // Assets gone from PhotoKit (deleted, hidden, or out of reach since the last run) leave the index; the
            // prune step that follows removes everything derived from them (faces, text read, captions, moments...).
            let known = try db.query("SELECT uuid FROM assets").compactMap { $0.string("uuid") }
            for u in known where !visible.contains(u) {
                try db.run("DELETE FROM assets WHERE uuid = ?", u)
                try db.run("DELETE FROM embeddings WHERE uuid = ?", u)
            }
            if !keepOld && x.people.isEmpty && x.labels.isEmpty {
                try db.exec("DELETE FROM meta WHERE k LIKE 'album_suggestion:%'")   // descriptions written from that data
            }
            try db.exec("DELETE FROM assets_fts")
            try db.exec("INSERT INTO assets_fts(uuid, labels, places, people) SELECT uuid, COALESCE(labels,''), COALESCE(replace(places,'|',' '),''), COALESCE(replace(people,'|',' '),'') FROM assets")
        }
    }

    // MARK: Embeddings

    private func embedMissing(db store: IndexStore, assets: PHFetchResult<PHAsset>) async throws {
        let have = Set(try store.db.query("SELECT uuid FROM embeddings").compactMap { $0.string("uuid") })
        var todo: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in
            if !a.mediaSubtypes.contains(.photoScreenshot) && !have.contains(PhotoLibrary.uuid(a)) { todo.append(a) }
        }
        // Hearted photos first, so esoji learns your taste before anything else; then newest first, so recent photos
        // are searchable (and get suggested hearts) soonest.
        todo.sort { a, b in
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            return (a.creationDate ?? .distantPast) > (b.creationDate ?? .distantPast)
        }
        let hearted = todo.prefix(while: \.isFavorite).count
        AppLog.write("understand photos: \(todo.count) to embed (\(hearted) favorites first), \(have.count) already done")
        let dir = Paths.thumbsForEmbedding
        // thumbnails an interrupted run left behind go first, even when there's nothing new to embed
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) }
        guard !todo.isEmpty else { return }
        report(.embedding(done: 0, total: todo.count), nil)

        guard let worker = Subprocess.taste(["embed-watch", dir.path]) else { throw SQLError(description: "uv not found") }
        let total = todo.count
        let progress = report
        // After the hearted ones, newest first: after n photos everything back to the n-th one's date is searchable
        // (the hearted are a subset already done), and the banner says so.
        let dates = todo.map(\.creationDate)
        let started = Date()
        worker.onLine = { line in
            if let d = line.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let n = j["embedded"] as? Int {
                if n > hearted { Indexer.progress.backTo = dates[min(n, dates.count) - 1] }
                if n / 500 != (n - 16) / 500 {              // about every 500: how fast, to tell a slow Mac's bottleneck
                    let s = Date().timeIntervalSince(started)
                    AppLog.write("understand photos: \(n) of \(total) in \(Int(s))s, \(String(format: "%.2f", s / Double(max(n, 1))))s a photo, \(Indexer.progress.thumbnails) thumbnails ready")
                }
                progress(.embedding(done: n, total: total), nil)
            }
        }
        let exited = AsyncStream<(Int32, String)> { cont in worker.onExit = { cont.yield(($0, $1)); cont.finish() } }
        try worker.start()

        // Producer: keep a small queue of thumbnails on disk (at most ~200), never the whole library. Photos fetches
        // them `lanes` at a time: a thumbnail Photos has to download from iCloud first no longer holds up the rest,
        // and the model (which takes 16 at a time) isn't left waiting. Still newest first, lane by lane.
        let lanes = 6
        Indexer.progress.thumbnails = 0
        let scores = PhotoQuality.Pending()
        var i = 0
        while i < todo.count {
            while ((try? FileManager.default.contentsOfDirectory(atPath: dir.path).count) ?? 0) > 200 {
                if !worker.process.isRunning { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            if !worker.process.isRunning { break }
            let chunk = Array(todo[i..<min(i + lanes, todo.count)])
            i += chunk.count
            await withTaskGroup(of: Void.self) { group in
                for a in chunk { group.addTask { Self.writeThumbnail(a, into: dir, scores: scores) } }
            }
            if scores.count >= 200 { try store.saveQuality(scores.drain()) }
        }
        try store.saveQuality(scores.drain())
        FileManager.default.createFile(atPath: dir.appendingPathComponent(".done").path, contents: nil)
        for await (code, tail) in exited where code != 0 {
            LocalData.sweepTemporary()      // don't leave thumbnails waiting in the queue
            AppLog.write("embedding worker exited \(code): \(AppLog.safeTail(tail, limit: 800))")
            throw SQLError(description: "embedding worker exited \(code): \(tail.suffix(400))")
        }
    }

    /// Faces in photos not checked yet, newest first. Resumable: each photo is marked once it's checked.
    private func scanFaces(db store: IndexStore, assets: PHFetchResult<PHAsset>) async throws {
        let done = Set(try store.db.query("SELECT uuid FROM faces_scanned").compactMap { $0.string("uuid") })
        var todo: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in
            if a.mediaType == .image, !a.mediaSubtypes.contains(.photoScreenshot), !done.contains(PhotoLibrary.uuid(a)) { todo.append(a) }
        }
        guard !todo.isEmpty else { return }
        todo.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        AppLog.write("faces: \(todo.count) photos to check, \(done.count) already checked")
        report(.faces(done: 0, total: todo.count), nil)
        var batch: [(String, [FaceScan.Face])] = []
        func flush() throws {
            try store.db.transaction {
                for (u, fs) in batch {
                    for f in fs {
                        try store.db.run("INSERT OR REPLACE INTO faces(uuid, idx, x, y, w, h, vec) VALUES (?,?,?,?,?,?,?)",
                                         [u, f.idx, Double(f.box.minX), Double(f.box.minY), Double(f.box.width), Double(f.box.height),
                                          FaceScan.float16Data(f.vec)] as [SQLBindable])
                    }
                    try store.db.run("INSERT OR REPLACE INTO faces_scanned(uuid, n) VALUES (?, ?)", u, fs.count)
                }
            }
            batch.removeAll()
        }
        for (i, a) in todo.enumerated() {
            if Task.isCancelled { break }
            let u = PhotoLibrary.uuid(a)
            let fs = PhotoLibrary.shared.embeddingThumbnail(a).map(FaceScan.faces) ?? []
            batch.append((u, fs))
            if batch.count >= 200 { try flush(); report(.faces(done: i + 1, total: todo.count), nil) }
        }
        try flush()
        AppLog.write("faces: checked \(todo.count) photos")
    }

    /// Photos Photos couldn't hand a 512 px thumbnail for this session (offline, say): not asked again until the next launch.
    private var unscorable = Set<String>()

    /// The quality score (PhotoQuality) for photos without one: libraries indexed before esoji scored quality itself,
    /// and photos whose embedding thumbnail was only the small copy. Only Vision's score, never embeddings. Hearted
    /// first (what esoji learns your eye from), then newest. Low priority and resumable: each batch runs at background
    /// priority and is saved when done, and it steps aside when new photos need indexing (the next run carries on).
    /// Returns how many photos it scored.
    private func scoreQuality(db store: IndexStore, assets: PHFetchResult<PHAsset>) async throws -> Int {
        let missing = Set(try store.db.query("SELECT uuid FROM assets WHERE kind = 0 AND is_screenshot = 0 AND vision_aesthetic IS NULL")
            .compactMap { $0.string("uuid") }).subtracting(unscorable)
        guard !missing.isEmpty else { return 0 }
        var todo: [PHAsset] = []
        assets.enumerateObjects { a, _, _ in
            if a.mediaType == .image, !a.mediaSubtypes.contains(.photoScreenshot), missing.contains(PhotoLibrary.uuid(a)) { todo.append(a) }
        }
        guard !todo.isEmpty else { return 0 }
        todo.sort { a, b in
            if a.isFavorite != b.isFavorite { return a.isFavorite }
            return (a.creationDate ?? .distantPast) > (b.creationDate ?? .distantPast)
        }
        AppLog.write("photo quality: \(todo.count) photos to score (\(todo.prefix(while: \.isFavorite).count) favorites first)")
        report(.quality(done: 0, total: todo.count), nil)
        let started = Date()
        var i = 0, scored = 0
        while i < todo.count {
            if Task.isCancelled || again != nil {
                AppLog.write("photo quality: paused after \(i) of \(todo.count), for new photos; carries on next run")
                break
            }
            let batch = Array(todo[i..<min(i + 50, todo.count)])
            i += batch.count
            let results = await Task.detached(priority: .background) {
                batch.map { a in (PhotoLibrary.uuid(a), PhotoLibrary.shared.qualityThumbnail(a).flatMap(PhotoQuality.score)) }
            }.value
            let done = results.compactMap { u, s in s.map { (u, $0) } }
            try store.saveQuality(done)
            scored += done.count
            for (u, s) in results where s == nil { unscorable.insert(u) }
            if i % 500 == 0 || i == todo.count {
                report(.quality(done: i, total: todo.count), nil)
                let s = Date().timeIntervalSince(started)
                AppLog.write("photo quality: \(i) of \(todo.count) in \(Int(s))s, \(String(format: "%.1f", 1000 * s / Double(max(i, 1))))ms a photo, \(i - scored) without a 512 px thumbnail")
            }
        }
        return scored
    }

    private func runTaste(_ args: [String], onLine: (@Sendable (String) -> Void)? = nil) async -> Int32 {
        guard let p = Subprocess.taste(args) else { AppLog.write("taste \(args.first ?? ""): uv not found"); return -1 }
        p.onLine = { line in
            onLine?(line)
            if args.first == "setup" || args.first == "prune" || line.contains("error") { AppLog.write("taste \(args.first ?? ""): \(line.prefix(300))") }
        }
        let exited = AsyncStream<(Int32, String)> { cont in p.onExit = { c, tail in cont.yield((c, tail)); cont.finish() } }
        do { try p.start() } catch { AppLog.write("taste \(args.first ?? ""): could not start: \(error)"); return -1 }
        for await (c, tail) in exited {
            AppLog.write("taste \(args.first ?? "") finished with exit \(c)" + (c == 0 ? "" : ": \(AppLog.safeTail(tail, limit: 600))"))
            return c
        }
        return -1
    }

    /// One photo's thumbnail into the embedding queue (off the actor, so several run at once), and its quality score
    /// from the same image when it's the 512 px one (a smaller one is left to the backfill, scoreQuality).
    private static func writeThumbnail(_ a: PHAsset, into dir: URL, scores: PhotoQuality.Pending) {
        guard let img = PhotoLibrary.shared.embeddingThumbnail(a) else { return }
        if a.mediaType == .image, let s = PhotoQuality.score(img) { scores.add(PhotoLibrary.uuid(a), s) }
        let url = dir.appendingPathComponent("\(PhotoLibrary.uuid(a)).tmp")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        // rename when complete so the worker never reads a half-written file
        if CGImageDestinationFinalize(dest) {
            try? FileManager.default.moveItem(at: url, to: url.deletingPathExtension().appendingPathExtension("jpg"))
            Indexer.progress.addThumbnail()
        }
    }

    /// Indexing details the app shows besides the phase: how far back photos are searchable, thumbnails fetched.
    static let progress = IndexProgress()

    // MARK: First-run download progress

    /// About how much the first run downloads: the search engine's Python packages (uv's cache plus what it
    /// installs) and EmbeddingGemma 2. Estimates for the bar; it stops short of full until the step really ends.
    static let engineBytes: Int64 = 2_000_000_000
    static let modelBytes: Int64 = 1_450_000_000
    static var uvCache: URL {
        ProcessInfo.processInfo.environment["UV_CACHE_DIR"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cache/uv")
    }
    static var hfCache: URL {
        ProcessInfo.processInfo.environment["HF_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cache/huggingface")
    }

    /// Bytes on disk under these folders (links not followed).
    static func bytes(in dirs: [URL]) -> Int64 {
        var total: Int64 = 0
        for d in dirs {
            guard let e = FileManager.default.enumerator(at: d, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey],
                                                         options: [], errorHandler: { _, _ in true }) else { continue }
            for case let u as URL in e {
                let v = try? u.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isSymbolicLinkKey])
                if v?.isSymbolicLink == true { continue }
                total += Int64(v?.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }
}

/// Which download the first run is on (set from setup's output, read by the progress watcher).
final class SetupStage: @unchecked Sendable {
    private let lock = NSLock()
    private var _model = false
    var model: Bool {
        get { lock.withLock { _model } }
        set { lock.withLock { _model = newValue } }
    }
}

final class IndexProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _backTo: Date?
    private var _thumbnails = 0
    /// The date photos are searchable back to (the latest one understood, newest first).
    var backTo: Date? {
        get { lock.withLock { _backTo } }
        set { lock.withLock { _backTo = newValue } }
    }
    var thumbnails: Int {
        get { lock.withLock { _thumbnails } }
        set { lock.withLock { _thumbnails = newValue } }
    }
    func addThumbnail() { lock.withLock { _thumbnails += 1 } }
}
