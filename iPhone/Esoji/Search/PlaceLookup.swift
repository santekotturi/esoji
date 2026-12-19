import EsojiCore
import Foundation
import MapKit

/// Place search's one connection: a place name the person typed, looked up with Apple Maps (MKGeocodingRequest), only
/// when they turned on Settings › Places › "Look up places with Apple Maps" (off by default). The phone has no place
/// names for photos, only their GPS, so "photos from Paris" needs to know where Paris is; nothing on the phone guesses.
///
/// What goes to Apple: the place name string, nothing else. No region hint, no locale, no photo, no photo location,
/// none of the rest of the search, and never the phone's own location (no Core Location permission is asked for).
/// The answer (a point, a radius, a display name) is kept in the index by PlaceResolver, so each place is asked once.
/// This is the only file that imports MapKit, and the setting is checked here, before any request is made
/// (scripts/check-safety.sh, section 11). Reverse geocoding (a photo's coordinates to a name) is never done.
enum PlaceLookup {
    /// UserDefaults key of the setting (Settings › Places). Off unless the person turns it on.
    static let settingKey = "placeLookup"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: settingKey) }
    static let timeoutSeconds = 8.0

    enum Result: Sendable, Equatable {
        case found(PlaceSearch.Answer)
        case notFound
        /// Why the lookup didn't answer, in a few words ("no connection").
        case failed(String)
        /// The setting is off: nothing was sent.
        case off
    }

    /// Looks up one place name. Returns `.off` without sending anything unless the setting is on.
    static func look(up name: String) async -> Result {
        guard UserDefaults.standard.bool(forKey: settingKey) else { return .off }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80 else { return .notFound }
        // A launch argument for checking the offline path in the UI: the lookup fails as with no connection, and
        // nothing is sent.
        if ProcessInfo.processInfo.arguments.contains("-placeLookupOffline") {
            try? await Task.sleep(for: .milliseconds(600))
            return .failed("no connection")
        }
        guard let request = MKGeocodingRequest(addressString: name) else { return .notFound }
        let once = Once(request)
        return await withCheckedContinuation { (c: CheckedContinuation<Result, Never>) in
            request.getMapItems { items, error in
                once.resume(c, with: read(items, error, typed: name))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                if once.resume(c, with: .failed("no connection")) { once.cancel() }
            }
        }
    }

    /// The best (first) result: its own point, a radius from its own extent and level (PlaceSearch.radiusKm), and the
    /// name it resolved to ("Paris, France").
    private static func read(_ items: [MKMapItem]?, _ error: Error?, typed: String) -> Result {
        if let error {
            let e = error as NSError
            if e.domain == MKError.errorDomain {
                switch MKError.Code(rawValue: UInt(e.code)) {
                case .placemarkNotFound: return .notFound
                case .loadingThrottled: return .failed("Apple Maps is busy, try again in a minute")
                case .serverFailure, .unknown: return .failed("no connection")
                default: return .failed("Apple Maps couldn't answer")
                }
            }
            return .failed(e.domain == NSURLErrorDomain ? "no connection" : "Apple Maps couldn't answer")
        }
        guard let item = items?.first else { return .notFound }
        let c = item.location.coordinate
        guard (-90...90).contains(c.latitude), (-180...180).contains(c.longitude) else { return .notFound }
        let extra = extent(item)
        let reps = item.addressRepresentations
        let level: PlaceSearch.Level
        if item.pointOfInterestCategory != nil { level = .place }
        else if extra.locality != nil { level = .city }
        else if let city = reps?.cityWithContext, !city.isEmpty, reps?.cityName != reps?.regionName { level = .city }   // Tokyo
        else if extra.admin != nil { level = .region }
        else { level = .country }
        let km = PlaceSearch.radiusKm(level: level, regionKm: extra.regionMeters.map { $0 / 1000 })
        // "Paris, France"; a neighbourhood keeps its own name ("Venice, Los Angeles, CA", not "Los Angeles, CA")
        var city = reps?.cityWithContext?.trimmingCharacters(in: .whitespaces) ?? ""
        if let n = item.name?.trimmingCharacters(in: .whitespaces), !n.isEmpty, !city.isEmpty,
           !city.localizedCaseInsensitiveContains(n) { city = n + ", " + city }
        let shown = [city, reps?.fullAddress(includingRegion: true, singleLine: true), item.name, typed]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? typed
        return .found(PlaceSearch.Answer(lat: c.latitude, lon: c.longitude, km: km, name: shown))
    }

    /// The result's extent and address levels. MKMapItem's iOS 26 API (location, address, addressRepresentations) has
    /// neither, so they come from the older `placemark` (a CLPlacemark: its region is a circle around the place, e.g.
    /// Paris 10 km, France 825 km).
    @available(iOS, deprecated: 26.0, message: "MKMapItem has no newer source for a result's extent")
    private static func extent(_ item: MKMapItem) -> (locality: String?, admin: String?, regionMeters: Double?) {
        let p = item.placemark
        return (p.locality, p.administrativeArea, (p.region as? CLCircularRegion)?.radius)
    }

    /// Resumes a continuation once: the answer or the timeout, whichever comes first (and cancels the request then).
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let request: MKGeocodingRequest
        init(_ request: MKGeocodingRequest) { self.request = request }
        func cancel() { request.cancel() }
        @discardableResult
        func resume(_ c: CheckedContinuation<Result, Never>, with r: Result) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return false }
            done = true
            c.resume(returning: r)
            return true
        }
    }
}
