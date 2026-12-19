import Foundation

enum Paths {
    static let support: URL = {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Library", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()
    static let index = support.appendingPathComponent("index.sqlite")
    static let thumbsForEmbedding: URL = {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.santekotturi.esoji/embed-queue", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    /// The repo checkout this build came from (baked into Info.plist by the build script).
    static let repo: URL = {
        if let s = Bundle.main.object(forInfoDictionaryKey: "LibraryRepoRoot") as? String, !s.isEmpty { return URL(fileURLWithPath: s) }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }()
    /// A distributed build carries the search worker in Contents/Resources/taste and runs it from there, so the code
    /// it runs is the code Apple notarized: read-only, under the app's signature. A developer build uses the checkout.
    static var bundledTaste: URL? {
        let u = Bundle.main.resourceURL?.appendingPathComponent("taste")
        return u.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("pyproject.toml").path) ? $0 : nil }
    }
    static var tasteProject: URL { bundledTaste ?? repo.appendingPathComponent("taste") }
    /// The worker's Python environment (its packages, not its code). uv needs it writable, so a release keeps it in
    /// Application Support; a developer build keeps it in the checkout.
    static var tasteEnvironment: URL {
        bundledTaste == nil ? repo.appendingPathComponent("taste/.venv") : support.appendingPathComponent("python-env")
    }
    /// Where Python writes its compiled-code cache, so it never writes inside the app bundle (that would break the seal).
    static let pythonCache: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.santekotturi.esoji/pycache", isDirectory: true)

    /// Removes the copy of the worker's code that builds before 0.1 kept in Application Support.
    static func removeOldWorkerCopy() {
        guard bundledTaste != nil else { return }
        let fm = FileManager.default
        for old in ["taste", "schema"] { try? fm.removeItem(at: support.appendingPathComponent(old)) }
    }
    /// What every worker process needs to find its environment, the index and the schema, and to leave the bundle alone.
    static var workerEnvironment: [String: String] {
        ["LIBRARY_INDEX": index.path, "LIBRARY_SCHEMA": schema.path,
         "UV_PROJECT_ENVIRONMENT": tasteEnvironment.path, "PYTHONPYCACHEPREFIX": pythonCache.path]
    }
    static var schema: URL {
        Bundle.main.url(forResource: "index", withExtension: "sql") ?? repo.appendingPathComponent("schema/index.sql")
    }

    static func executable(_ name: String, candidates: [String]) -> String? {
        let home = NSHomeDirectory()
        for c in candidates.map({ $0.replacingOccurrences(of: "~", with: home) }) where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }
    static let uv = Bundle.main.url(forAuxiliaryExecutable: "uv").map(\.path).flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        ?? executable("uv", candidates: ["/opt/homebrew/bin/uv", "~/.local/bin/uv", "/usr/local/bin/uv", "~/.cargo/bin/uv"])
    static let claude = executable("claude", candidates: ["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                                                         "~/.claude/local/claude", "~/.npm-global/bin/claude", "~/.bun/bin/claude"])
    static let codex = executable("codex", candidates: ["~/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                                                       "~/.npm-global/bin/codex", "~/.bun/bin/codex", "~/.volta/bin/codex"])
}

struct Asset: Identifiable, Hashable {
    let uuid: String
    var id: String { uuid }
    let created: Date?
    let isVideo: Bool
    let favorite: Bool
    let duration: Double
    let tastePct: Double?
    let labels: String?
    let places: String?
    let people: String?
    let moment: Int?

    var localIdentifier: String { "\(uuid)/L0/001" }
}

struct PlanItem: Codable, Hashable {
    let uuid: String
    let confidence: Double
    let reason: String
}

struct LeftOut: Codable, Hashable {
    let reason: String
    let count: Int?
}

struct Plan: Identifiable, Hashable {
    enum Kind: String { case album, hearts }
    enum Status: String { case proposed, applied, undone, discarded }
    let id: Int
    let kind: Kind
    let title: String
    var status: Status
    let items: [PlanItem]
    let leftOut: [LeftOut]
    let summary: String?
    let created: Date
    var ruleID: Int? = nil
}

/// A living album: a saved search that keeps an album in Photos up to date. New matches arrive as a plan to review.
struct Rule: Identifiable, Hashable {
    let id: Int
    var title: String
    let albumLocalID: String?
    var likeAlbum = false               // suggestions for an album you already have (not a saved search)
    let status: String
    let pendingPlanID: Int?
    let pendingCount: Int
    let members: Int
}

struct ChatView: Identifiable, Hashable {
    let id: Int
    let title: String
    let uuids: [String]
    let note: String?
    let created: Date
}

/// What the grid is showing.
enum Source: Hashable {
    case home                         // Home: what's waiting on a decision (Views/HomeView.swift), where the app opens
    case all, favorites, best, videos, bestVideos, duplicates, albums, removePerson, digests
    case photosAlbum(String)          // a real album in Photos (PhotoKit local identifier)
    case search(String)
    case similar(String)
    case likeThese                    // Find More Like These: the set is AppState.like
    case savedSet(Int)                // a saved set (sets table): its more-like-these results
    case view(Int)
    case chat(String)                 // a saved conversation (its session id): its latest photos in the grid
    case plan(Int)
    case rule(Int)

    var title: String {
        switch self {
        case .home: "Home"
        case .all: "All Photos"
        case .favorites: "Favorites"
        case .best: "Suggested Favorites"
        case .videos: "Videos"
        case .bestVideos: "Best Videos"
        case .duplicates: "Duplicates"
        case .albums: "Suggested Albums"
        case .removePerson: "Remove a Person"
        case .digests: "Morning esoji"
        case .photosAlbum: "Album"
        case .search(let q): "“\(q)”"
        case .similar: "More Like This"
        case .likeThese: "More Like These"
        case .savedSet: "Set"
        case .view: "From Chat"
        case .chat: "Chat"
        case .plan: "Plan"
        case .rule: "Living Album"
        }
    }
}

/// Morning esoji (daily) or Weekly esoji: what the nightly run found (taste/digest.py). Proposals only.
struct Digest: Identifiable, Hashable {
    struct Album: Codable, Hashable {      // a suggested album or memory: its best photos, made into a plan on review
        let title: String
        let uuids: [String]
        let total: Int?
        let key: String
    }
    struct Dups: Codable, Hashable {
        let uuids: [String]
        let keep: String
        let kind: String
    }
    struct Sections: Codable, Hashable {
        var hearts: [String]?
        var albums: [Album]?
        var memories: [Album]?
        var duplicates: [Dups]?
    }
    let id: Int
    let kind: String                      // daily | weekly
    let period: String                    // the delivery date, YYYY-MM-DD
    let since: Date
    let until: Date
    let sections: Sections
    let created: Date
    let notified: Date?
    let opened: Date?
    let acted: [String: Int]              // section ("hearts", "duplicates", a set's key) -> plan id (1 for duplicates)

    var hearts: [String] { sections.hearts ?? [] }
    var albums: [Album] { sections.albums ?? [] }
    var memories: [Album] { sections.memories ?? [] }
    var duplicates: [Dups] { sections.duplicates ?? [] }
    var isEmpty: Bool { hearts.isEmpty && albums.isEmpty && memories.isEmpty && duplicates.isEmpty }
    var title: String { kind == "daily" ? "Morning esoji" : "Weekly esoji" }
    var date: Date {
        let p = period.split(separator: "-").compactMap { Int($0) }
        return p.count == 3 ? Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2])) ?? created : created
    }
}

/// A set of copies (or similar shots) and the one to keep.
struct DupGroup: Identifiable, Hashable {
    var id: String { uuids.first ?? "" }
    let uuids: [String]
    var keep: String?                   // your first pick: gets the others' hearts and albums (nil: keep none)
    var alsoKeep: Set<String> = []     // ⌘-click: more photos to keep
    let kind: String          // "duplicates" | "similar"
    let created: Date?

    func kept(_ u: String) -> Bool { u == keep || alsoKeep.contains(u) }
    var toDelete: [String] { uuids.filter { !kept($0) } }
    /// You un-ticked every copy: merging deletes them all.
    var keepsNone: Bool { keep == nil && alsoKeep.isEmpty }
}

/// An album or folder in Photos (My Albums), for the sidebar.
struct PhotosAlbum: Identifiable, Hashable {
    let id: String
    let title: String
    let count: Int
    let children: [PhotosAlbum]?     // a folder
}

/// Someone in the library, for Remove a Person.
struct PersonCard: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let count: Int
    let cover: String
    let pet: Bool
}
