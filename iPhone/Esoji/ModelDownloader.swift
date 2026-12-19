import Foundation
import CryptoKit
#if !PACKAGING && !DEBUG && !targetEnvironment(simulator)
import BackgroundAssets
import System
#endif

/// One file of a pinned checkpoint: its path, exact size and SHA-256 at that commit.
struct ModelFile: Sendable {
    /// Where it goes under the model directory.
    let path: String
    let size: Int64
    let sha256: String
    let repo: String
    let revision: String
    /// Path in the repo, when it differs from `path`.
    var remotePath: String? = nil
    var url: URL { URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(remotePath ?? path)")! }
}

/// A checkpoint pinned to one Hugging Face commit, so a re-download can never pick up different weights.
struct ModelSpec: Sendable {
    let variant: String
    let repo: String
    let revision: String
    let files: [ModelFile]

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    var packID: String { "\(variant)-\(revision.prefix(12))" }

    var legacyDirectory: URL {
        AppPaths.support.appendingPathComponent("models/\(packID)", isDirectory: true)
    }

    func complete(at root: URL) -> Bool {
        files.allSatisfy { Self.fileSize(root.appendingPathComponent($0.path)) == $0.size }
    }

    // Never trigger a network request while probing the cache, including during overnight work.
    func localDirectory() async -> URL? {
        await Task.detached(priority: .userInitiated) { resolveDirectory() }.value
    }

    private func resolveDirectory() -> URL? {
        let existing = legacyDirectory
        if complete(at: existing) { return existing }
        #if !PACKAGING && !DEBUG && !targetEnvironment(simulator)
        let manager = AssetPackManager.shared
        // Resolve an actual manifest entry. The enclosing directory isn't itself a file selector.
        if manager.assetPackIsAvailableLocally(withID: packID),
           let config = try? manager.url(for: FilePath("\(packID)/config.json")) {
            let folder = config.deletingLastPathComponent()
            if complete(at: folder) { return folder }
        }
        #endif
        return nil
    }

    func isComplete() async -> Bool { await localDirectory() != nil }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Core ML, int8 weights / fp16 activations, compiled `.mlmodelc` (Apache 2.0): OpenInfinity's int8 build of
    /// FluidInference's conversion (fp16-safe RMSNorm, fixed-shape functions that stay on the Neural Engine).
    /// `tokenizer_config.json` comes from the MLX checkpoint (`mlx-community/embeddinggemma-2-bf16`, pinned below);
    /// `text/tokenizer.json` is byte-identical to that one's.
    static let coreML: ModelSpec = {
        let repo = "OpenInfinity/embeddinggemma-2-coreml-int8", rev = "4a99ef141d6866562f64fcd1db08657bb8e9b6ba"
        let t = "text/EmbeddingGemma2Text.mlmodelc", v = "vision/EmbeddingGemma2Vision.mlmodelc"
        let files: [(String, Int64, String)] = [
            ("LICENSE", 11357, "c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4"),
            ("config.json", 3110, "ff37d6627c6823228eddaa4b45edf7daf694b2b9d6b45d6f0147a68c5cf2ab55"),
            ("\(t)/analytics/coremldata.bin", 243, "cbca8ceddbfe6edab5888ec5341b48fb9ad3d08117f84c36fd81837fd8c8a9bd"),
            ("\(t)/coremldata.bin", 972, "b494840b269a9cb533d7249f6fb54194e9cdd3bd318be464f01ebda87ab72d16"),
            ("\(t)/model.mil", 7_619_255, "437fb306eb2bd5c4889126a21e65622cd0423a55d77737b8a4be55f189143723"),
            ("\(t)/weights/weight.bin", 138_959_936, "60b4533a5103ebc2aab25ebcb8c0b9911f0793f7209e8f3858a033f58377a8e5"),
            ("text/embeddings.int8", 134_217_728, "4b940b7da3ee169138c07d0a7383a6f3f67aaee04dad6f47d7b4cac88b74ec77"),
            ("text/embeddings.int8.scale.f16", 524_288, "e77843e932248346050e51b00a6b9af1bfbc18ed75e4adb82d41f08c29218d25"),
            ("text/tokenizer.json", 32_170_510, "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4"),
            ("\(v)/analytics/coremldata.bin", 243, "e72b415885cf750027a103728f64cb0a7c85a9d43fa081ae88dbe8f4f4a15a1b"),
            ("\(v)/coremldata.bin", 689, "7523f8bb196ec158fa62946e823e78447f09bc3370218d68af522c956ffa0463"),
            ("\(v)/model.mil", 2_127_230, "fc4aa6c9db192994c4552331d30c3b521a4c1dd3fc13c54edbccd378607d627d"),
            ("\(v)/weights/weight.bin", 152_429_760, "5d8ca6ff93f928c5d704e51773ae94313545803fc7691f4b4fd9602fbdcb885b"),
            ("vision/position_embeddings.f16", 3_145_728, "17de9480acc23638c0634a97ed89e51ed664433256d7d6f109587dcd91c79124"),
        ]
        return ModelSpec(
            variant: "embeddinggemma-2-coreml-int8", repo: repo, revision: rev,
            files: files.map { ModelFile(path: $0.0, size: $0.1, sha256: $0.2, repo: repo, revision: rev) } + [
                ModelFile(path: "text/tokenizer_config.json", size: 1599,
                          sha256: "17bd5d6e9364ca49a534e1502076593317c298d4a663623091ed45388f004874",
                          repo: "mlx-community/embeddinggemma-2-bf16", revision: "1a4ffddb7905d3f63486748deabe091a01fb6201",
                          remotePath: "tokenizer_config.json"),
            ])
    }()
}

enum AppPaths {
    static var support: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// Weights and the index can be rebuilt; keep them out of iCloud/iTunes backups.
    static func excludeFromBackup(_ url: URL) {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }
}

#if !PACKAGING
/// Use the App Store pack in distribution builds. Local development needs no App Store credentials.
enum ModelDownloader {
    static func ensure(_ spec: ModelSpec, progress: @escaping @Sendable (_ done: Int64, _ total: Int64) -> Void) async throws {
        if await spec.isComplete() { return }
        #if !DEBUG && !targetEnvironment(simulator)
        let manager = AssetPackManager.shared
        let manifest = try await manager.manifest
        guard let pack = manifest.assetPack(withID: spec.packID) else { throw DownloadError.unavailable }
        let updates = manager.statusUpdates(forAssetPackWithID: spec.packID)
        let observer = Task {
            for await update in updates {
                if case .downloading(_, let transfer) = update {
                    let fraction = max(0, min(1, transfer.fractionCompleted))
                    progress(Int64(Double(spec.totalBytes) * fraction), spec.totalBytes)
                }
            }
        }
        defer { observer.cancel() }
        try await manager.ensureLocalAvailability(of: pack)
        guard await spec.isComplete() else {
            try? await manager.remove(assetPackWithID: spec.packID)
            throw DownloadError.wrongSize("model pack")
        }
        #else
        // Developer builds can use the same pinned files without App Store Connect.
        let dir = spec.legacyDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppPaths.excludeFromBackup(dir.deletingLastPathComponent())
        var finished: Int64 = 0
        let total = spec.totalBytes
        for file in spec.files {
            let dest = dir.appendingPathComponent(file.path)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if ModelSpec.fileSize(dest) == file.size {
                finished += file.size
                progress(finished, total)
                continue
            }
            try? FileManager.default.removeItem(at: dest)
            let base = finished
            try await FileDownload(url: file.url, destination: dest) { written in
                progress(base + written, total)
            }.run()
            guard ModelSpec.fileSize(dest) == file.size else {
                try? FileManager.default.removeItem(at: dest)
                throw DownloadError.wrongSize(file.path)
            }
            if try sha256(dest) != file.sha256 {
                try? FileManager.default.removeItem(at: dest)
                throw DownloadError.wrongHash(file.path)
            }
            finished += file.size
            progress(finished, total)
        }
        #endif
    }

    // Verify before loading even if a previous process stopped between delivery and verification.
    static func verifiedDirectory(for spec: ModelSpec) async throws -> URL {
        guard let directory = await spec.localDirectory() else { throw DownloadError.unavailable }
        try await Task.detached(priority: .userInitiated) {
            for file in spec.files {
                let url = directory.appendingPathComponent(file.path)
                guard try sha256(url) == file.sha256 else {
                    if directory == spec.legacyDirectory {
                        try? FileManager.default.removeItem(at: url)
                    } else {
                        #if !DEBUG && !targetEnvironment(simulator)
                        try? await AssetPackManager.shared.remove(assetPackWithID: spec.packID)
                        #endif
                    }
                    throw DownloadError.wrongHash(file.path)
                }
            }
        }.value
        return directory
    }

    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    enum DownloadError: LocalizedError {
        case unavailable, http(Int), wrongSize(String), wrongHash(String)
        var errorDescription: String? {
            switch self {
            case .unavailable: "The search model is currently unavailable. Please try again later."
            case .http(let code): "Model download failed: HTTP \(code)."
            case .wrongSize(let name): "Model download incomplete: \(name) has the wrong size."
            case .wrongHash(let name): "Model download corrupt: \(name) has the wrong SHA-256."
            }
        }
    }
}

#if DEBUG || targetEnvironment(simulator)
/// One URLSession download task with byte progress; the finished file is moved to `destination`.
private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let url: URL
    let destination: URL
    let onBytes: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?
    private var lastReport = Date.distantPast

    init(url: URL, destination: URL, onBytes: @escaping @Sendable (Int64) -> Void) {
        self.url = url
        self.destination = destination
        self.onBytes = onBytes
    }

    func run() async throws {
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                continuation = c
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard Date().timeIntervalSince(lastReport) > 0.2 else { return }
        lastReport = Date()
        onBytes(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            moveError = ModelDownloader.DownloadError.http(http.statusCode)
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error ?? moveError {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
#endif
#endif
