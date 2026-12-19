import BackgroundTasks
import CoreGraphics
import EsojiCore
import Foundation
import Observation
import Photos
import UIKit

/// Download → load → index → search. The index is EsojiCore's IndexStore (`LibraryIndex`), opened at launch (and
/// converted once from the phase 1 files) while the model loads. Indexing runs in the foreground (Start/Pause, any
/// embedder) or overnight as a `BGProcessingTask` while the phone charges (Core ML on the Neural Engine only:
/// background tasks can't use the GPU). Every run reads the library's rows, embeds new photos newest first (saving
/// after every batch), scores photo quality for photos that have none, then runs the ranking pass once.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    static let backgroundTaskId = "com.santekotturi.esoji.index"

    enum Phase: Equatable {
        case needsPhotos, photosDenied, needsDownload, downloading, loading, ready, failed(String)
    }
    /// maintenance: quality backfill and the ranking pass in the open app, without embedding (and without keeping the
    /// screen on); it steps aside when indexing starts.
    enum RunMode: String { case foreground, background, maintenance }

    /// The index: opening, converting the phase 1 files (done of total rows), ready, or unusable (why).
    enum IndexState: Equatable {
        case closed, opening, converting(done: Int, total: Int), ready, failed(String)
    }

    /// 0 means the whole library.
    static let limits = [100, 500, 1_000, 5_000, 0]

    var phase: Phase = .needsPhotos
    /// Photos access, for the gallery (which needs it whatever the model is doing).
    var photoAccess: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    var canReadPhotos: Bool { photoAccess == .authorized || photoAccess == .limited }
    var limitedLibrary = false
    /// Under Limited access, the localIdentifiers of the photos the person has selected (nil while it's being read, and
    /// whenever access isn't Limited). The index keeps rows for photos shared earlier; screens that offer decisions
    /// check this set so they only count what PhotoKit will actually show. Kept fresh by the one library observer.
    private(set) var limitedPhotoIDs: Set<String>?
    var downloadDone: Int64 = 0
    var downloadTotal: Int64 = 0
    var downloadSeconds: Double?
    var modelLoadSeconds: Double?

    let embedderKind: EmbedderKind = .defaultKind
    var limit: Int = UserDefaults.standard.object(forKey: "limit") as? Int ?? 1_000 {
        didSet { UserDefaults.standard.set(limit, forKey: "limit") }
    }
    /// Survives relaunch so reopening the app continues an unfinished foreground run.
    var wantsIndexing: Bool = UserDefaults.standard.bool(forKey: "wantsIndexing") {
        didSet { UserDefaults.standard.set(wantsIndexing, forKey: "wantsIndexing") }
    }
    /// The foreground run is Settings' Process Now: everything waiting, not the Newest photos limit. Survives relaunch
    /// with wantsIndexing, so a paused Process Now continues as one.
    var indexAll: Bool = UserDefaults.standard.bool(forKey: "indexAll") {
        didSet { UserDefaults.standard.set(indexAll, forKey: "indexAll") }
    }
    var overnightEnabled: Bool = UserDefaults.standard.object(forKey: "overnight") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(overnightEnabled, forKey: "overnight")
            scheduleOvernight()
        }
    }
    var isIndexing = false
    var runMode: RunMode?
    var stats = Stats()
    var recentErrors: [String] = []
    var backgroundRuns: [BackgroundRun] = BackgroundRun.load()
    var overnightScheduled = false
    /// Photos added since the last finished whole-library pass; nil until one has finished.
    var newSinceFullPass: Int?
    /// Photos a run would embed that aren't indexed yet (LibraryIndex.waiting), from the last library read and kept
    /// current as a run goes; nil until the index has been read. `unreadableCount`: given up on (no thumbnail).
    var waitingCount: Int?
    var unreadableCount = 0
    /// The embedding step of the current run: photos it set out to embed, and how many it has done (or skipped).
    var embedTotal = 0
    var embedDone = 0

    var queryEmbedMs: Double?
    var queryRankMs: Double?

    var indexState: IndexState = .closed
    var counts = LibraryIndex.Counts()
    /// `counts` has been read from the open index at least once (before that, zeros mean "not read yet").
    var countsRead = false
    /// What the conversion from the phase 1 files did, in a sentence for Settings.
    var conversionNote: String?
    var conversionSeconds: Double?
    var reconcileSeconds: Double?
    var reconcileReadSeconds: Double?
    var reconcileNote: String?
    var lastRank: LibraryIndex.RankReport?
    /// Bumped after every ranking pass, so Suggested Favorites can show what it learned.
    var rankGeneration = 0
    /// Bumped when the library reconcile changed `assets` (photos added, removed, favorited): Collections' Utilities
    /// reload their groups then, and not on every appearance.
    var indexGeneration = 0
    /// What the current run is doing: "embedding", "quality", "ranking", "faces".
    var runStep: String?
    var qualityDone = 0
    var qualityTotal = 0
    var qualityMsPerPhoto: Double?
    /// Remove a Person's face scan in the current run: photos it set out to look at, and how many it has.
    var facesRunDone = 0
    var facesRunTotal = 0
    var faceMsPerPhoto: Double?
    var libraryLoadSeconds: Double?
    var libraryFootprintMB: Double?

    private(set) var embedder: PhotoEmbedder?
    private(set) var index: LibraryIndex?
    private var opening: Task<Void, Never>?
    private var reconcileTask: Task<Void, Never>?
    /// Something the ranking pass reads changed since it last ran (new embeddings, quality scores, favorites).
    private var changedSinceRank = false
    private var lastRankAt: Date?
    /// A ranking pass waiting for the rate limit (one every 10 minutes in the open app) to pass.
    private var rankRetry: Task<Void, Never>?
    /// rankSoon asked for a ranking pass now, past the 10-minute limit (once).
    private var rankRequested = false
    private var indexTask: Task<RunOutcome, Never>?
    /// A run (indexing or maintenance) is going.
    var runActive: Bool { indexTask != nil }
    /// Something will still give today's photos their scores without anyone waiting on it: a run going, photos
    /// waiting to be indexed (Process Now, or tonight's run), or a ranking pass due with the model loaded. Daily esoji
    /// waits for it rather than leaving those photos out for good.
    var canStillScore: Bool {
        runActive || (waitingCount ?? 0) > 0 || (changedSinceRank && embedder != nil && counts.embedded > 0)
    }
    private var cancelReason: EndReason?
    private var activeSince: Date?
    private var elapsedBefore: Double = UserDefaults.standard.double(forKey: "elapsed")
    private var rolling = Rolling(window: 64)
    private var embedRolling = Rolling(window: 64)
    private var ticker: Timer?
    private var lastStatsWrite = Date.distantPast
    /// Photos the face scan got no thumbnail for this session (offline): not asked again until the next launch.
    private var faceUnreadable = Set<String>()
    /// The face scan stopped for a ranking pass someone asked for; the open app's next run carries on.
    private var facesYielded = false
    private var libraryObserver: LibraryObserver?
    private var limitedSelectionTask: Task<Void, Never>?

    // MARK: Startup

    func start() async {
        UIDevice.current.isBatteryMonitoringEnabled = true
        startTicker()
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        await start(with: status)
    }

    private func start(with status: PHAuthorizationStatus) async {
        photoAccess = status
        limitedLibrary = status == .limited
        refreshLimitedSelection()
        guard canReadPhotos else {
            reconcileTask?.cancel()
            phase = .photosDenied
            return
        }
        if libraryObserver == nil {
            libraryObserver = LibraryObserver { [weak self] in self?.libraryChanged() }
        }
        // The index opens (and converts, once) while the model loads.
        Task { await openIndex() }
        await prepareModel()
        await refreshOvernightScheduled()
        #if DEBUG
        // `simctl launch … -searchEval queries.json` runs the search benchmark (scripts/search-eval): read-only.
        if let file = SearchEval.requestedFile { await SearchEval.run(file) }
        #endif
    }

    func prepareModel(allowDownload: Bool = false) async {
        guard photoAccessIsCurrent else { return }
        let kind = embedderKind
        if phase == .ready, embedder?.kind == kind { return }
        if phase == .loading || phase == .downloading { return }
        do {
            let spec = kind.spec
            downloadTotal = spec.totalBytes
            phase = .loading
            let available = await spec.isComplete()
            guard photoAccessIsCurrent else { return }
            if !available {
                guard allowDownload else {
                    phase = .needsDownload
                    return
                }
                downloadDone = 0
                phase = .downloading
                let t0 = Date()
                try await ModelDownloader.ensure(spec) { done, total in
                    Task { @MainActor in self.downloadDone = done; self.downloadTotal = total }
                }
                downloadSeconds = Date().timeIntervalSince(t0)
            }
            guard photoAccessIsCurrent else { return }
            downloadDone = downloadTotal
            try await load(kind)
            if wantsIndexing { startIndexing() }
        } catch {
            phase = .failed(error.localizedDescription)
            note(error)
        }
    }

    private func load(_ kind: EmbedderKind) async throws {
        phase = .loading
        let t0 = Date()
        let embedder = try await kind.load()
        modelLoadSeconds = Date().timeIntervalSince(t0)
        self.embedder = embedder
        guard canReadPhotos else { return }
        phase = .ready
        await openIndex()
        startMaintenanceIfNeeded()
    }

    /// Lets go of the model (and the index's search matrix, reloaded on the next search); the index stays open.
    func unloadEmbedder() {
        embedder = nil
        stats = Stats(indexed: counts.embedded)
        phase = .needsPhotos
        if let index { Task { await index.releaseLibrary() } }
    }

    // MARK: The index

    /// Opens this embedder's index, converting the phase 1 files once if they're there (off the main thread, with
    /// progress), then reads the library's rows and loads the search matrix. Safe to call again: a second caller waits
    /// for the first. A conversion that doesn't verify leaves no index: indexing and search stay off and Settings
    /// says why; the old files are kept as they are.
    func openIndex() async {
        if let opening { return await opening.value }
        let kind = embedderKind
        if index?.kind == kind, indexState == .ready { return }
        let task = Task { @MainActor in
            indexState = .opening
            let opened = await Task.detached(priority: .userInitiated) {
                Result { try LibraryIndex.open(kind) { done, total in
                    Task { @MainActor in
                        if case .ready = AppModel.shared.indexState { return }
                        AppModel.shared.indexState = .converting(done: done, total: total)
                    }
                } }
            }.value
            guard kind == embedderKind else { return }
            switch opened {
            case .success(let (index, conversion)):
                switch conversion {
                case .converted(let r):
                    conversionSeconds = r.seconds
                    conversionNote = "Converted \(r.written.formatted()) photos from the first index in \(String(format: "%.1f", r.seconds)) s; "
                        + "\(r.checked.formatted()) vectors checked against the originals."
                        + (r.skipped > 0 ? " \(r.skipped) unreadable rows left out." : "")
                case .otherEmbedder:
                    conversionNote = "The first index was made by another model version, so it wasn't converted (its files are kept)."
                case .none:
                    break
                }
                self.index = index
                indexState = .ready
                await reconcileLibrary()
                await refreshLibraryState()
                await loadSearchLibrary()
                if index.kind == embedderKind, await index.rankedAt == nil, counts.embedded > 0 { changedSinceRank = true }
                if wantsIndexing { startIndexing() } else { startMaintenanceIfNeeded() }
                await refreshDailyIfAllowed()
            case .failure(let error):
                self.index = nil
                indexState = .failed(String(describing: error))
                note("Index: \(error)")
            }
        }
        opening = task
        await task.value
        opening = nil
    }

    /// The Settings button after a failed open: tries the conversion again (the old files are untouched).
    func retryIndex() {
        guard case .failed = indexState else { return }
        indexState = .closed
        Task { await openIndex() }
    }

    /// The search matrix, loaded once (off the main thread), with how long it took and what it added to the footprint.
    private func loadSearchLibrary() async {
        guard let index, await !index.libraryLoaded else { return }
        let m0 = ProcessMemory.process().footprintMB
        let t0 = Date()
        do { try await index.warm() } catch { note(error) }
        libraryLoadSeconds = Date().timeIntervalSince(t0)
        libraryFootprintMB = ProcessMemory.process().footprintMB - m0
        writeStats(force: true)
    }

    func refreshCounts() async {
        guard let index else { return }
        counts = await index.counts()
        countsRead = true
        stats.indexed = counts.embedded
        await refreshWaiting()
    }

    private func refreshWaiting() async {
        guard let index else { return }
        let w = await index.waiting()
        waitingCount = w.waiting
        unreadableCount = w.unreadable
    }

    // MARK: Library changes

    /// A callback may arrive before the active scene has applied the new Settings permission.
    private var photoAccessIsCurrent: Bool {
        canReadPhotos && photoAccess == PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    /// Settings can change access while the app is away. Apply it before resuming any Photos work.
    func resumeForegroundWork() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if photoAccess != .notDetermined, status != photoAccess {
            // Unstructured, so leaving the active scene (which cancels this caller) can't cancel a model download or
            // load halfway and leave it failed with no retry; this caller still waits for it before resuming work.
            await Task { await start(with: status) }.value
        }
        guard !Task.isCancelled, photoAccessIsCurrent, UIApplication.shared.applicationState == .active else { return }
        if wantsIndexing { startIndexing() } else { startMaintenanceIfNeeded() }
        await refreshDailyIfAllowed()
    }

    private func refreshDailyIfAllowed() async {
        guard photoAccessIsCurrent else { return }
        await DailyDeck.shared.refresh()
    }

    /// Re-reads the Limited selection (PhotoKit enumerates only the selected photos then, so it's small), off the main
    /// thread. A newer read replaces an older one; leaving Limited clears the set.
    private func refreshLimitedSelection() {
        limitedSelectionTask?.cancel()
        guard photoAccess == .limited else {
            // Full access is the common case: leave the observed property alone on every library change.
            if limitedPhotoIDs != nil { limitedPhotoIDs = nil }
            return
        }
        limitedSelectionTask = Task {
            let ids = await Task.detached(priority: .userInitiated) {
                var ids = Set<String>()
                PHAsset.fetchAssets(with: nil).enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
                return ids
            }.value
            guard !Task.isCancelled, photoAccess == .limited else { return }
            limitedPhotoIDs = ids
        }
    }

    private func libraryChanged() {
        guard photoAccessIsCurrent else { return }
        // A changed Limited selection shows on Home at once; the index rows follow after the burst settles.
        refreshLimitedSelection()
        // Rows follow the library a moment after it settles (a burst of changes is read once).
        reconcileTask?.cancel()
        reconcileTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, photoAccessIsCurrent else { return }
            await reconcileLibrary()
            await refreshLibraryState()
            guard !Task.isCancelled, photoAccessIsCurrent else { return }
            if (newSinceFullPass ?? 1) > 0 { scheduleOvernight() }
            if UIApplication.shared.applicationState == .active {
                if wantsIndexing, indexTask == nil { startIndexing() } else { startMaintenanceIfNeeded() }
                if changedSinceRank { scheduleRankRetry() }
            }
            await refreshDailyIfAllowed()
        }
    }

    /// `assets` rows for every photo and video PhotoKit shows: read off the main thread, written in one transaction.
    func reconcileLibrary() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard let index, status == .authorized || status == .limited else { return }
        let full = status == .authorized
        let t0 = Date()
        let library = await Task.detached(priority: .utility) { AssetReader.readAll() }.value
        guard !Task.isCancelled, PHPhotoLibrary.authorizationStatus(for: .readWrite) == status else { return }
        do {
            let r = try await index.reconcile(library, fullAccess: full)
            reconcileReadSeconds = library.seconds
            reconcileSeconds = Date().timeIntervalSince(t0)
            if r.inserted + r.updated > 0 { changedSinceRank = true }
            if r.inserted + r.updated + r.removed > 0 { indexGeneration += 1 }
            if r.removed > 0 { try? await index.pruneDigests() }
            reconcileNote = r.keptEmbeddings > 0 && full
                ? "\(r.keptEmbeddings.formatted()) indexed photos aren't in the library right now; kept until that settles." : nil
        } catch {
            note(error)
        }
        await refreshCounts()
    }

    /// Drops deleted photos from the index and counts what's new since the last whole-library pass.
    private func refreshLibraryState() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard let index, status == .authorized || status == .limited else { return }
        let changes = LibraryChanges.since(for: embedderKind)
        if !changes.deleted.isEmpty {
            do { try await index.remove(deleted: changes.deleted) } catch { note(error) }
            await refreshCounts()
        }
        newSinceFullPass = changes.unknown ? nil : changes.inserted
    }

    // MARK: Foreground indexing

    func startIndexing() {
        wantsIndexing = true
        guard photoAccessIsCurrent else { return }
        // The quality backfill steps aside; indexing starts when it has (indexStopped).
        if runMode == .maintenance { return cancelRun(.userPaused) }
        guard phase == .ready, indexState == .ready, indexTask == nil else { return }
        _ = startRun(.foreground, limit: indexAll ? 0 : limit)
    }

    /// Settings' Process Now: a foreground run over every photo waiting (the whole library's to-do, whatever the
    /// Newest photos limit says), with the usual foreground behaviour (screen on, pauses when the app leaves, paced).
    /// Only ever from the person's tap: opening the app never starts it.
    func processNow() {
        indexAll = true
        // A Newest-photos run already going stops after its batch and this one starts in its place (indexStopped).
        if runMode == .foreground { switchingToAll = true; cancelRun(.userPaused); return }
        startIndexing()
    }
    /// Process Now stopped a limited foreground run to start in its place.
    private var switchingToAll = false

    /// The search benchmark's indexing: every photo, then the run's quality and ranking steps, as a foreground run
    /// does (a run already going finishes first). Returns how many photos are indexed.
    func indexEverythingForEval() async -> Int {
        while true {
            if let running = indexTask { _ = await running.value; continue }
            guard phase == .ready, indexState == .ready, let index, let run = startRun(.foreground, limit: 0) else {
                if case .failed = phase { return 0 }
                if case .failed = indexState { return 0 }
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            let outcome = await run.value
            if outcome.reason == .completed { return await index.count }
            try? await Task.sleep(for: .seconds(2))      // paused (the app left the foreground): go on when it's back
        }
    }

    /// Quality scores for photos without one, and the ranking pass when it's due, while the app is open and nothing
    /// else runs. Gentle (paced like indexing), without keeping the screen on; stops when the app leaves.
    func startMaintenanceIfNeeded() {
        guard photoAccessIsCurrent, indexTask == nil, indexState == .ready,
              UIApplication.shared.applicationState == .active, index != nil else { return }
        let rankDue = changedSinceRank && embedder != nil && counts.embedded > 0
            && (rankRequested || lastRankAt.map { Date().timeIntervalSince($0) > 600 } ?? true)
        let facesDue = counts.facesTodo > faceUnreadable.count
        guard counts.qualityTodo > 0 || facesDue || rankDue else { return }
        _ = startRun(.maintenance, limit: 0)
    }

    /// Something the keeper score learns from changed in esoji itself (a Taste Machine pick; favorites come through the
    /// library reconcile): run the ranking pass now, or as soon as its rate limit allows, so Suggested Favorites
    /// improves within the session.
    func tasteChanged() {
        changedSinceRank = true
        startMaintenanceIfNeeded()
        scheduleRankRetry()
    }

    /// The person reached the end of Suggested Favorites' deck: what they favorited and passed changes what the keeper
    /// learns, so the ranking pass runs now (past its 10-minute limit, once) and the deck is built again from it. A run
    /// already going ranks when it ends. Returns false when no pass can run (no model loaded, nothing indexed).
    @discardableResult
    func rankSoon() -> Bool {
        guard embedder != nil, counts.embedded > 0, indexState == .ready else { return false }
        changedSinceRank = true
        rankRequested = true
        startMaintenanceIfNeeded()
        return true
    }

    /// If the ranking pass is held back by its 10-minute limit, try again when the limit is up.
    private func scheduleRankRetry() {
        guard rankRetry == nil, let last = lastRankAt else { return }
        let wait = 600 - Date().timeIntervalSince(last)
        guard wait > 0 else { return }
        rankRetry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait + 1))
            guard let self else { return }
            self.rankRetry = nil
            if self.changedSinceRank { self.startMaintenanceIfNeeded() }
        }
    }

    /// Stops after the batch in flight. `userAsked` false means the app left the foreground: a foreground run resumes
    /// on return; a background run keeps going.
    func pauseIndexing(userAsked: Bool) {
        if userAsked {
            wantsIndexing = false
            indexAll = false
            cancelRun(.userPaused)
        } else if runMode == .foreground || runMode == .maintenance {
            cancelRun(.leftForeground)
        }
    }

    private func cancelRun(_ reason: EndReason) {
        guard let indexTask else { return }
        if cancelReason == nil { cancelReason = reason }
        indexTask.cancel()
    }

    /// Clears this embedder's embeddings (never the phase 1 files, which aren't converted again).
    func resetIndex() {
        pauseIndexing(userAsked: true)
        if let index {
            Task {
                do { try await index.reset() } catch { note(error) }
                await refreshCounts()
            }
        }
        LibraryChanges.clear(for: embedderKind)
        newSinceFullPass = nil
        stats = Stats(indexed: 0)
        elapsedBefore = 0
        UserDefaults.standard.set(0.0, forKey: "elapsed")
        rolling = Rolling(window: 64)
        embedRolling = Rolling(window: 64)
        SearchModel.shared.clear()
    }

    // MARK: The indexing loop

    struct RunOutcome {
        var reason: EndReason
        var indexed = 0, skipped = 0, errors = 0, remaining = 0
        var scored = 0
        var ranked = false
    }

    private func startRun(_ mode: RunMode, limit: Int) -> Task<RunOutcome, Never>? {
        guard indexTask == nil, indexState == .ready, let index else { return nil }
        let embed = mode != .maintenance
        if embed { guard phase == .ready, embedder != nil else { return nil } }
        isIndexing = embed
        runMode = mode
        cancelReason = nil
        if embed { activeSince = Date() }
        if mode == .foreground { UIApplication.shared.isIdleTimerDisabled = true }
        let kind = embedderKind
        let task = Task { [weak self] () -> RunOutcome in
            guard let self else { return RunOutcome(reason: .error) }
            let outcome = await self.runIndex(mode: mode, limit: limit, kind: kind, index: index)
            self.indexStopped(mode)
            return outcome
        }
        indexTask = task
        return task
    }

    private func indexStopped(_ mode: RunMode) {
        indexTask = nil
        isIndexing = false
        runMode = nil
        runStep = nil
        cancelReason = nil
        if let since = activeSince { elapsedBefore += Date().timeIntervalSince(since) }
        activeSince = nil
        UserDefaults.standard.set(elapsedBefore, forKey: "elapsed")
        UIApplication.shared.isIdleTimerDisabled = false
        writeStats(force: true)
        runEnded()
        // Start was pressed while the backfill ran (or Process Now during a limited run): it has stepped aside.
        let restart = mode == .maintenance || switchingToAll
        switchingToAll = false
        if restart, wantsIndexing, UIApplication.shared.applicationState == .active { startIndexing() }
        else if facesYielded { facesYielded = false; startMaintenanceIfNeeded() }
    }

    /// Gentle, like iOS's own indexing: even when cool, rest half the batch's time so the phone stays cool; when warm
    /// (fair), rest 3× the batch's time (working about a quarter of the time) so it cools back down instead of
    /// sitting warm. Returns false if the run was cancelled while resting.
    private func rest(after batchSeconds: Double) async -> Bool {
        let warm = ProcessInfo.processInfo.thermalState == .fair
        stats.pace = warm ? "easing" : "gentle"
        coolRest = Self.readCoolRest()
        let seconds = warm ? min(max(batchSeconds * 3, 2), 20)
            : coolRest == 0 ? 0 : min(max(batchSeconds * coolRest, 0.3), 5)
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return false }
        stats.restedSeconds += seconds
        return !Task.isCancelled
    }

    /// The rest when cool, as a fraction of the batch's time (default 0.5). `Documents/pace.json` with
    /// `{"coolRest": 0.25}` overrides it, read before every rest, so the pace can be tuned from the Mac with
    /// `devicectl device copy to` while a run is going. Clamped to 0…2. Warm still rests 3×, hot still waits.
    var coolRest = 0.5
    static func readCoolRest() -> Double {
        #if DEBUG
        let url = URL.documentsDirectory.appending(path: "pace.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = json["coolRest"] as? Double else { return 0.5 }
        return min(max(value, 0), 2)
        #else
        return 0.5
        #endif
    }

    /// Hot (serious or critical) in the open app: wait, checking every 15 s, until it's back to fair or cooler.
    /// Returns false if the run was cancelled while waiting.
    private func coolDown() async -> Bool {
        let p = ProcessInfo.processInfo
        guard p.thermalState == .serious || p.thermalState == .critical else { return true }
        stats.pace = "cooling"
        writeStats(force: true)
        while p.thermalState == .serious || p.thermalState == .critical {
            do { try await Task.sleep(for: .seconds(15)) } catch { return false }
            stats.restedSeconds += 15
            if Task.isCancelled { return false }
        }
        stats.pace = "full"
        return true
    }

    /// Why a background run must stop now, checked before every batch.
    private func backgroundStop() -> EndReason? {
        let p = ProcessInfo.processInfo
        if p.thermalState == .serious || p.thermalState == .critical { return .thermal }
        if p.isLowPowerModeEnabled { return .lowPower }
        if UIDevice.current.batteryState == .unplugged { return .unplugged }
        return nil
    }

    /// Why the run must stop now, checked before every batch: cancelled, or (background) a reason to give up.
    private func shouldStop(_ mode: RunMode) async -> EndReason? {
        if Task.isCancelled { return cancelReason ?? .expired }
        if mode == .background, let stop = backgroundStop() { return stop }
        // In the open app, a hot phone waits to cool down instead of pushing on (the background run stops instead).
        if mode != .background, await coolDown() == false { return cancelReason ?? .expired }
        return nil
    }

    private func runIndex(mode: RunMode, limit: Int, kind: EmbedderKind, index: LibraryIndex) async -> RunOutcome {
        var outcome = RunOutcome(reason: .completed)
        // Taken before the scan: photos added during the run show up as changes afterwards.
        let token = LibraryChanges.current
        await reconcileLibrary()
        if mode != .maintenance, let embedder {
            runStep = "embedding"
            outcome = await embedNew(mode: mode, limit: limit, embedder: embedder, index: index)
            if outcome.reason == .completed {
                if mode == .foreground { wantsIndexing = false; indexAll = false }
                if limit == 0 {
                    LibraryChanges.save(token, for: kind)
                    newSinceFullPass = 0
                }
            }
        }
        if outcome.reason == .completed {
            runStep = "quality"
            let q = await backfillQuality(mode: mode, index: index)
            outcome.scored = q.scored
            if let stop = q.stop { outcome.reason = stop }
        }
        // The ranking pass, once per run: after a run that finished (or was paused by hand), when something it reads
        // changed. A maintenance run in the open app ranks at most every 10 minutes (favorites toggled one by one).
        if outcome.indexed + outcome.scored > 0 { changedSinceRank = true }
        if [.completed, .userPaused].contains(outcome.reason), await rankIfDue(mode, index: index) { outcome.ranked = true }
        // Remove a Person's face scan, last: a whole library takes hours the first time, and the ranking pass
        // shouldn't wait for it. Paced and resumable like the quality step.
        if outcome.reason == .completed {
            runStep = "faces"
            let f = await scanFaces(mode: mode, index: index)
            if let stop = f.stop { outcome.reason = stop }
            if f.yielded {
                if await rankIfDue(mode, index: index) { outcome.ranked = true }
                facesYielded = true
            }
        }
        if mode == .background, UIApplication.shared.applicationState != .active { await index.releaseLibrary() }
        stats.pace = "full"
        await refreshCounts()
        return outcome
    }

    /// The ranking pass when it's due (see runIndex). Returns whether it ran.
    private func rankIfDue(_ mode: RunMode, index: LibraryIndex) async -> Bool {
        let due = changedSinceRank && (mode != .maintenance || rankRequested || (lastRankAt.map { Date().timeIntervalSince($0) > 600 } ?? true))
        guard due, let embedder, await index.count > 0 else { return false }
        runStep = "ranking"
        do {
            let r = try await index.rankPass(embedder: QueryEmbedder(embedder: embedder))
            lastRank = r
            lastRankAt = Date()
            changedSinceRank = false
            rankRequested = false
            rankGeneration += 1
            return true
        } catch {
            note(error)
            return false
        }
    }

    /// Remove a Person's face scan (FaceScan, the Mac's): every photo not looked at yet, newest first, from the same
    /// 512 px thumbnail the index uses; only the fingerprints are kept. Resumable (each batch is saved), paced like
    /// the quality step (rests when warm; waits when hot in the open app, stops in the background), and it steps aside
    /// for a ranking pass someone asked for (`yielded`). Photos with no thumbnail this session are looked at next launch.
    private func scanFaces(mode: RunMode, index: LibraryIndex) async -> (stop: EndReason?, yielded: Bool) {
        // A new fingerprint (the identity model replacing Vision's print) clears the old faces before the to-do is
        // read, so the whole library is looked at again, newest first.
        if let tag = FaceScan.identity?.tag { try? await index.useFaceModel(tag) }
        guard let all = try? await index.faceTodo() else { return (nil, false) }
        let ids = all.filter { !faceUnreadable.contains($0) }
        guard !ids.isEmpty else { return (nil, false) }
        facesRunTotal = ids.count
        facesRunDone = 0
        var msTotal = 0.0, msCount = 0
        for start in stride(from: 0, to: ids.count, by: 24) {
            if let stop = await shouldStop(mode) { return (stop, false) }
            if mode != .background, rankRequested { return (nil, true) }
            let t0 = Date()
            let assets = PhotoSource.assets(Array(ids[start..<min(start + 24, ids.count)]))
            let images = await PhotoSource.thumbnails(assets)
            let rows = await Task.detached(priority: .utility) { () -> [(localId: String, faces: [Faces.Found]?, ms: Double)] in
                zip(assets, images).map { a, img in
                    let t = Date()
                    let f = img.flatMap(FaceScan.faces)
                    return (a.localIdentifier, f, Date().timeIntervalSince(t) * 1000)
                }
            }.value
            for r in rows where r.faces == nil { faceUnreadable.insert(r.localId) }
            let found = rows.compactMap { r in r.faces.map { (localId: r.localId, faces: $0) } }
            do { try await index.saveFaces(found, tag: FaceScan.tag) } catch { note(error); return (.error, false) }
            for r in rows where r.faces != nil { msTotal += r.ms; msCount += 1 }
            faceMsPerPhoto = msCount > 0 ? msTotal / Double(msCount) : nil
            facesRunDone = min(start + 24, ids.count)
            let p = await index.faceProgress()
            (counts.facesChecked, counts.facesTotal, counts.facesFound) = p
            if mode == .background { writeStats(force: false) }
            if await rest(after: Date().timeIntervalSince(t0)) == false { return (cancelReason ?? .expired, false) }
        }
        return (nil, false)
    }

    /// After a run (indexStopped): Daily esoji is made once today's photos have their scores, at the end of the
    /// overnight run too. A ranking over the index; it never loads the image model.
    private func runEnded() {
        Task { await refreshDailyIfAllowed() }
    }

    /// Embeds what isn't indexed, newest first in batches of 4, with each new photo's quality score from the same
    /// thumbnail. Thumbnails (and scores) for the next batch are made while the current one embeds.
    private func embedNew(mode: RunMode, limit: Int, embedder: PhotoEmbedder, index: LibraryIndex) async -> RunOutcome {
        let assets = PhotoSource.newest(limit)
        let todo = await index.todo(assets.map(\.localIdentifier)).map { assets[$0] }
        var outcome = RunOutcome(reason: .completed, remaining: todo.count)
        stats.total = assets.count
        stats.done = assets.count - todo.count
        stats.skipped = 0
        embedTotal = todo.count
        embedDone = 0
        defer { Task { await refreshWaiting() } }
        let batchSize = 4
        let batches = stride(from: 0, to: todo.count, by: batchSize).map { Array(todo[$0..<min($0 + batchSize, todo.count)]) }
        var next: Task<[Prepared], Never>? = batches.first.map { b in Task { await Self.prepare(b) } }
        for (i, batch) in batches.enumerated() {
            if let stop = await shouldStop(mode) { outcome.reason = stop; break }
            guard let pending = next else { break }
            let prepared = await pending.value
            next = i + 1 < batches.count ? Task { await Self.prepare(batches[i + 1]) } : nil
            let ready = prepared.compactMap { p in p.image.map { (p.id, $0) } }
            let missing = prepared.filter { $0.image == nil }.map(\.id)
            if !missing.isEmpty {
                await index.markFailed(missing)
                stats.skipped += missing.count
                stats.done += missing.count
                embedDone += missing.count
                outcome.skipped += missing.count
                outcome.remaining -= missing.count
                note("Thumbnail unavailable for \(missing.count) photo(s)")
            }
            guard !ready.isEmpty else { continue }
            if Task.isCancelled { outcome.reason = cancelReason ?? .expired; break }
            let t0 = Date()
            do {
                let vectors = try await embedder.embed(images: ready.map(\.1))
                let embedSeconds = Date().timeIntervalSince(t0)
                let quality = prepared.filter { $0.image != nil }.map { ($0.id, $0.score, $0.fileType) }
                try await index.append(zip(ready, vectors).map { (localId: $0.0.0, vector: $0.1) }, quality: quality)
                for _ in ready { rolling.add(Date()) }
                embedRolling.addDuration(embedSeconds / Double(ready.count))
                stats.done += ready.count
                embedDone += ready.count
                stats.indexed = await index.count
                outcome.indexed += ready.count
                outcome.remaining -= ready.count
                await refreshWaiting()
            } catch {
                if Task.isCancelled || error is CancellationError { outcome.reason = cancelReason ?? .expired; break }
                await index.markFailed(ready.map(\.0))
                stats.errors += ready.count
                stats.done += ready.count
                embedDone += ready.count
                outcome.errors += ready.count
                outcome.remaining -= ready.count
                note(error)
            }
            if mode == .background { writeStats(force: false) }
            // Pace like iOS's own indexing: full speed while cool, resting between batches once warm.
            if await rest(after: Date().timeIntervalSince(t0)) == false { outcome.reason = cancelReason ?? .expired; break }
        }
        next?.cancel()
        return outcome
    }

    /// One photo ready to embed: its thumbnail, and Vision's quality score and file type from the same fetch.
    struct Prepared: @unchecked Sendable {
        let id: String
        let image: CGImage?
        let score: QualityScore?
        let fileType: String?
        let qualityMs: Double
    }

    nonisolated private static func prepare(_ assets: [PHAsset]) async -> [Prepared] {
        let images = await PhotoSource.thumbnails(assets)
        return await Task.detached(priority: .utility) {
            zip(assets, images).map { a, img in
                let t0 = Date()
                let score = a.mediaType == .image ? img.flatMap(PhotoQuality.score) : nil
                return Prepared(id: a.localIdentifier, image: img, score: score, fileType: img == nil ? nil : AssetReader.fileType(a),
                                qualityMs: Date().timeIntervalSince(t0) * 1000)
            }
        }.value
    }

    /// Vision's quality score for photos indexed before it was scored here: favorites first, then newest. Resumable
    /// (each batch is saved), paced like indexing (rests when warm; waits when hot in the open app, stops in the
    /// background), and photos with no 512 px thumbnail this session aren't asked again until the next launch.
    private func backfillQuality(mode: RunMode, index: LibraryIndex) async -> (scored: Int, stop: EndReason?) {
        guard let ids = try? await index.qualityTodo(), !ids.isEmpty else { return (0, nil) }
        qualityTotal = ids.count
        qualityDone = 0
        var scored = 0
        var msTotal = 0.0, msCount = 0
        for start in stride(from: 0, to: ids.count, by: 24) {
            if let stop = await shouldStop(mode) { return (scored, stop) }
            let t0 = Date()
            let assets = PhotoSource.assets(Array(ids[start..<min(start + 24, ids.count)]))
            let images = await PhotoSource.thumbnails(assets)
            let rows = await Task.detached(priority: .utility) { () -> [(localId: String, score: QualityScore?, fileType: String?, ms: Double)] in
                zip(assets, images).map { a, img in
                    let t = Date()
                    let s = img.flatMap(PhotoQuality.score)
                    return (a.localIdentifier, s, AssetReader.fileType(a), Date().timeIntervalSince(t) * 1000)
                }
            }.value
            do { try await index.saveQuality(rows.map { ($0.localId, $0.score, $0.fileType) }) } catch { note(error); return (scored, .error) }
            scored += rows.filter { $0.score != nil }.count
            for r in rows where r.score != nil { msTotal += r.ms; msCount += 1 }
            qualityMsPerPhoto = msCount > 0 ? msTotal / Double(msCount) : nil
            qualityDone = min(start + 24, ids.count)
            if mode == .background { writeStats(force: false) }
            if await rest(after: Date().timeIntervalSince(t0)) == false { return (scored, cancelReason ?? .expired) }
        }
        return (scored, nil)
    }

    // MARK: Overnight (BGProcessingTask)

    /// Called by BGTaskScheduler on the main queue, usually while the phone is locked and charging.
    func handleBackgroundTask(_ task: BGProcessingTask) {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let work = Task { @MainActor in
            var record = BackgroundRun.begin(embedder: self.embedderKind)
            let outcome = await self.backgroundRun()
            record.finish(outcome)
            self.backgroundRuns = BackgroundRun.append(record)
            self.writeStats(force: true)
            self.rescheduleAfter(outcome.reason)
            task.setTaskCompleted(success: outcome.reason != .error)
        }
        task.expirationHandler = {
            Task { @MainActor in
                if self.indexTask != nil { self.cancelRun(.expired) } else { work.cancel() }
            }
        }
    }

    private func backgroundRun() async -> RunOutcome {
        guard overnightEnabled else { return RunOutcome(reason: .disabled) }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return RunOutcome(reason: .noPhotoAccess) }
        if let stop = backgroundStop() { return RunOutcome(reason: stop) }
        // A model load in progress (often the one this launch started, or one that was suspended with the app) gets
        // to finish inside this task's time. Giving up here left every overnight attempt "busy": the task ended, the
        // app was suspended mid-load again, and the load never got the time to finish.
        while phase == .loading {
            do { try await Task.sleep(for: .seconds(1)) } catch { return RunOutcome(reason: .expired) }
        }
        // A foreground run that was asked to stop when the app left the foreground, but was suspended before its batch
        // finished: let it wind down, then this run carries on from the same index.
        if let running = indexTask, runMode == .foreground || runMode == .maintenance {
            cancelRun(.leftForeground)
            _ = await running.value
            if Task.isCancelled { return RunOutcome(reason: .expired) }
        }
        guard indexTask == nil, phase != .downloading else { return RunOutcome(reason: .busy) }
        if phase != .ready || embedder?.kind != embedderKind {
            guard await embedderKind.spec.isComplete() else { return RunOutcome(reason: .noModel) }
            do {
                try await load(embedderKind)
            } catch {
                phase = .failed(error.localizedDescription)
                note(error)
                return RunOutcome(reason: .error)
            }
        }
        if Task.isCancelled { return RunOutcome(reason: .expired) }
        await openIndex()
        guard indexState == .ready else { return RunOutcome(reason: .noIndex) }
        await refreshLibraryState()
        guard let run = startRun(.background, limit: 0) else { return RunOutcome(reason: .busy) }
        return await run.value
    }

    private func rescheduleAfter(_ reason: EndReason) {
        switch reason {
        case .completed: scheduleOvernight(after: 6 * 3600)  // check for new photos on a later charge
        case .expired, .busy, .unplugged, .leftForeground: scheduleOvernight()
        case .thermal: scheduleOvernight(after: 30 * 60)
        case .lowPower, .error: scheduleOvernight(after: 3600)
        case .userPaused, .disabled, .noModel, .noPhotoAccess, .noIndex: Task { await refreshOvernightScheduled() }
        }
    }

    /// Submits (or replaces) the overnight request; cancels it when it can't run.
    func scheduleOvernight(after delay: TimeInterval? = nil) {
        let scheduler = BGTaskScheduler.shared
        guard overnightEnabled else {
            scheduler.cancel(taskRequestWithIdentifier: Self.backgroundTaskId)
            overnightScheduled = false
            return
        }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskId)
        request.requiresExternalPower = true
        // Network is allowed (iCloud thumbnails) but not required, so runs aren't held back without Wi-Fi.
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = delay.map { Date(timeIntervalSinceNow: $0) }
        do {
            try scheduler.submit(request)
            overnightScheduled = true
        } catch {
            overnightScheduled = false
            note("Overnight indexing not scheduled: \(error.localizedDescription)")
        }
    }

    /// When the app leaves the foreground: run tonight if anything is left, else check again later.
    func scheduleOvernightOnBackground() {
        let pending = newSinceFullPass.map { $0 > 0 } ?? true
        scheduleOvernight(after: pending ? nil : 6 * 3600)
    }

    func refreshOvernightScheduled() async {
        let requests = await BGTaskScheduler.shared.pendingTaskRequests()
        overnightScheduled = requests.contains { $0.identifier == Self.backgroundTaskId }
    }

    // MARK: Stats

    private func startTicker() {
        guard ticker == nil else { return }
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in self.tick() }
        }
    }

    private func sample() {
        let mem = ProcessMemory.process()
        stats.availableMB = mem.availableMB
        stats.footprintMB = mem.footprintMB
        stats.residentMB = mem.residentMB
        stats.thermal = ProcessInfo.processInfo.thermalState
        stats.photosPerSecond = rolling.ratePerSecond
        stats.embedMsPerPhoto = embedRolling.meanDuration.map { $0 * 1000 }
        stats.elapsed = elapsedBefore + (activeSince.map { Date().timeIntervalSince($0) } ?? 0)
        if let c = embedder as? CoreMLEmbedder { stats.coreML = c.timings } else { stats.coreML = nil }
    }

    private func tick() {
        sample()
        writeStats(force: false)
    }

    func writeStats(force: Bool) {
        guard force || Date().timeIntervalSince(lastStatsWrite) >= 5 else { return }
        lastStatsWrite = Date()
        sample()
        let spec = embedderKind.spec
        stats.write(extra: [
            "embedder": embedderKind.rawValue,
            "model": spec.variant,
            "modelRevision": spec.revision,
            "imageSoftTokens": 280,
            "downloadSeconds": downloadSeconds as Any,
            "modelLoadSeconds": modelLoadSeconds as Any,
            "queryEmbedMs": queryEmbedMs as Any,
            "queryRankMs": queryRankMs as Any,
            "limit": limit,
            "coolRest": coolRest,
            "indexing": isIndexing,
            "runMode": runMode?.rawValue as Any,
            "overnightEnabled": overnightEnabled,
            "overnightScheduled": overnightScheduled,
            "newSinceFullPass": newSinceFullPass as Any,
            "backgroundRuns": backgroundRuns.map(\.json),
            // the index (numbers only)
            "indexState": { switch indexState {
                case .closed: "closed"; case .opening: "opening"; case .converting: "converting"; case .ready: "ready"; case .failed: "failed" } }(),
            "conversionSeconds": conversionSeconds as Any,
            "assets": counts.assets,
            "assetPhotos": counts.photos,
            "assetVideos": counts.videos,
            "reconcileSeconds": reconcileSeconds as Any,
            "reconcileReadSeconds": reconcileReadSeconds as Any,
            "qualityScored": counts.qualityDone,
            "qualityTodo": counts.qualityTodo,
            "qualityMsPerPhoto": qualityMsPerPhoto as Any,
            "qualityError": PhotoQuality.lastError as Any,
            "facesChecked": counts.facesChecked,
            "facesTotal": counts.facesTotal,
            "facesFound": counts.facesFound,
            "faceMsPerPhoto": faceMsPerPhoto as Any,
            "faceModel": FaceScan.tag as Any,
            "faceError": FaceScan.lastError as Any,
            "rankSeconds": lastRank?.seconds as Any,
            "rankedPhotos": lastRank?.photos as Any,
            "searchLibraryLoadSeconds": libraryLoadSeconds as Any,
            "searchLibraryFootprintMB": libraryFootprintMB as Any,
            "appleIntelligence": OnDeviceSearch.available,
            "phaseError": { if case .failed = phase { return true } else { return false } }(),
        ])
    }

    /// Errors are shown on screen only; their text never includes photo ids or query text.
    func note(_ error: Error) { note(error.localizedDescription) }
    func note(_ message: String) {
        recentErrors.insert(message, at: 0)
        if recentErrors.count > 5 { recentErrors.removeLast() }
    }
}

/// Why a run ended. Recorded in stats.json for background runs.
enum EndReason: String, Codable, Sendable {
    case completed  // nothing left to index
    case expired  // the system ended the background task
    case userPaused, leftForeground
    case thermal  // .serious or .critical
    case lowPower, unplugged
    case noPhotoAccess, noModel, disabled
    case busy  // a model load or another run was in progress
    case noIndex  // the index couldn't be opened (see Settings)
    case error
}

/// PhotoKit's change callback, forwarded to the main actor.
final class LibraryObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: @MainActor () -> Void
    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        super.init()
        PHPhotoLibrary.shared().register(self)
    }
    deinit { PHPhotoLibrary.shared().unregisterChangeObserver(self) }
    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.onChange() }
    }
}

/// Completion times and per-photo durations over the last `window` photos.
struct Rolling {
    let window: Int
    private var times: [Date] = []
    private var durations: [Double] = []
    init(window: Int) { self.window = window }

    mutating func add(_ t: Date) {
        times.append(t)
        if times.count > window { times.removeFirst(times.count - window) }
    }
    mutating func addDuration(_ d: Double) {
        durations.append(d)
        if durations.count > window { durations.removeFirst(durations.count - window) }
    }
    var ratePerSecond: Double? {
        guard times.count >= 2, let a = times.first, let b = times.last, b > a else { return nil }
        return Double(times.count - 1) / b.timeIntervalSince(a)
    }
    var meanDuration: Double? { durations.isEmpty ? nil : durations.reduce(0, +) / Double(durations.count) }
}
