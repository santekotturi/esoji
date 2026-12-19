import Foundation

/// The standardisations the Python uses. They differ in how they treat missing values, so each is kept apart:
/// mixing them up moves scores by more than the parity tolerance.
public enum Stats {
    static func mean(_ x: [Double]) -> Double { x.isEmpty ? .nan : x.reduce(0, +) / Double(x.count) }

    /// Population standard deviation (numpy's default).
    static func std(_ x: [Double], mean m: Double) -> Double {
        x.isEmpty ? .nan : (x.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(x.count)).squareRoot()
    }

    /// np.median of these values.
    static func median(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return .nan }
        let s = x.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    static func standardise(_ x: [Double]) -> [Double] {
        let m = mean(x), sd = std(x, mean: m) + 1e-9
        return x.map { ($0 - m) / sd }
    }

    /// engine._z and suggest._z: missing (non-finite) values become the median of the rest; none finite: zeros.
    public static func z(_ x: [Double]) -> [Double] {
        let ok = x.filter(\.isFinite)
        guard !ok.isEmpty else { return [Double](repeating: 0, count: x.count) }
        let med = median(ok)
        return standardise(x.map { $0.isFinite ? $0 : med })
    }

    /// sets._z: as z(), and a set of one is all zeros.
    public static func zSets(_ x: [Double]) -> [Double] {
        x.count < 2 ? [Double](repeating: 0, count: x.count) : z(x)
    }

    /// worker._z: NaN becomes the median of the rest (np.nan_to_num), then standardised.
    public static func zWorker(_ x: [Double]) -> [Double] {
        let ok = x.filter { !$0.isNaN }
        let med = ok.isEmpty ? 0 : median(ok)
        return standardise(x.map { $0.isNaN ? med : $0 })
    }

    /// quality._zf: standardised over the finite values; missing stays NaN (one value alone: 0).
    public static func zf(_ x: [Double]) -> [Double] {
        let ok = x.filter(\.isFinite)
        var out = [Double](repeating: .nan, count: x.count)
        if ok.count >= 2 {
            let m = mean(ok), sd = std(ok, mean: m) + 1e-9
            for i in x.indices where x[i].isFinite { out[i] = (x[i] - m) / sd }
        } else if !ok.isEmpty {
            for i in x.indices where x[i].isFinite { out[i] = 0 }
        }
        return out
    }

    /// Rank of each value / (n - 1): x.argsort().argsort() / max(n - 1, 1). Ties keep their order.
    public static func rankFraction(_ x: [Double]) -> [Double] {
        let order = x.indices.sorted { lessNaNLast(x[$0], x[$1]) || (!lessNaNLast(x[$1], x[$0]) && $0 < $1) }
        var out = [Double](repeating: 0, count: x.count)
        let d = Double(max(x.count - 1, 1))
        for (r, i) in order.enumerated() { out[i] = Double(r) / d }
        return out
    }

    /// numpy sorts NaN last.
    static func lessNaNLast(_ a: Double, _ b: Double) -> Bool {
        if a.isNaN { return false }
        if b.isNaN { return true }
        return a < b
    }

    /// quality.percentile: percentile among the finite values; NaN stays NaN.
    public static func percentile(_ x: [Double]) -> [Double] {
        let ok = x.indices.filter { x[$0].isFinite }
        var out = [Double](repeating: .nan, count: x.count)
        let r = rankFraction(ok.map { x[$0] })
        for (k, i) in ok.enumerated() { out[i] = r[k] }
        return out
    }

    /// np.percentile(x, q), linear interpolation.
    static func percentileValue(_ x: [Float], _ q: Double) -> Double {
        let s = x.map(Double.init).sorted()
        guard !s.isEmpty else { return .nan }
        let pos = q / 100 * Double(s.count - 1)
        let lo = Int(pos.rounded(.down)), hi = min(lo + 1, s.count - 1)
        let f = pos - Double(lo)
        return s[lo] + (s[hi] - s[lo]) * f
    }

    /// Indices sorted by score, best first; ties keep their order (a stable argsort of -score).
    static func descending(_ s: [Double]) -> [Int] {
        s.indices.sorted { a, b in
            let x = s[a], y = s[b]
            if x.isNaN || y.isNaN { return x.isNaN == y.isNaN ? a < b : y.isNaN }   // NaN last, as numpy
            return x != y ? x > y : a < b
        }
    }
}
