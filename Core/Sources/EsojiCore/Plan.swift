import Foundation

/// Any JSON value: a plan as a planner (a model, or the app's on-device step) wrote it.
public enum JSONValue: Sendable, Equatable, Codable {
    case null, bool(Bool), int(Int), double(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// Python truthiness.
    var truthy: Bool {
        switch self {
        case .null: return false
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }

    /// Python's str() of the value, for the values plans hold.
    var pyString: String {
        switch self {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .double(let d): return d == d.rounded() && abs(d) < 1e16 ? String(format: "%.1f", d) : String(d)
        case .string(let s): return s
        case .array(let a): return "[" + a.map(\.pyRepr).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.map { "'\($0.key)': \($0.value.pyRepr)" }.joined(separator: ", ") + "}"
        }
    }

    private var pyRepr: String { if case .string(let s) = self { return "'\(s)'" }; return pyString }
}

/// A search plan (searcheval/engine.py's format, see its module doc), every field coerced by normalize().
public struct Plan: Sendable, Equatable {
    public var text: String?
    public var avoid: String?
    public var avoids: [String] = []
    public var people: [String] = []
    public var notPeople: [String] = []
    public var labels: [String] = []
    public var places: [String] = []
    public var dateFrom: String?
    public var dateTo: String?
    public var kind: String?
    public var quality = false
    public var sound: String?
    public var words: [String] = []
    public var gateText: String?
    public var queries: [String] = []
    public var like: [String] = []
    public var exclude: [String] = []
    public var within: [String] = []
    public var favorite = false
    public var nobody = false
    public var notPlaces: [String] = []
    /// Near a point (km around it): the phone's place filter, from GPS, where Photos' place names aren't available.
    /// Not in the Python engine; a plan without it ranks exactly as there.
    public var near: Near?

    public struct Near: Sendable, Equatable {
        public var lat: Double, lon: Double, km: Double?
        public init(lat: Double, lon: Double, km: Double? = nil) { self.lat = lat; self.lon = lon; self.km = km }
    }

    public init() {}

    public static let maxAlternates = 4      // besides `text`; more costs an embedding each and drifts from what was asked

    /// engine.normalize: models bend the format (lists for strings, strings for lists, "null"); coerce every field.
    public static func normalize(_ plan: [String: JSONValue]) -> Plan {
        func text(_ v: JSONValue?) -> String? {
            var s: String
            switch v {
            case .none, .null?: s = ""
            case .array(let a)?: s = Py.strip(a.filter(\.truthy).map(\.pyString).joined(separator: ", "))
            case let x?: s = Py.strip(x.pyString)
            }
            if case .null? = v { s = "" }
            return ["", "null", "none"].contains(Py.lower(s)) ? nil : s
        }
        func lst(_ v: JSONValue?) -> [String] {
            switch v {
            case .none, .null?: return []
            case .string(let s)?:
                let t = Py.strip(s)
                return !t.isEmpty && !["null", "none"].contains(Py.lower(t)) ? [s] : []
            case .array(let a)?: return a.filter(\.truthy).map { Py.strip($0.pyString) }.filter { !$0.isEmpty }
            case .object(let o)?: return o.keys.map(Py.strip).filter { !$0.isEmpty }      // iterating a dict: its keys
            default: return []                                                          // Python would raise
            }
        }
        var p = Plan()
        p.text = text(plan["text"])
        let given = lst(plan["avoids"])
        let joined = given.joined(separator: ", ")      // a saved plan's "avoid" is its "avoids" joined: not one more thing
        let a = plan["avoid"]
        let fromA: [String?]
        if case .array? = a { fromA = lst(a) } else { fromA = !given.isEmpty && text(a) == joined ? [] : [text(a)] }
        p.avoids = Words.unique((fromA + given).compactMap { $0 }.filter { !$0.isEmpty })
        p.avoid = p.avoids.isEmpty ? nil : p.avoids.joined(separator: ", ")
        p.people = lst(plan["people"])
        p.notPeople = lst(plan["not_people"])
        p.labels = lst(plan["labels"])
        p.places = lst(plan["places"])
        p.dateFrom = text(plan["date_from"])
        p.dateTo = text(plan["date_to"])
        p.kind = text(plan["kind"])
        switch plan["quality"] {
        case .bool(true)?: p.quality = true
        case let q?: p.quality = Py.lower(q.pyString) == "true"
        case nil: p.quality = false
        }
        p.sound = text(plan["sound"])
        p.words = lst(plan["words"])
        p.gateText = text(plan["gate_text"])
        p.queries = alternates(lst(plan["queries"]), main: p.text)
        p.like = lst(plan["like"])
        p.exclude = lst(plan["exclude"])
        p.within = lst(plan["within"])
        p.favorite = plan["favorite"] == .bool(true)
        p.nobody = plan["nobody"] == .bool(true)
        p.notPlaces = lst(plan["not_places"])
        p.near = near(plan["near"])
        return p
    }

    /// {"lat", "lon", "km"} or [lat, lon, km]; anything else (or a point not on Earth) is no `near`.
    static func near(_ v: JSONValue?) -> Near? {
        func num(_ x: JSONValue?) -> Double? {
            switch x {
            case .int(let i)?: return Double(i)
            case .double(let d)?: return d
            case .string(let s)?: return Double(Py.strip(s))
            default: return nil
            }
        }
        let lat: Double?, lon: Double?, km: Double?
        switch v {
        case .object(let o)?: lat = num(o["lat"]); lon = num(o["lon"]); km = num(o["km"])
        case .array(let a)? where a.count >= 2: lat = num(a[0]); lon = num(a[1]); km = a.count > 2 ? num(a[2]) : nil
        default: return nil
        }
        guard let lat, let lon, (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return Near(lat: lat, lon: lon, km: km)
    }

    /// Distinct alternatives in the planner's order, without the main text, capped.
    static func alternates(_ queries: [String], main: String?) -> [String] {
        var seen: Set<String> = [Py.lower(main ?? "")]
        var out: [String] = []
        for q in queries where seen.insert(Py.lower(q)).inserted { out.append(q) }
        return Array(out.prefix(maxAlternates))
    }

    /// The plan in the JSON form engine.normalize returns (what `rules.plan` and `search_plans.plan` hold).
    public var json: [String: JSONValue] {
        func s(_ v: String?) -> JSONValue { v.map(JSONValue.string) ?? .null }
        func l(_ v: [String]) -> JSONValue { .array(v.map(JSONValue.string)) }
        var out: [String: JSONValue] = ["text": s(text), "avoid": s(avoid), "avoids": l(avoids), "people": l(people), "not_people": l(notPeople),
                "labels": l(labels), "places": l(places), "date_from": s(dateFrom), "date_to": s(dateTo), "kind": s(kind),
                "quality": .bool(quality), "sound": s(sound), "words": l(words), "gate_text": s(gateText),
                "queries": l(queries), "like": l(like), "exclude": l(exclude), "within": l(within),
                "favorite": .bool(favorite), "nobody": .bool(nobody), "not_places": l(notPlaces)]
        if let n = near {      // only when set, so a plan without one is the Python's
            out["near"] = .object(["lat": .double(n.lat), "lon": .double(n.lon), "km": n.km.map(JSONValue.double) ?? .null])
        }
        return out
    }
}
