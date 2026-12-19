import EsojiCore
import Foundation

/// What became of the place a search names.
enum PlaceStatus: Sendable, Equatable {
    /// Settings › Places is off: not looked up, and the search isn't filtered by place.
    case off(String)
    /// Looked up (now or earlier, from the index's cache): the search is filtered to the Answer's circle.
    case found(String, PlaceSearch.Answer)
    /// Apple Maps doesn't know the name: no place filter.
    case notFound(String)
    /// The lookup didn't answer (offline, timeout, busy): no place filter, nothing remembered.
    case failed(String, reason: String)

    /// The name as the search wrote it.
    var name: String {
        switch self {
        case .off(let n), .found(let n, _), .notFound(let n), .failed(let n, _): return n
        }
    }

    var answer: PlaceSearch.Answer? { if case .found(_, let a) = self { return a }; return nil }

    /// For the benchmark's results.json.
    var json: [String: Any] {
        switch self {
        case .off(let n): return ["name": n, "status": "off"]
        case .notFound(let n): return ["name": n, "status": "not_found"]
        case .failed(let n, let r): return ["name": n, "status": "failed", "reason": r]
        case .found(let n, let a): return ["name": n, "status": "found", "lat": a.lat, "lon": a.lon, "km": a.km, "display": a.name]
        }
    }
}

/// A place name to a PlaceStatus: off when the setting is off; else the index's remembered answer; else Apple Maps
/// (PlaceLookup, the only code that can send anything, and only the name). Found places are remembered with no expiry,
/// "not found" for an hour, failures not at all.
enum PlaceResolver {
    static let notFoundSeconds: TimeInterval = 3600

    /// `index` nil: neither read nor write the cache (the benchmark asks Apple Maps each run and changes no index).
    static func resolve(_ name: String, index: LibraryIndex?) async -> PlaceStatus {
        guard PlaceLookup.enabled else { return .off(name) }
        let key = PlaceSearch.key(name)
        if let index, let cached = await index.cachedPlace(key) {
            if let a = cached { return .found(name, a) }
            return .notFound(name)
        }
        switch await PlaceLookup.look(up: name) {
        case .off:
            return .off(name)
        case .found(let a):
            await index?.rememberPlace(key, a)
            return .found(name, a)
        case .notFound:
            await index?.rememberPlace(key, nil, until: Date().addingTimeInterval(notFoundSeconds))
            return .notFound(name)
        case .failed(let reason):
            return .failed(name, reason: reason)
        }
    }
}
