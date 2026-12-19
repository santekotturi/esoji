import Foundation

/// Quick understanding (searcheval/understand.py): a query becomes a plan by rules and the library's own names, with
/// no language model, in about a millisecond, so instant results don't wait for one. It recognises dates (years,
/// months, seasons, "last summer", "yesterday", Christmas...), the kind (videos, screenshots, photos), People names,
/// "me" and "my dog", place names the library knows, "no ..." / "without ..." and words asking for the best. What's
/// left is what the photos should look like. `merge` then keeps a planner's plan honest with it (engine.merge).
public enum Understand {
    /// A calendar day (no time zone): Python's datetime.date.
    public struct Day: Sendable, Equatable, Comparable {
        public var year: Int, month: Int, day: Int
        public init(_ year: Int, _ month: Int, _ day: Int) { self.year = year; self.month = month; self.day = day }

        public static func < (a: Day, b: Day) -> Bool { (a.year, a.month, a.day) < (b.year, b.month, b.day) }

        /// Today in this device's calendar.
        public static func today(_ now: Date = Date()) -> Day {
            let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: now)
            return Day(c.year!, c.month!, c.day!)
        }

        var iso: String { String(format: "%04d-%02d-%02d", year, month, day) }

        private static var utc: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }
        func adding(days: Int) -> Day {
            let d = Self.utc.date(byAdding: .day, value: days, to: Self.utc.date(from: DateComponents(year: year, month: month, day: day))!)!
            let c = Self.utc.dateComponents([.year, .month, .day], from: d)
            return Day(c.year!, c.month!, c.day!)
        }
        static func lastDay(_ y: Int, _ m: Int) -> Int {
            utc.range(of: .day, in: .month, for: utc.date(from: DateComponents(year: y, month: m))!)!.count
        }
    }

    static let monthNames = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
                             "october", "november", "december"]
    static let monthAbbr = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
    /// calendar.month_name and month_abbr, lower-cased, without "may" (usually a verb; "May 2026" still works).
    static let months: [(String, Int)] = {
        var out: [(String, Int)] = []
        for (i, m) in monthNames.enumerated() where m != "may" { out.append((m, i + 1)) }
        for (i, m) in monthAbbr.enumerated() where m != "may" { out.append((m, i + 1)) }
        return out
    }()
    static let monthAlternation: String = {
        // longest first, as sorted(MONTHS, key=len, reverse=True)
        let keys = months.map(\.0).enumerated().sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
        return keys.map(\.element).joined(separator: "|")
    }()
    static func month(_ name: String) -> Int? { months.first { $0.0 == name }?.1 }
    static let seasons: [String: (Int, Int)] = ["spring": (3, 5), "summer": (6, 8), "fall": (9, 11), "autumn": (9, 11), "winter": (12, 2)]
    static let quality = #"\b(good|great|best|nicest|beautiful|stunning|amazing|favou?rites?|frame[- ]?worthy|frame|keepers?)\b"#
    static let kinds: [(String, String)] = [("video", "video"), ("videos", "video"), ("clip", "video"), ("clips", "video"),
                                            ("footage", "video"), ("screenshot", "screenshot"), ("screenshots", "screenshot"),
                                            ("photo", "photo"), ("photos", "photo")]
    static let me = ["me", "myself", "selfie", "selfies"]
    static let genericPlaceWords: Set<String> = ["lake", "beach", "river", "mountain", "mountains", "park", "forest", "desert",
        "ocean", "sea", "home", "city", "island", "bay", "valley", "canyon", "creek", "falls", "trail", "road", "camp",
        "united states", "us", "canada", "mexico", "america", "north", "south", "east", "west"]

    private static func monthRange(_ y: Int, _ m: Int) -> (Day, Day) { (Day(y, m, 1), Day(y, m, Day.lastDay(y, m))) }

    /// (date_from, date_to, the query with the date words removed). No date: (nil, nil, the query as given).
    public static func parseDates(_ q: String, today: Day = .today()) -> (from: String?, to: String?, rest: String) {
        let t = today
        var s = Py.lower(q)
        var span: (Day, Day)?
        func take(_ pattern: String) -> [String?]? {
            guard let m = Rx.search(pattern, s) else { return nil }
            s = Py.strip(Rx.before(m, s) + " " + Rx.after(m, s))
            return m.groups
        }
        if let g = take(#"\b(christmas|xmas)\s*(\d{4})?\b"#) {
            let y = g[2].flatMap { Int($0) } ?? (t >= Day(t.year, 12, 20) ? t.year : t.year - 1)
            span = (Day(y, 12, 20), Day(y + 1, 1, 1))
        } else if let g = take(#"\bnew year'?s?( eve)?\s*(\d{4})?\b"#) {
            if let y = g[2].flatMap({ Int($0) }) { span = (Day(y - 1, 12, 30), Day(y, 1, 2)) }
            else { span = (Day(t.year - 1, 12, 30), Day(t.year, 1, 2)) }
        } else if let g = take(#"\b(last|this|past)\s+(spring|summer|fall|autumn|winter)\b"#) {
            let (a, b) = seasons[g[2]!]!
            let y: Int
            if g[1] == "this" { y = b > a ? t.year : (t.month == 12 ? t.year : t.year - 1) }
            else if b > a { y = t.month > b ? t.year : t.year - 1 }          // the most recent one that has ended
            else { y = t.month >= 3 ? t.year - 1 : t.year - 2 }              // winter: Dec of y to Feb of y+1
            span = (Day(y, a, 1), monthRange(y + (b < a ? 1 : 0), b).1)
        } else if let g = take(#"\b(spring|summer|fall|autumn|winter)\s+(?:of\s+)?(\d{4})\b"#) {
            let (a, b) = seasons[g[1]!]!
            let y = Int(g[2]!)!
            span = (Day(y, a, 1), monthRange(y + (b < a ? 1 : 0), b).1)
        } else if let g = take(#"\b("# + monthAlternation + #"|may)\s+(?:of\s+)?(\d{4})\b"#) {
            span = monthRange(Int(g[2]!)!, month(g[1]!) ?? 5)
        } else if let g = take(#"\b(?:in\s+)?("# + monthAlternation + #")\b"#) {
            let mo = month(g[1]!)!
            span = monthRange(mo <= t.month ? t.year : t.year - 1, mo)   // the most recent one
        } else if take(#"\blast year\b"#) != nil {
            span = (Day(t.year - 1, 1, 1), Day(t.year - 1, 12, 31))
        } else if take(#"\bthis year\b"#) != nil {
            span = (Day(t.year, 1, 1), t)
        } else if take(#"\blast month\b"#) != nil {
            let prev = Day(t.year, t.month, 1).adding(days: -1)
            span = monthRange(prev.year, prev.month)
        } else if take(#"\bthis month\b"#) != nil {
            span = (Day(t.year, t.month, 1), t)
        } else if take(#"\b(last|past) week\b"#) != nil {
            span = (t.adding(days: -7), t)
        } else if take(#"\byesterday\b"#) != nil {
            span = (t.adding(days: -1), t.adding(days: -1))
        } else if take(#"\btoday\b"#) != nil {
            span = (t, t)
        } else if let g = take(#"\b(?:in\s+)?((?:19|20)\d{2})\b"#) {
            let y = Int(g[1]!)!
            span = (Day(y, 1, 1), Day(y, 12, 31))
        }
        s = Py.strip(Rx.sub(#"\b(from|during|in|on|of)\s*$"#, "", s))
        guard let span else { return (nil, nil, q) }
        return (span.0.iso, span.1.iso, s)
    }

    /// Lower-case dictionary words ("golden", "lake") are never a place on their own; proper nouns are capitalised in
    /// the dictionary, so "Venice" and "Yosemite" still count. No dictionary (an iPhone): the generic words only.
    static let commonWords: Set<String> = {
        var out = genericPlaceWords
        if let text = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let w = Py.strip(String(line))
                if let f = w.unicodeScalars.first, f.properties.isLowercase { out.insert(w) }
            }
        }
        return out
    }()

    /// first word -> [(phrase to look for, place filter)], longest phrase first (understand._place_index).
    static func placeIndex(_ lib: SearchLibrary) -> [String: [(String, String)]] {
        if let cached = lib.placeIndexCache { return cached }
        var idx: [String: [(String, String)]] = [:]
        for name in lib.placeNameOrder {
            let n = lib.placeNames[name] ?? 0
            if n < 3 || Py.len(name) < 3 { continue }
            let ws = name.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            if ws.count == 1 && (commonWords.contains(name) || n < 5) { continue }
            idx[ws[0], default: []].append((name, name))
            if ws.count > 1 && !commonWords.contains(ws[0]) && Py.len(ws[0]) >= 4 { idx[ws[0], default: []].append((ws[0], ws[0])) }
        }
        for k in idx.keys {
            idx[k] = idx[k]!.enumerated().sorted { Py.len($0.element.0) != Py.len($1.element.0) ? Py.len($0.element.0) > Py.len($1.element.0) : $0.offset < $1.offset }.map(\.element)
        }
        lib.placeIndexCache = idx
        return idx
    }

    static func findPlaces(_ lib: SearchLibrary, _ text: String) -> [String] {
        let idx = placeIndex(lib)
        guard !idx.isEmpty else { return [] }
        var text = text
        var found: [String] = []
        for w in Words.unique(Py.wordRuns(text)) {
            for (phrase, filt) in idx[w] ?? [] {
                let p = #"(?<![\w])"# + NSRegularExpression.escapedPattern(for: phrase) + #"(?![\w])"#
                if Rx.search(p, text) != nil {
                    if !found.contains(filt) { found.append(filt) }
                    text = Rx.sub(p, " ", text)
                    break
                }
            }
        }
        return found
    }

    /// understand.quick_plan: the plan in the engine's JSON form (what Plan.normalize and merge take).
    public static func quickPlan(_ lib: SearchLibrary, _ q: String, today: Day = .today()) -> [String: JSONValue] {
        var plan: [String: JSONValue] = [:]
        let (d0, d1, rest) = parseDates(q, today: today)
        if let d0, let d1 { plan["date_from"] = .string(d0); plan["date_to"] = .string(d1) }
        var s = " " + Py.lower(rest) + " "

        for (w, k) in kinds where Rx.search(#"\b"# + w + #"\b"#, s) != nil {
            if k != "photo" || !s.contains("video") { plan["kind"] = .string(k) }
            if k != "photo" { s = Rx.sub(#"\b"# + w + #"\b"#, " ", s) }
            break
        }

        var people: [String] = []
        let byCount = lib.personNameOrder.enumerated().sorted {
            let a = lib.personNames[$0.element] ?? 0, b = lib.personNames[$1.element] ?? 0
            return a != b ? a > b : $0.offset < $1.offset
        }.map(\.element)
        for full in byCount {
            let first = Py.lower(full.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? full)
            for form in [Py.lower(full), first] {
                let e = NSRegularExpression.escapedPattern(for: form)
                if Py.len(form) >= 3 && Rx.search(#"\b"# + e + #"\b"#, s) != nil {
                    people.append(full)
                    s = Rx.sub(#"\b"# + e + #"('s)?\b"#, " ", s)
                    break
                }
            }
        }
        let dog = #"\b(my|the|our) (dog|pup|puppy|doggo)\b"#
        if let pet = lib.pet, Rx.search(dog, s) != nil {
            if !people.contains(pet) { people.append(pet) }
            s = Rx.sub(dog, " dog ", s)
        }
        if let owner = lib.owner, me.contains(where: { Rx.search(#"\b"# + $0 + #"\b"#, s) != nil }) {
            if !people.contains(owner) { people.append(owner) }
            if !s.contains("selfie") { for w in me { s = Rx.sub(#"\b"# + w + #"\b"#, " ", s) } }
        }
        if !people.isEmpty { plan["people"] = .array(people.map(JSONValue.string)) }
        let alone = #"\b(alone|on (his|her|their) own|by (himself|herself|itself))\b"#
        if Rx.search(alone, s) != nil, let owner = lib.owner, !people.contains(owner) {
            plan["not_people"] = .array([.string(owner)])
            s = Rx.sub(alone, " ", s)
        }

        let places = findPlaces(lib, s)
        if !places.isEmpty {
            plan["places"] = .array(places.map(JSONValue.string))
            for p in places { s = Rx.sub(#"(?<![\w])"# + NSRegularExpression.escapedPattern(for: p) + #"(?![\w])"#, " ", s) }
        }

        s = Rx.sub(#"\b(no one|nobody|no-one)( in it| around)?\b"#, " no people ", s)
        if let m = Rx.search(#"\b(?:no|without|not)\s+([\w ]+?)(?=\s*(?:,|$|\band\b|\bbut\b|\bwith\b))"#, Py.strip(s)) {
            plan["avoid"] = .string(Py.strip(m.groups[1] ?? ""))
            s = s.replacingOccurrences(of: m.groups[0] ?? "", with: " ")
            s = Rx.sub(#"\bbut\b"#, " ", s)
        }

        if Rx.search(quality, s) != nil { plan["quality"] = .bool(true) }
        let text = stripChars(Rx.sub(#"\s+"#, " ", s), " ,.")
        let words = Words.contentWords(text).filter { Rx.fullMatch(quality, $0) == false }
        if !words.isEmpty {
            plan["text"] = .string(text)
            plan["words"] = .array(words.map(JSONValue.string))
        } else if people.isEmpty && places.isEmpty && d0 == nil && plan["kind"] == nil && plan["quality"] == nil {
            plan["text"] = .string(q)        // nothing recognised at all: search for the words as typed
            plan["words"] = .array(Words.contentWords(q).map(JSONValue.string))
        }
        if d0 != nil && words.isEmpty { plan["quality"] = .bool(true) }   // "Christmas 2025": the best of that time first
        return plan
    }

    /// engine.merge: a planner's plan, kept honest by the quick understanding of the user's own words. Word coverage
    /// and the strong-match bar use what the user typed, the library's exact People and place names fill gaps, and
    /// only the user can ask for screenshots.
    public static func merge(quick: [String: JSONValue], planned: [String: JSONValue]?, query: String) -> Plan {
        var p = Plan.normalize((planned?.isEmpty ?? true) ? ["text": .string(query)] : planned!)
        if p.text == nil && p.labels.isEmpty && p.people.isEmpty && p.places.isEmpty { p.text = query }
        let q = Plan.normalize(quick)
        p.words = q.words
        p.gateText = q.text ?? query
        if !q.people.isEmpty && p.people.isEmpty { p.people = q.people }
        if !q.places.isEmpty && p.places.isEmpty { p.places = q.places }
        if p.kind == "screenshot" && q.kind != "screenshot" { p.kind = nil }
        if q.kind == "screenshot" { p.kind = "screenshot" }
        return p
    }

    /// worker._known_people: an on-device planner doesn't know this library's People, so keep only names People has,
    /// so a name it isn't sure about can't empty the results.
    public static func knownPeople(_ lib: SearchLibrary, _ planned: [String: JSONValue]) -> [String: JSONValue] {
        let names = lib.personNames.keys.map(Py.lower)
        var out = planned
        for k in ["people", "not_people"] {
            guard case .array(let a)? = out[k] else { continue }
            out[k] = .array(a.filter {
                guard case .string(let p) = $0 else { return false }
                let t = Py.lower(Py.strip(p))
                return !t.isEmpty && names.contains { $0.contains(t) }
            })
        }
        return out
    }

    /// Python's str.strip(chars).
    static func stripChars(_ s: String, _ chars: String) -> String {
        let set = Set(chars.unicodeScalars)
        var sc = Array(s.unicodeScalars)
        while let f = sc.first, set.contains(f) { sc.removeFirst() }
        while let l = sc.last, set.contains(l) { sc.removeLast() }
        var v = String.UnicodeScalarView(); v.append(contentsOf: sc)
        return String(v)
    }
}

/// Python's re.search / re.sub / re.fullmatch, through ICU (Unicode \w and \b, as Python's str patterns).
enum Rx {
    struct Match { let range: NSRange; let groups: [String?] }

    nonisolated(unsafe) private static var cache: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()

    static func regex(_ pattern: String) -> NSRegularExpression {
        lock.lock(); defer { lock.unlock() }
        if let r = cache[pattern] { return r }
        let r = try! NSRegularExpression(pattern: pattern)
        cache[pattern] = r
        return r
    }

    static func search(_ pattern: String, _ s: String) -> Match? {
        let ns = s as NSString
        guard let m = regex(pattern).firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let groups = (0..<m.numberOfRanges).map { i -> String? in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        return Match(range: m.range, groups: groups)
    }

    static func before(_ m: Match, _ s: String) -> String { (s as NSString).substring(to: m.range.location) }
    static func after(_ m: Match, _ s: String) -> String { (s as NSString).substring(from: m.range.location + m.range.length) }

    static func sub(_ pattern: String, _ replacement: String, _ s: String) -> String {
        let ns = s as NSString
        return regex(pattern).stringByReplacingMatches(in: s, range: NSRange(location: 0, length: ns.length),
                                                       withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }

    static func fullMatch(_ pattern: String, _ s: String) -> Bool {
        let ns = s as NSString
        return regex("^(?:" + pattern + ")$").firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) != nil
    }
}
