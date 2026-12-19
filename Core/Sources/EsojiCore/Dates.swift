import Foundation

/// ISO dates as the Python reads them (datetime.fromisoformat, naive = this Mac's or phone's local time).
enum Dates {
    /// engine._ts: the first 10 characters as a date; end: that day's 23:59:59. Not a date: nil.
    static func engineTimestamp(_ d: String?, end: Bool = false) -> Double? {
        guard let d, !d.isEmpty else { return nil }
        var v = String.UnicodeScalarView(); v.append(contentsOf: d.unicodeScalars.prefix(10))
        guard var c = parse(String(v)), c.hour == nil else { return nil }
        if end { c.hour = 23; c.minute = 59; c.second = 59 }
        return timestamp(c)
    }

    /// search._ts: the whole string (date or date and time); end and a bare date: that day's 23:59:59.
    static func searchTimestamp(_ d: String?, end: Bool = false) -> Double? {
        guard let d, !d.isEmpty, var c = parse(d) else { return nil }
        if end && Py.len(d) <= 10 { c.hour = 23; c.minute = 59; c.second = 59; c.nanosecond = 0 }
        return timestamp(c)
    }

    private static func timestamp(_ c: DateComponents) -> Double? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = c.timeZone ?? .current
        var c = c
        c.hour = c.hour ?? 0; c.minute = c.minute ?? 0; c.second = c.second ?? 0
        return cal.date(from: c)?.timeIntervalSince1970
    }

    /// YYYY-MM-DD or YYYYMMDD, optionally followed by T or space and HH[:MM[:SS[.ffffff]]] and Z or ±HH:MM.
    static func parse(_ s: String) -> DateComponents? {
        let ch = Array(s.unicodeScalars)
        var i = 0
        func digits(_ n: Int) -> Int? {
            guard i + n <= ch.count else { return nil }
            var v = 0
            for k in 0..<n {
                guard let d = ch[i + k].properties.numericType == .decimal ? Int(String(ch[i + k])) : nil, ch[i + k].isASCII else { return nil }
                v = v * 10 + d
            }
            i += n
            return v
        }
        func eat(_ c: Unicode.Scalar) -> Bool { if i < ch.count && ch[i] == c { i += 1; return true }; return false }
        guard let y = digits(4) else { return nil }
        let dashed = eat("-")
        guard let mo = digits(2) else { return nil }
        if dashed { guard eat("-") else { return nil } }
        guard let day = digits(2), (1...12).contains(mo), day >= 1 else { return nil }
        var c = DateComponents(year: y, month: mo, day: day)
        guard Calendar(identifier: .gregorian).range(of: .day, in: .month, for: Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: mo))!)!.contains(day) else { return nil }
        if i == ch.count { return c }
        guard eat("T") || eat(" ") else { return nil }
        guard let h = digits(2), h < 24 else { return nil }
        c.hour = h
        if eat(":") {
            guard let mi = digits(2), mi < 60 else { return nil }
            c.minute = mi
            if eat(":") {
                guard let se = digits(2), se < 60 else { return nil }
                c.second = se
                if eat(".") || eat(",") {
                    var frac = 0.0, scale = 0.1
                    while i < ch.count, ch[i].isASCII, let d = Int(String(ch[i])) { frac += Double(d) * scale; scale /= 10; i += 1 }
                    c.nanosecond = Int(frac * 1e9)
                }
            }
        }
        if i == ch.count { return c }
        if eat("Z") { c.timeZone = TimeZone(secondsFromGMT: 0); return i == ch.count ? c : nil }
        let sign: Int
        if eat("+") { sign = 1 } else if eat("-") { sign = -1 } else { return nil }
        guard let oh = digits(2) else { return nil }
        _ = eat(":")
        let om = digits(2) ?? 0
        c.timeZone = TimeZone(secondsFromGMT: sign * (oh * 3600 + om * 60))
        return i == ch.count ? c : nil
    }
}
