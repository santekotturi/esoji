import Foundation

/// Turns words into query embeddings. The model (EmbeddingGemma 2) isn't in this package: the app supplies it.
/// Each vector is the model's embedding of the text as a search query (taste/search.py prefixes
/// "task: search result | query: "), unit length, 768 floats, in the order of `texts`.
public protocol TextEmbedder: Sendable {
    func embed(_ texts: [String]) async throws -> [[Float]]
}

/// Query vectors already computed, by text. The ranking itself is synchronous and reads them from here.
public struct TextVectors: Sendable {
    public var byText: [String: [Float]]

    public init(_ byText: [String: [Float]] = [:]) {
        self.byText = byText.mapValues(Vectors.normalized)
    }

    public subscript(_ text: String) -> [Float] {
        guard let v = byText[text] else { preconditionFailure("no query vector for a text the ranking needs") }
        return v
    }

    /// The mean of several texts' vectors (not re-normalised, as np.mean).
    func mean(_ texts: [String]) -> [Float] {
        let vs = texts.map { self[$0] }
        guard let first = vs.first else { return [] }
        var acc = [Float](repeating: 0, count: first.count)
        for v in vs { for i in acc.indices { acc[i] += v[i] } }
        return acc.map { $0 / Float(vs.count) }
    }

    /// Embeds what isn't here yet.
    public static func fetch(_ texts: [String], with embedder: some TextEmbedder, into have: TextVectors = TextVectors()) async throws -> TextVectors {
        var out = have
        let missing = Words.unique(texts).filter { out.byText[$0] == nil }
        guard !missing.isEmpty else { return out }
        let vs = try await embedder.embed(missing)
        guard vs.count == missing.count else { throw SQLError(description: "embedder returned \(vs.count) vectors for \(missing.count) texts") }
        for (t, v) in zip(missing, vs) { out.byText[t] = Vectors.normalized(v) }
        return out
    }
}

/// A TextEmbedder over vectors computed elsewhere (fixtures, the CLI's --vectors file).
public struct StaticEmbedder: TextEmbedder {
    public let vectors: [String: [Float]]
    public init(_ vectors: [String: [Float]]) { self.vectors = vectors }

    public func embed(_ texts: [String]) async throws -> [[Float]] {
        try texts.map { t in
            guard let v = vectors[t] else { throw SQLError(description: "no vector for \"\(t.prefix(40))\"") }
            return v
        }
    }
}
