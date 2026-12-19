import Foundation
import XCTest
@testable import EsojiCore

/// Place search without Photos' place names (PlaceSearch): which words name a place, the radius rule, and a found
/// place in the plan. No network: the Answers here are written by hand.
final class PlaceSearchTests: XCTestCase {

    // MARK: which words name a place

    func testNamesAfterALeadWord() {
        let cases: [(String, [String])] = [
            ("photos from Paris", ["Paris"]),
            ("snow in Zermatt", ["Zermatt"]),
            ("beach in Barcelona", ["Barcelona"]),
            ("our trip to New York", ["New York"]),
            ("road trip to Big Sur last summer", ["Big Sur"]),
            ("sunset near San Francisco", ["San Francisco"]),
            ("carnival in Rio de Janeiro", ["Rio de Janeiro"]),
            ("photos from Paris in April 2025", ["Paris"]),
            ("dogs in Paris, and cats", ["Paris"]),
            ("canals in the Netherlands", ["Netherlands"]),
            ("a week in The Hague", ["The Hague"]),
            ("pizza in NYC", ["NYC"]),
            ("photos from Barcelna", ["Barcelna"]),
            ("from Kyoto to Osaka", ["Kyoto"]),
        ]
        for (q, want) in cases { XCTAssertEqual(PlaceSearch.names(in: q), want, q) }
    }

    func testNotPlaces() {
        for q in ["a dog in a car", "snow in February 2025", "photos from Christmas", "dinner at Mom's", "at Alice's party",
                  "in May", "pictures in Spring", "a cat in the sun", "people at the beach", "Tokyo", "San Francisco",
                  "photos from paris", "Dog In Car", "Snow In Zermatt", "photos from New Year's Eve", "kids at Home",
                  "a trip to the zoo", "go to bed", "selfies with Alice", "Alice at the beach", "from 2024",
                  "in the morning", "the dog in the photo", "a skier in a white jacket on a snowy slope", "lunch at Noon"] {
            XCTAssertEqual(PlaceSearch.names(in: q), [], q)
        }
        // a name the library's People has is a person, not a place
        XCTAssertEqual(PlaceSearch.names(in: "photos from Alice", people: ["Alice Smith"]), [])
        XCTAssertEqual(PlaceSearch.names(in: "photos from Alice"), ["Alice"], "without People, a capitalised name after from reads as a place")
    }

    /// Over the search benchmark's queries: no query of another type names a place, and each place query that leads
    /// into its place with a word names exactly that place.
    func testBenchmarkQueries() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../scripts/search-eval/queries.json").standardized
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var placeQueries = 0, named = 0
        for q in file["queries"] as! [[String: Any]] {
            let text = q["q"] as! String, type = q["type"] as! String
            let got = PlaceSearch.names(in: text)
            if type == "place" {
                placeQueries += 1
                if !got.isEmpty { named += 1 }
                XCTAssertLessThanOrEqual(got.count, 1, text)
                if let g = got.first { XCTAssertTrue(text.contains(g), text) }
            } else {
                XCTAssertEqual(got, [], "\(type) query read as a place: \(text)")
            }
        }
        XCTAssertGreaterThan(placeQueries, 8)
        print("PLACES rule names a place in \(named) of \(placeQueries) place queries, and in no other query")
    }

    func testTypedCheckForTheModelsPlaces() {
        XCTAssertTrue(PlaceSearch.typed("Paris", in: "photos from Paris"))
        XCTAssertTrue(PlaceSearch.typed("Paris", in: "photos from paris"), "an all lower-case query can still name a place")
        XCTAssertTrue(PlaceSearch.typed("New York", in: "our trip to New York"))
        XCTAssertFalse(PlaceSearch.typed("Paris", in: "the Eiffel Tower at night"), "a place nobody typed")
        XCTAssertFalse(PlaceSearch.typed("Paris", in: "Eiffel tower near paris"), "with capitals elsewhere, a lower-case word isn't a name")
        XCTAssertFalse(PlaceSearch.typed("Christmas", in: "Christmas 2025"))
        XCTAssertFalse(PlaceSearch.typed("Alice", in: "photos of Alice", people: ["Alice"]))
        XCTAssertFalse(PlaceSearch.typed("New York City", in: "our trip to New York"), "every word must be typed")
    }

    // MARK: radius

    func testRadiusRule() {
        XCTAssertEqual(PlaceSearch.radiusKm(level: .city, regionKm: 10.19), 12.7375, accuracy: 0.001)     // Paris
        XCTAssertEqual(PlaceSearch.radiusKm(level: .city, regionKm: 2.24), 8)                              // Zermatt
        XCTAssertEqual(PlaceSearch.radiusKm(level: .city, regionKm: 1272), 50)                             // Tokyo's islands
        XCTAssertEqual(PlaceSearch.radiusKm(level: .city, regionKm: 0.07), 15, "a point's 70 m isn't a size")
        XCTAssertEqual(PlaceSearch.radiusKm(level: .city, regionKm: nil), 15)
        XCTAssertEqual(PlaceSearch.radiusKm(level: .country, regionKm: 825), 500)                         // France
        XCTAssertEqual(PlaceSearch.radiusKm(level: .region, regionKm: 706), 300)                          // California
        XCTAssertEqual(PlaceSearch.radiusKm(level: .place, regionKm: 0.07), 3)
        XCTAssertEqual(PlaceSearch.radiusKm(level: .country, regionKm: .nan), 500)
    }

    func testKey() {
        XCTAssertEqual(PlaceSearch.key("  New  York "), "new york")
        XCTAssertEqual(PlaceSearch.key("Paris,"), "paris")
    }

    // MARK: a found place in the plan

    private let paris = PlaceSearch.Answer(lat: 48.8568, lon: 2.3511, km: 12.7, name: "Paris, France")

    func testPlaceOnlyQueryBecomesEverythingThereBestFirst() throws {
        let lib = try tinyLibrary()
        let quick = Understand.quickPlan(lib, "photos from Paris")
        let p = PlaceSearch.applying(paris, place: "Paris", to: Plan.normalize(quick))
        XCTAssertEqual(p.near, Plan.Near(lat: 48.8568, lon: 2.3511, km: 12.7))
        XCTAssertNil(p.text)
        XCTAssertTrue(p.words.isEmpty)
        XCTAssertTrue(p.quality)
        let trip = PlaceSearch.applying(paris, place: "New York", to: Plan.normalize(Understand.quickPlan(lib, "our trip to New York")))
        XCTAssertNil(trip.text, "a trip is only about being there")
    }

    func testThePlaceLeavesTheTextButTheRestStays() throws {
        let lib = try tinyLibrary()
        let today = Understand.Day(2026, 11, 15)
        var p = PlaceSearch.applying(paris, place: "Paris", to: Plan.normalize(Understand.quickPlan(lib, "dogs in Paris", today: today)))
        XCTAssertEqual(p.text, "dogs")
        XCTAssertFalse(p.quality)
        p = PlaceSearch.applying(paris, place: "Paris", to: Plan.normalize(Understand.quickPlan(lib, "cafes in Paris in April 2025", today: today)))
        XCTAssertEqual(p.text, "cafes")
        XCTAssertEqual(p.dateFrom, "2025-04-01")
        // a refined plan: the model's text and alternatives lose the place too, its place name goes
        var refined = Understand.merge(quick: Understand.quickPlan(lib, "snow in Zermatt", today: today),
                                       planned: ["text": .string("snow in Zermatt"), "places": .array([.string("Zermatt")]),
                                                 "queries": .array([.string("snowy village in Zermatt"), .string("ski slopes")])],
                                       query: "snow in Zermatt")
        refined = PlaceSearch.applying(PlaceSearch.Answer(lat: 46.02, lon: 7.75, km: 8, name: "Zermatt, Switzerland"), place: "Zermatt", to: refined)
        XCTAssertEqual(refined.text, "snow")
        XCTAssertEqual(refined.gateText, "snow")
        XCTAssertEqual(refined.queries, ["snowy village", "ski slopes"])
        XCTAssertEqual(refined.places, [])
    }

    func testAFoundPlaceFiltersByGPSAndAPlaceWithNoPhotosDoesNotEmpty() throws {
        let lib = try tinyLibrary()
        var p = PlaceSearch.applying(paris, place: "Paris", to: Plan.normalize(Understand.quickPlan(lib, "photos from Paris")))
        XCTAssertEqual(Set(try lib.rank(p, vectors: TextVectors()).ids), ["g0", "g1", "g2"])
        let sydney = PlaceSearch.Answer(lat: -33.87, lon: 151.21, km: 30, name: "Sydney, Australia")
        p = PlaceSearch.applying(sydney, place: "Sydney", to: Plan.normalize(Understand.quickPlan(lib, "photos from Sydney")))
        let r = try lib.rank(p, vectors: TextVectors())
        XCTAssertEqual(r.ids.count, 6)
        XCTAssertTrue(r.unmatchedNear)
    }

    // MARK: helpers

    /// 6 photos: 3 in Paris, 2 in San Francisco, 1 without GPS.
    private func tinyLibrary() throws -> SearchLibrary {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("esoji-places-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        let store = try IndexStore(path: d.appendingPathComponent("index.sqlite"))
        let gps: [(Double, Double)?] = [(48.8566, 2.3522), (48.8566, 2.3522), (48.8566, 2.3522), (37.77, -122.42), (37.77, -122.42), nil]
        var recs: [AssetRecord] = []
        for (i, g) in gps.enumerated() {
            let t = 1_740_000_000.0 + Double(i) * 86_400
            recs.append(AssetRecord(uuid: "g\(i)", created: t, kind: 0, isScreenshot: false, favorite: false,
                                    width: 4032, height: 3024, duration: 0, lat: g?.0, lon: g?.1, burst: nil))
        }
        try store.reconcileAssets(recs, missing: .keep)
        try store.writeEmbeddings(recs.enumerated().map { i, r in
            var v = [Float](repeating: 0.01, count: Vectors.defaultDim); v[i] = 1
            return (r.uuid, Vectors.normalized(v))
        }, model: "m")
        return try SearchLibrary(store: store)
    }
}
