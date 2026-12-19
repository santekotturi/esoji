import Accelerate
import Foundation

/// Embeddings as one contiguous row-major Float matrix, with the ids in row order. Stored in the index as float16
/// (the `embeddings` table); math is float32, like the Python's numpy.
public struct Vectors: Sendable {
    public static let defaultDim = 768

    public private(set) var ids: [String] = []
    public private(set) var storage: [Float] = []
    public let dim: Int
    public var count: Int { ids.count }

    public init(dim: Int = Vectors.defaultDim) { self.dim = dim }

    public init(ids: [String], storage: [Float], dim: Int = Vectors.defaultDim) {
        precondition(storage.count == ids.count * dim)
        self.ids = ids; self.storage = storage; self.dim = dim
    }

    public init(ids: [String], rows: [[Float]]) {
        dim = rows.first?.count ?? Vectors.defaultDim
        self.ids = ids
        storage = rows.flatMap { $0 }
        precondition(storage.count == ids.count * dim)
    }

    /// Appends one float16 row. A blob of the wrong size (another model's) is skipped.
    public mutating func appendFloat16(id: String, _ bytes: UnsafeRawBufferPointer) {
        guard bytes.count == dim * 2 else { return }
        let start = storage.count
        storage.append(contentsOf: repeatElement(0, count: dim))
        storage.withUnsafeMutableBufferPointer { dst in
            var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), height: 1, width: vImagePixelCount(dim), rowBytes: dim * 2)
            var d = vImage_Buffer(data: dst.baseAddress! + start, height: 1, width: vImagePixelCount(dim), rowBytes: dim * 4)
            vImageConvert_Planar16FtoPlanarF(&s, &d, 0)
        }
        ids.append(id)
    }

    public mutating func reserveCapacity(_ rows: Int) {
        ids.reserveCapacity(rows)
        storage.reserveCapacity(rows * dim)
    }

    public mutating func append(id: String, _ row: [Float]) {
        precondition(row.count == dim)
        ids.append(id); storage.append(contentsOf: row)
    }

    public func row(_ i: Int) -> [Float] { Array(storage[i * dim..<(i + 1) * dim]) }

    /// The rows at these positions, in this order.
    public func rows(_ idx: [Int]) -> Vectors {
        var s = [Float](); s.reserveCapacity(idx.count * dim)
        for i in idx { s.append(contentsOf: storage[i * dim..<(i + 1) * dim]) }
        return Vectors(ids: idx.map { ids[$0] }, storage: s, dim: dim)
    }

    /// Every row · q (mat @ q).
    public func dot(_ q: [Float]) -> [Float] {
        precondition(q.count == dim)
        guard count > 0 else { return [] }
        var out = [Float](repeating: 0, count: count)
        storage.withUnsafeBufferPointer { a in
            q.withUnsafeBufferPointer { b in
                vDSP_mmul(a.baseAddress!, 1, b.baseAddress!, 1, &out, 1, vDSP_Length(count), 1, vDSP_Length(dim))
            }
        }
        return out
    }

    /// row i · q for the given rows only (mat[idx] @ q).
    public func dot(_ q: [Float], rows idx: [Int]) -> [Float] {
        storage.withUnsafeBufferPointer { a in
            q.withUnsafeBufferPointer { b in
                idx.map { i in
                    var r: Float = 0
                    vDSP_dotpr(a.baseAddress! + i * dim, 1, b.baseAddress!, 1, &r, vDSP_Length(dim))
                    return r
                }
            }
        }
    }

    /// Rows a..<b of this matrix times P's rows, transposed: [b-a, P.count] row-major (mat[a:b] @ P.T).
    public func block(_ a: Int, _ b: Int, times pt: [Float], pCount: Int) -> [Float] {
        var out = [Float](repeating: 0, count: (b - a) * pCount)
        storage.withUnsafeBufferPointer { s in
            vDSP_mmul(s.baseAddress! + a * dim, 1, pt, 1, &out, 1, vDSP_Length(b - a), vDSP_Length(pCount), vDSP_Length(dim))
        }
        return out
    }

    /// The matrix transposed ([dim, count] row-major), for block().
    public func transposed() -> [Float] {
        var out = [Float](repeating: 0, count: storage.count)
        vDSP_mtrans(storage, 1, &out, 1, vDSP_Length(dim), vDSP_Length(count))
        return out
    }

    /// Mean of the given rows (all when nil), accumulated in Double.
    public func mean(_ idx: [Int]? = nil) -> [Float] {
        var acc = [Double](repeating: 0, count: dim)
        let rows = idx ?? Array(0..<count)
        guard !rows.isEmpty else { return [Float](repeating: .nan, count: dim) }
        for i in rows {
            let base = i * dim
            for d in 0..<dim { acc[d] += Double(storage[base + d]) }
        }
        return acc.map { Float($0 / Double(rows.count)) }
    }

    /// The k best rows for q, best first (ties: lower row first).
    public func topK(_ q: [Float], k: Int) -> [(index: Int, score: Float)] {
        Vectors.topK(dot(q), k: k)
    }

    public static func topK(_ scores: [Float], k: Int) -> [(index: Int, score: Float)] {
        let order = scores.indices.sorted { scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1 }
        return order.prefix(k).map { ($0, scores[$0]) }
    }

    // MARK: float16

    /// A row as the index stores it: float16, little-endian (numpy's astype(float16), round to nearest even).
    public static func float16Data(_ v: [Float]) -> Data {
        var out = Data(count: v.count * 2)
        out.withUnsafeMutableBytes { dst in
            v.withUnsafeBufferPointer { src in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!), height: 1, width: vImagePixelCount(v.count), rowBytes: v.count * 4)
                var d = vImage_Buffer(data: dst.baseAddress!, height: 1, width: vImagePixelCount(v.count), rowBytes: v.count * 2)
                vImageConvert_PlanarFtoPlanar16F(&s, &d, 0)
            }
        }
        return out
    }

    public static func floats(float16 data: Data) -> [Float] {
        var v = Vectors(dim: data.count / 2)
        data.withUnsafeBytes { v.appendFloat16(id: "", $0) }
        return v.storage
    }

    /// Unit length (zero stays zero).
    public static func normalized(_ v: [Float]) -> [Float] {
        var n: Float = 0
        vDSP_svesq(v, 1, &n, vDSP_Length(v.count))
        let s = max(n.squareRoot(), 1e-12)
        return v.map { $0 / s }
    }
}
