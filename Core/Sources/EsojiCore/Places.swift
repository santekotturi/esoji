import Foundation

/// Place search on a device without Photos' place names (an iPhone): which words of a query name a place, how big a
/// circle a looked-up place gets, and how a found place turns into the plan's GPS filter (`near`). Pure functions:
/// the lookup itself (the iPhone app's PlaceLookup.swift, Apple Maps, only when the person turned it on) and its cache
/// live in the app. Nothing here guesses where a place is: a place is filtered only with an Answer from that lookup.
///
/// Not in the Python engine; a plan that no Answer was applied to ranks exactly as there.
public enum PlaceSearch {
    /// Where a place name was found: the result's own point, a radius in km (`radiusKm`) and the name to show
    /// ("Paris, France").
    public struct Answer: Codable, Sendable, Equatable {
        public var lat: Double
        public var lon: Double
        public var km: Double
        public var name: String
        public init(lat: Double, lon: Double, km: Double, name: String) {
            self.lat = lat; self.lon = lon; self.km = km; self.name = name
        }
    }

    /// How a looked-up place is classed, from the lookup's own answer.
    public enum Level: String, Sendable { case place, city, region, country }

    /// The circle a place gets: the radius the lookup gave for it (`regionKm`, the result's own extent), kept within
    /// the level's bounds; without a usable extent, the level's default. A town is small, a country big, and nothing
    /// exceeds Search.maxNearKm (500), the engine's own bound.
    ///
    /// Apple Maps gives a "region" for each result that is the place's extent for most cities (Paris 10 km, Zermatt
    /// 2 km, New York 34 km) and countries (France 825 km), but about 70 m for a street-level point, and it can be
    /// stretched by far-off parts (Tokyo prefecture with its Pacific islands: 1,270 km around a point at sea), so the
    /// bounds matter more than the number.
    public static func radiusKm(level: Level, regionKm: Double?) -> Double {
        let (lo, hi, fallback): (Double, Double, Double)
        switch level {
        case .place: (lo, hi, fallback) = (2, 10, 3)
        case .city: (lo, hi, fallback) = (8, 50, 15)
        case .region: (lo, hi, fallback) = (50, 300, 200)
        case .country: (lo, hi, fallback) = (100, Search.maxNearKm, Search.maxNearKm)
        }
        // under 0.5 km is a point's placeholder, not the place's size
        guard let r = regionKm, r.isFinite, r >= 0.5 else { return fallback }
        return min(hi, max(lo, r * 1.25))
    }

    /// The cache key for a name: lower-cased, single spaces, no surrounding punctuation ("  New  York " → "new york").
    public static func key(_ name: String) -> String {
        Py.lower(name).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:!?\"'“”‘’"))
    }

    // MARK: Which words name a place (the instant path's rule)

    /// Words that lead into a place name: "from Paris", "snow in Zermatt", "near Kyoto", "around Lisbon", "at Disneyland".
    static let leads: Set<String> = ["in", "from", "near", "around", "at"]
    /// "to" leads into a place only after a word of travel: "our trip to New York", "drive to Big Sur".
    static let travel: Set<String> = ["trip", "trips", "travel", "travels", "traveled", "travelled", "visit", "flight",
                                       "drive", "vacation", "holiday", "went", "going", "weekend", "move", "moved"]
    /// Lower-case words that can sit inside a place name between capitalised ones ("Rio de Janeiro", "Stratford upon Avon").
    static let connectors: Set<String> = ["de", "del", "della", "di", "da", "do", "dos", "du", "des", "la", "le", "les",
                                          "los", "las", "el", "of", "upon", "on", "am", "an", "der", "sur", "en", "y"]
    /// Capitalised words that aren't places in a photo search: dates and holidays (the date rules read those), seasons,
    /// pronouns, family words (a person, or someone's home), and places every library has.
    static let notPlaces: Set<String> = {
        var s: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
            "october", "november", "december", "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct",
            "nov", "dec", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "mon", "tue",
            "wed", "thu", "fri", "sat", "sun", "christmas", "xmas", "easter", "thanksgiving", "halloween", "hanukkah",
            "diwali", "eid", "passover", "new year", "new years", "valentine", "valentines", "spring", "summer", "fall",
            "autumn", "winter", "i", "me", "my", "we", "us", "our", "you", "your", "he", "she", "him", "her", "his",
            "they", "them", "their", "it", "this", "that", "night", "dawn", "dusk", "sunset", "sunrise", "noon", "mom",
            "mum", "mommy", "mother", "dad", "daddy", "father", "grandma", "grandpa", "granny", "nana", "papa", "mama",
            "grandmother", "grandfather", "aunt", "uncle", "work", "school", "church", "office", "bed", "car", "party",
            "wedding", "birthday", "dinner", "lunch", "breakfast", "the", "a", "an", "photo", "photos", "picture",
            "pictures", "video", "videos"]
        s.formUnion(Understand.genericPlaceWords)
        return s
    }()

    private struct Token { var text: String; var bare: String; var endsClause: Bool }

    private static func tokens(_ q: String) -> [Token] {
        q.split(whereSeparator: { $0.isWhitespace }).map { raw in
            let s = String(raw)
            let bare = s.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"()“”"))
            return Token(text: s, bare: bare, endsClause: s.last.map { ",.;:!?)".contains($0) } ?? false)
        }
    }

    private static func capitalised(_ w: String) -> Bool {
        guard let f = w.unicodeScalars.first else { return false }
        return f.properties.isUppercase && w.unicodeScalars.contains { $0.properties.isAlphabetic }
            && !w.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) }
    }

    /// Place names written in a query, by rule, for the instant results: a capitalised name after "in", "from",
    /// "near", "around", "at" (or "to" after a word of travel), as in "photos from Paris", "snow in Zermatt",
    /// "our trip to New York". Conservative on purpose: a bare name ("Tokyo"), a lower-case one ("in paris") or Title
    /// Case Typing is left to the language model's reading; months, holidays, family words, possessives ("at Mom's")
    /// and names in `people` (the library's People) are never places.
    public static func names(in query: String, people: [String] = []) -> [String] {
        let t = tokens(query)
        // Title Case Typing ("Dog In Car"): capitals say nothing about names.
        let words = t.filter { $0.bare.unicodeScalars.contains { $0.properties.isAlphabetic } }
        if words.count >= 3 && words.allSatisfy({ capitalised($0.bare) }) { return [] }
        let peopleKeys = Set(people.map(key)).union(people.compactMap { $0.split(separator: " ").first.map { key(String($0)) } })
        var out: [String] = []
        var i = 0
        while i < t.count {
            let w = Py.lower(t[i].bare)
            let leadsIn = leads.contains(w) || (w == "to" && i > 0 && travel.contains(Py.lower(t[i - 1].bare)))
            guard leadsIn, !t[i].endsClause else { i += 1; continue }
            var j = i + 1
            var name: [String] = []
            if j < t.count, t[j].bare == "the", j + 1 < t.count, capitalised(t[j + 1].bare) { j += 1 }   // "in the Alps"
            while j < t.count, name.filter({ capitalised($0) }).count < 4 {
                let b = t[j].bare
                if capitalised(b) {
                    name.append(b)
                } else if !name.isEmpty, connectors.contains(b), j + 1 < t.count, capitalised(t[j + 1].bare), !t[j].endsClause {
                    name.append(b)
                } else {
                    break
                }
                if t[j].endsClause { j += 1; break }
                j += 1
            }
            i = max(i + 1, j)
            guard !name.isEmpty else { continue }
            let joined = name.joined(separator: " ")
            let k = key(joined)
            if name.contains(where: { $0.hasSuffix("'s") || $0.hasSuffix("’s") || $0.hasSuffix("s'") }) { continue }
            if notPlaces.contains(k) { continue }
            if name.count > 1, ["new year", "new years"].contains(key(name.prefix(2).joined(separator: " "))) { continue }
            if peopleKeys.contains(k) { continue }
            if !out.contains(where: { key($0) == k }) { out.append(joined) }
        }
        return out
    }

    /// A place name a language model read from the query is used only when the query itself says it: every word of
    /// the name is written there (any case) and, unless the whole query is lower case, written with a capital. So
    /// "photos from paris" can still name Paris, but a model can't add a place nobody typed. Dates, holidays, family
    /// words and the library's People are never places.
    public static func typed(_ name: String, in query: String, people: [String] = []) -> Bool {
        let k = key(name)
        guard !k.isEmpty, !notPlaces.contains(k), !Set(people.map(key)).contains(k) else { return false }
        let qWords = tokens(query).map(\.bare)
        let qLower = qWords.map(Py.lower)
        let allLower = !qWords.contains { capitalised($0) }
        let parts = tokens(name).map(\.bare).filter { !connectors.contains(Py.lower($0)) && !$0.isEmpty }
        guard !parts.isEmpty else { return false }
        for p in parts {
            guard let i = qLower.firstIndex(of: Py.lower(p)) else { return false }
            if !allLower && !capitalised(qWords[i]) { return false }
        }
        return true
    }

    // MARK: A found place in the plan

    /// Words that are only about being somewhere ("our trip to New York"): with the place taken out, nothing is left
    /// to look like.
    static let filler: Set<String> = ["trip", "travel", "traveled", "travelled", "traveling", "travelling", "vacation",
                                      "holiday", "visit", "visiting", "weekend", "went", "go", "going", "taken", "there",
                                      "everything", "stuff", "moment", "memory", "memorie", "time"]

    /// The plan with a found place applied: `near` set to the Answer, the place's words out of what the photos should
    /// look like ("snow in Zermatt" looks for snow, in Zermatt), and when nothing else is asked ("photos from Paris",
    /// "our trip to New York") everything taken there, best first, as for a date alone. Model alternatives for a
    /// place-only query (the look of the place, "Eiffel Tower at dusk") are dropped for the same reason.
    public static func applying(_ a: Answer, place: String, to plan: Plan) -> Plan {
        var p = plan
        p.near = Plan.Near(lat: a.lat, lon: a.lon, km: a.km)
        let k = key(place)
        p.places = p.places.filter { key($0) != k }
        let nameWords = Set(Words.tokens(place))
        let escaped = place.split(whereSeparator: { $0.isWhitespace }).map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: #"\s+"#)
        let lead = #"(?:\b(?:in|from|near|around|at|to)\s+(?:the\s+)?)?"#
        let pattern = "(?i)" + lead + #"(?<![\w])"# + escaped + #"(?![\w])"#
        func strip(_ s: String?) -> String? {
            guard let s else { return nil }
            let t = Understand.stripChars(Rx.sub(#"\s+"#, " ", Rx.sub(pattern, " ", s)), " ,.")
            return t.isEmpty ? nil : t
        }
        p.text = strip(p.text)
        p.gateText = strip(p.gateText)
        p.words = p.words.filter { !nameWords.contains(Words.stem($0)) }
        p.queries = p.queries.compactMap(strip)
        let left = Words.contentWords(p.text).filter { !nameWords.contains($0) && !filler.contains($0) }
        if left.isEmpty {
            p.text = nil
            p.gateText = nil
            p.queries = []
            p.words = []
            p.quality = true
        }
        return p
    }
}
