import Foundation

/// Talks to `taste serve`: one long-lived Python process that keeps the text model warm.
@MainActor
final class SearchService {
    private var worker: Subprocess?
    private var pending: [Int: CheckedContinuation<[String: Any], Never>] = [:]
    private var nextID = 1
    private var ready = false
    private var waitingForReady: [CheckedContinuation<Void, Never>] = []

    private func ensureWorker() async {
        if worker?.process.isRunning == true {
            if ready { return }
            await withCheckedContinuation { waitingForReady.append($0) }
            return
        }
        guard let w = Subprocess.taste(["serve"], keepStdinOpen: true) else { return }
        ready = false
        w.onLine = { [weak self] line in
            guard let d = line.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            Task { @MainActor in self?.handle(j) }
        }
        w.onExit = { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.worker = nil; self.ready = false
                for (_, c) in self.pending { c.resume(returning: ["error": "search worker stopped"]) }
                self.pending = [:]
                self.waitingForReady.forEach { $0.resume() }; self.waitingForReady = []
            }
        }
        worker = w
        do { try w.start() } catch { worker = nil; return }
        await withCheckedContinuation { waitingForReady.append($0) }
    }

    private func handle(_ j: [String: Any]) {
        if j["ready"] as? Bool == true {
            ready = true
            waitingForReady.forEach { $0.resume() }; waitingForReady = []
            return
        }
        if let id = j["id"] as? Int {
            pending.removeValue(forKey: id)?.resume(returning: j)
        } else if j["error"] != nil, let oldest = pending.keys.min() {
            // An error with no id: the worker answers one request at a time, in order, so it is the oldest one's.
            pending.removeValue(forKey: oldest)?.resume(returning: j)
        }
    }

    func warm() { Task { _ = await request(["op": "warm"]) } }

    struct Result {
        var uuids: [String] = []
        var strong = 0                       // the first `strong` uuids stand out; the rest are weaker matches
        var seek: [String: Double] = [:]     // video uuid -> second of its best moment
        var plan: [String: Any] = [:]
        var error: String?
        var seconds = 0.0
        /// The planner's understanding was reused from an earlier search of the same words (when it was made).
        var remembered: Date?
    }

    private func result(_ r: [String: Any]) -> Result {
        let uuids = (r["uuids"] as? [String]) ?? []
        var seek: [String: Double] = [:]
        for (k, v) in (r["seek"] as? [String: Any]) ?? [:] { if let d = (v as? NSNumber)?.doubleValue { seek[k] = d } }
        return Result(uuids: uuids, strong: (r["strong"] as? Int) ?? uuids.count, seek: seek,
                      plan: (r["plan"] as? [String: Any]) ?? [:], error: r["error"] as? String,
                      seconds: (r["seconds"] as? NSNumber)?.doubleValue ?? 0,
                      remembered: (r["remembered"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
    }

    /// Instant search: quick understanding of names, places and dates (no model) plus the fused ranking.
    /// prefix: the last word may still be half-typed.
    func search(_ text: String, prefix: Bool = false, limit: Int = 600) async -> Result {
        result(await request(["op": "search", "text": text, "limit": limit, "prefix": prefix]))
    }

    /// Understands the query with a planner (Apple Intelligence on this Mac, or the assistant), then searches. The same words
    /// reuse the earlier understanding, so they give the same results; `fresh` asks the planner again (Refine Again).
    /// "apple" runs here (FoundationModels is Swift-only): the worker answers from what it remembers, or asks for a
    /// plan, which the on-device model makes and the worker remembers and runs.
    func planSearch(_ text: String, planner: String, fresh: Bool = false) async -> Result {
        guard planner == "apple" else {
            return result(await request(["op": "plan_search", "text": text, "planner": planner, "fresh": fresh]))
        }
        if !fresh {
            let r = await request(["op": "plan_search", "text": text, "planner": "apple"])
            if r["need_plan"] as? Bool != true { return result(r) }
        }
        let u = await OnDeviceSearch.understand(text)
        guard let plan = u.plan else { return Result(error: u.error ?? "Apple Intelligence couldn't read this search") }
        return result(await request(["op": "plan_search", "text": text, "planner": "apple", "plan": plan]))
    }

    /// More like this photo or video.
    func similar(_ uuid: String) async -> Result { result(await request(["op": "similar", "uuid": uuid])) }

    /// Videos, best first, under a lens or your own words.
    func bestVideos(lens: String?, prompt: String?) async -> Result {
        var body: [String: Any] = ["op": "best_videos"]
        if let lens { body["lens"] = lens }
        if let prompt, !prompt.isEmpty { body["prompt"] = prompt }
        return result(await request(body))
    }

    /// Living albums, feedback and this-or-that (taste/living.py).
    @discardableResult
    /// A short name for a chat (the assistant's fast setting); nil when the assistant is off or it failed.
    func chatTitle(_ words: String) async -> String? {
        await request(["op": "chat_title", "request": words])["title"] as? String
    }

    func living(_ action: String, _ args: [String: Any] = [:]) async -> [String: Any] {
        var body = args; body["op"] = "living"; body["action"] = action
        return await request(body)
    }

    /// Find More Like These and saved sets (taste/sets.py): rank by a set, save, rename, delete, teach, and
    /// Suggested Hearts based on a set or an album. Reads the index and writes sets; never Photos.
    @discardableResult
    func sets(_ action: String, _ args: [String: Any] = [:]) async -> [String: Any] {
        var body = args; body["op"] = "sets"; body["action"] = action
        return await request(body)
    }

    /// Duplicate cleanup (taste/dupes.py): find groups, dismiss "not duplicates", forget deleted items.
    func duplicates(_ action: String, _ args: [String: Any] = [:]) async -> [String: Any] {
        var body = args; body["op"] = "duplicates"; body["action"] = action
        return await request(body)
    }

    /// More suggested albums: "trips", "best_of" or "themes" (taste/albums.py). Returns the new titles.
    func suggestAlbums(_ kind: String, text: String? = nil, planner: String = "off") async -> (made: [String], error: String?) {
        var body: [String: Any] = ["op": "suggest_albums", "kind": kind, "planner": planner]
        if let text { body["text"] = text }
        let r = await request(body)
        return ((r["made"] as? [String]) ?? [], r["error"] as? String)
    }

    /// Remove a Person (taste/people.py): everyone, one person's photos, describe -> candidates, face matches.
    func people(_ action: String, _ args: [String: Any] = [:]) async -> [String: Any] {
        var body = args; body["op"] = "people"; body["action"] = action
        return await request(body)
    }

    func reloadLibrary() { Task { _ = await request(["op": "reload"]) } }

    /// Suggested hearts under a lens (nature, people, pets, adventure, city, everything) or your own words.
    func suggest(lens: String, prompt: String?) async -> (uuids: [String], error: String?) {
        var body: [String: Any] = ["op": "suggest", "lens": lens]
        if let prompt, !prompt.isEmpty { body["prompt"] = prompt }
        let r = await request(body)
        return ((r["uuids"] as? [String]) ?? [], r["error"] as? String)
    }

    private func request(_ body: [String: Any]) async -> [String: Any] {
        await ensureWorker()
        guard let w = worker, ready else { return ["error": "search worker unavailable (is uv installed?)"] }
        let id = nextID; nextID += 1
        var b = body; b["id"] = id
        guard let data = try? JSONSerialization.data(withJSONObject: b), let line = String(data: data, encoding: .utf8) else { return [:] }
        return await withCheckedContinuation { c in
            // the worker may have just exited: a refused write is an error for this request, never a crash
            if w.trySend(line) { pending[id] = c } else { c.resume(returning: ["error": "search worker stopped"]) }
        }
    }

    func stop() { worker?.stop() }
}
