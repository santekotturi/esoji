import CoreGraphics
import Foundation

/// What indexing and search need from an embedding model. Vectors are unit length, so cosine is a dot product.
protocol PhotoEmbedder: AnyObject, Sendable {
    var kind: EmbedderKind { get }
    /// Identifies the vector space; the index is thrown away when this changes.
    var signature: String { get }
    var dimension: Int { get }
    func embed(images: [CGImage]) async throws -> [[Float]]
    func embed(query: String) async throws -> [Float]
}

/// The runtime that embeds photos and queries. One since 1.0: EmbeddingGemma 2 in Core ML on the Neural Engine (the
/// only one iOS lets a background task use; MLX on the GPU was the test app's other choice, removed 2026-11-22). Kept
/// as a type because the index directory, the change token and the run records are keyed by it.
enum EmbedderKind: String, CaseIterable, Codable, Sendable {
    case coreMLANE = "coreml-ane"

    var title: String { "Core ML · Neural Engine · int8" }
    var spec: ModelSpec { .coreML }
    static var defaultKind: EmbedderKind { .coreMLANE }
    var indexDirectory: String { "index-coreml" }
    var indexURL: URL { AppPaths.support.appendingPathComponent(indexDirectory, isDirectory: true) }
    /// Names the vector space: `embeddings.model` in the index. Known without loading the model, so the index opens
    /// while the model is still loading.
    var signature: String {
        "\(ModelSpec.coreML.variant)@\(ModelSpec.coreML.revision.prefix(12))/768/img\(CoreMLEmbedder.imageTokens)"
    }

    @MainActor func load() async throws -> PhotoEmbedder {
        let directory = try await ModelDownloader.verifiedDirectory(for: spec)
        return try await CoreMLEmbedder(directory: directory)
    }
}
