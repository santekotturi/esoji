import Foundation

/// Python's string rules where ranking depends on them: `[\w']+` tokens, str.lower(), `in`, whole-word regexes.
/// Everything works on Unicode code points, as Python's str does (Swift's Character would merge combining marks).
enum Py {
    /// Python's `\w` for str patterns: letters (L*), digits and numerics (Nd, Nl, No), and "_".
    static func isWord(_ s: Unicode.Scalar) -> Bool {
        if s == "_" { return true }
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    static func lower(_ s: String) -> String { s.lowercased() }

    /// re.findall(r"[\w']+", s)
    static func wordRuns(_ s: String) -> [String] {
        var out: [String] = []
        var cur = String.UnicodeScalarView()
        for c in s.unicodeScalars {
            if isWord(c) || c == "'" { cur.append(c) } else if !cur.isEmpty { out.append(String(cur)); cur = .init() }
        }
        if !cur.isEmpty { out.append(String(cur)) }
        return out
    }

    static func len(_ s: String) -> Int { s.unicodeScalars.count }

    /// Python's str.strip(): Unicode whitespace from both ends.
    static func strip(_ s: String) -> String {
        let sc = Array(s.unicodeScalars)
        var a = 0, b = sc.count
        while a < b && sc[a].properties.isWhitespace { a += 1 }
        while b > a && sc[b - 1].properties.isWhitespace { b -= 1 }
        var v = String.UnicodeScalarView(); v.append(contentsOf: sc[a..<b])
        return String(v)
    }

    /// Python's `needle in hay` on code points.
    static func contains(_ hay: [Unicode.Scalar], _ needle: [Unicode.Scalar]) -> Bool {
        find(hay, needle, from: 0) != nil
    }

    static func find(_ hay: [Unicode.Scalar], _ needle: [Unicode.Scalar], from: Int) -> Int? {
        if needle.isEmpty { return from <= hay.count ? from : nil }
        guard hay.count >= needle.count else { return nil }
        var i = from
        while i <= hay.count - needle.count {
            if hay[i] == needle[0] {
                var j = 1
                while j < needle.count && hay[i + j] == needle[j] { j += 1 }
                if j == needle.count { return i }
            }
            i += 1
        }
        return nil
    }

    static func scalars(_ s: String) -> [Unicode.Scalar] { Array(s.unicodeScalars) }

    /// Python compares strings by code point.
    static func less(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
    }
}

/// The engine's word rules (searcheval/engine.py): stems, stop words, content words, FTS5 queries.
public enum Words {
    static let stop: Set<String> = Set("""
        a an the and or of in on at to for with without from by into onto over under near is are was were be
        been my me i we us our you your his her their its it this that these those some any all photo photos picture pictures
        pic pics image images shot shots video videos clip clips show find of no not one where when what who which like
        just very really get got have has had do does did
        """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))

    public static func stem(_ word: String) -> String {
        var w = Array(Py.lower(word).unicodeScalars)
        while w.first == "'" { w.removeFirst() }
        while w.last == "'" { w.removeLast() }
        func s(_ x: ArraySlice<Unicode.Scalar>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: x); return String(v) }
        func ends(_ suf: String) -> Bool { let t = Array(suf.unicodeScalars); return w.count >= t.count && Array(w.suffix(t.count)) == t }
        if ends("'s") { w.removeLast(2) }
        if w.count > 4 && ends("ies") { return s(w.dropLast(3)) + "y" }
        if w.count > 3 && ends("es") && "sxz".unicodeScalars.contains(w[w.count - 3]) { return s(w.dropLast(2)) }
        if w.count > 3 && ends("s") && !ends("ss") { return s(w.dropLast(1)) }
        return s(w[...])
    }

    public static func tokens(_ text: String?) -> [String] {
        Py.wordRuns(Py.lower(text ?? "")).filter { Py.len($0) > 1 }.map(stem)
    }

    public static func contentWords(_ text: String?) -> [String] {
        unique(tokens(text).filter { !stop.contains($0) })
    }

    /// engine._fts: every word of these (lower-cased, 2+ letters, once each) as a prefix, OR'd.
    static func ftsAny(_ words: [String]) -> String {
        var toks: [String] = []
        for w in words { toks += Py.wordRuns(Py.lower(w)).filter { Py.len($0) > 1 } }
        return unique(toks).map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    /// search._fts_query: the same, without removing repeats.
    static func ftsQuery(_ words: String) -> String {
        Py.wordRuns(Py.lower(words)).filter { Py.len($0) > 1 }.map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    /// search._fts_phrase: a place as a phrase of whole words ("San Francisco" never matches "Santa Cruz").
    static func ftsPhrase(_ words: String) -> String {
        let toks = Py.wordRuns(Py.lower(words)).filter { !$0.isEmpty }
        return toks.isEmpty ? "" : "\"" + toks.map { $0.replacingOccurrences(of: "\"", with: "") }.joined(separator: " ") + "\""
    }

    static func unique(_ xs: [String]) -> [String] {
        var seen = Set<String>()
        return xs.filter { seen.insert($0).inserted }
    }
}

/// engine.whole(): a name as whole words, case-insensitive, anywhere in a text ("San Francisco" matches
/// "South San Francisco", never "Santa Cruz").
struct WholeWord {
    let needle: [Unicode.Scalar]

    init(_ name: String) { needle = Py.scalars(Py.lower(Py.strip(name))) }

    /// `hay` must already be lower-cased code points.
    func matches(_ hay: [Unicode.Scalar]) -> Bool {
        var from = 0
        while let i = Py.find(hay, needle, from: from) {
            let before = i == 0 || !Py.isWord(hay[i - 1])
            let end = i + needle.count
            let after = end >= hay.count || !Py.isWord(hay[end])
            if before && after { return true }
            from = i + 1
            if from > hay.count { break }
        }
        return false
    }
}

/// Python's difflib.get_close_matches (no junk), for resolving a place the user typed to the library's own words.
enum Difflib {
    static func closeMatches(_ word: String, _ possibilities: [String], n: Int = 3, cutoff: Double = 0.6) -> [String] {
        let b = Py.scalars(word)
        var b2j: [Unicode.Scalar: [Int]] = [:]
        for (j, e) in b.enumerated() { b2j[e, default: []].append(j) }
        if b.count >= 200 {             // autojunk: very common elements of a long word aren't matched
            let ntest = b.count / 100 + 1
            for (e, idx) in b2j where idx.count > ntest { b2j[e] = nil }
        }
        var bcount: [Unicode.Scalar: Int] = [:]
        for e in b { bcount[e, default: 0] += 1 }
        var result: [(Double, String)] = []
        for x in possibilities {
            let a = Py.scalars(x)
            let la = a.count, lb = b.count
            let total = Double(la + lb)
            func r(_ m: Int) -> Double { total > 0 ? 2.0 * Double(m) / total : 1.0 }
            guard r(min(la, lb)) >= cutoff else { continue }            // real_quick_ratio
            var avail: [Unicode.Scalar: Int] = [:]
            var q = 0
            for e in a {
                let have = avail[e] ?? bcount[e] ?? 0
                avail[e] = have - 1
                if have > 0 { q += 1 }
            }
            guard r(q) >= cutoff else { continue }                     // quick_ratio
            let ratio = r(matches(a, b, b2j))
            if ratio >= cutoff { result.append((ratio, x)) }
        }
        // heapq.nlargest on (score, word) tuples: ties go to the larger word
        result.sort { $0.0 != $1.0 ? $0.0 > $1.0 : Py.less($1.1, $0.1) }
        return result.prefix(n).map { $0.1 }
    }

    /// Sum of SequenceMatcher(None, a, b).get_matching_blocks() sizes.
    private static func matches(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar], _ b2j: [Unicode.Scalar: [Int]]) -> Int {
        var queue = [(0, a.count, 0, b.count)]
        var total = 0
        while let (alo, ahi, blo, bhi) = queue.popLast() {
            let (i, j, k) = longest(a, b, b2j, alo, ahi, blo, bhi)
            if k > 0 {
                total += k
                if alo < i && blo < j { queue.append((alo, i, blo, j)) }
                if i + k < ahi && j + k < bhi { queue.append((i + k, ahi, j + k, bhi)) }
            }
        }
        return total
    }

    private static func longest(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar], _ b2j: [Unicode.Scalar: [Int]],
                                _ alo: Int, _ ahi: Int, _ blo: Int, _ bhi: Int) -> (Int, Int, Int) {
        var besti = alo, bestj = blo, bestsize = 0
        var j2len: [Int: Int] = [:]
        for i in alo..<ahi {
            var new: [Int: Int] = [:]
            for j in b2j[a[i]] ?? [] {
                if j < blo { continue }
                if j >= bhi { break }
                let k = (j2len[j - 1] ?? 0) + 1
                new[j] = k
                if k > bestsize { besti = i - k + 1; bestj = j - k + 1; bestsize = k }
            }
            j2len = new
        }
        // extend over equal elements the popular-element pruning skipped (nothing is junk here)
        while besti > alo && bestj > blo && a[besti - 1] == b[bestj - 1] {
            besti -= 1; bestj -= 1; bestsize += 1
        }
        while besti + bestsize < ahi && bestj + bestsize < bhi && a[besti + bestsize] == b[bestj + bestsize] {
            bestsize += 1
        }
        return (besti, bestj, bestsize)
    }
}
