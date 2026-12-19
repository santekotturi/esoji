@preconcurrency import CoreML
import Accelerate
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import os
import Tokenizers

/// EmbeddingGemma 2 through Core ML on the Neural Engine (int8 weights, fp16 activations): ModelSpec.coreML.
///
/// An image is resized exactly like the MLX model did it (mlx-swift-lm's port of HF `Gemma4ImageProcessor`:
/// sRGB tone curve, antialiased bicubic a = -0.5, rounded to 8 bits, 280 soft tokens), cut into 16 px patches, run
/// through `vision_280` (ViT + 3x3 pooling, a fixed shape so it stays on the Neural Engine), and the pooled tokens are
/// embedded as `<bos> <|image> tokens <image|> <eos>` by the text model's `embed_512` with mean pooling, as MLX and
/// sentence-transformers do. Queries: `task: search result | query: ` + text through `embed_32/64/512`.
final class CoreMLEmbedder: PhotoEmbedder, @unchecked Sendable {
    let kind = EmbedderKind.coreMLANE
    let dimension = 768
    static let imageTokens = 280
    var signature: String { kind.signature }

    static let hidden = 512
    static let patchSize = 16
    static let pooling = 3
    static let patchCount = imageTokens * pooling * pooling  // 2,520
    static let patchValues = patchSize * patchSize * 3  // 768
    static let queryLengths = [32, 64, 512]
    static let bosId: Int32 = 2, eosId: Int32 = 1, padId: Int32 = 0
    static let imageStartId: Int32 = 255_999, imageEndId: Int32 = 258_882
    /// √512 rounded to bf16, as the MLX model and the Mac's torch bf16 apply it.
    static let embedScale: Float = 22.625
    static let queryPrefix = "task: search result | query: "

    let computeUnits: MLComputeUnits
    private let vision: MLModel
    private let text: [Int: MLModel]
    private let tokenizer: any Tokenizers.Tokenizer
    private let table: Data  // int8 [262144, 512]
    private let scales: Data  // fp16 [262144]
    private let positions: Data  // fp16 [2, 1024, 768]
    private let timing = OSAllocatedUnfairLock(initialState: Timings())

    struct Timings: Sendable {
        var images = 0
        var prepSeconds = 0.0, visionSeconds = 0.0, textSeconds = 0.0
        var prepMs: Double? { images > 0 ? prepSeconds / Double(images) * 1000 : nil }
        var visionMs: Double? { images > 0 ? visionSeconds / Double(images) * 1000 : nil }
        var textMs: Double? { images > 0 ? textSeconds / Double(images) * 1000 : nil }
    }
    var timings: Timings { timing.withLock { $0 } }

    /// The first load on a phone compiles each function for the Neural Engine (minutes); Core ML caches the result.
    init(directory: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) async throws {
        self.computeUnits = computeUnits
        func function(_ path: String, _ name: String) async throws -> MLModel {
            let c = MLModelConfiguration()
            c.computeUnits = computeUnits
            c.functionName = name
            return try await MLModel.load(contentsOf: directory.appendingPathComponent(path), configuration: c)
        }
        vision = try await function(Self.visionPath, "vision_\(Self.imageTokens)")
        var text: [Int: MLModel] = [:]
        for length in Self.queryLengths { text[length] = try await function(Self.textPath, "embed_\(length)") }
        self.text = text
        tokenizer = try await AutoTokenizer.from(modelFolder: directory.appendingPathComponent("text"))
        table = try Data(contentsOf: directory.appendingPathComponent("text/embeddings.int8"), options: .alwaysMapped)
        scales = try Data(contentsOf: directory.appendingPathComponent("text/embeddings.int8.scale.f16"), options: .alwaysMapped)
        positions = try Data(contentsOf: directory.appendingPathComponent("vision/position_embeddings.f16"), options: .alwaysMapped)
        guard table.count == 262_144 * Self.hidden, scales.count == 262_144 * 2, positions.count == 2 * 1024 * 768 * 2 else {
            throw CoreMLEmbedderError.badAsset
        }
    }

    static let textPath = "text/EmbeddingGemma2Text.mlmodelc"
    static let visionPath = "vision/EmbeddingGemma2Vision.mlmodelc"

    // MARK: Embedding

    func embed(images: [CGImage]) async throws -> [[Float]] {
        var out: [[Float]] = []
        out.reserveCapacity(images.count)
        // CPU preparation of the next image overlaps the Neural Engine work on the current one.
        var next: Task<PreparedImage, Error>? = images.first.map { img in Task.detached { try Self.prepare(img) } }
        for i in images.indices {
            try Task.checkCancellation()
            guard let pending = next else { break }
            let t0 = Date()
            let prepared = try await pending.value
            let tPrep = Date()
            next = i + 1 < images.count ? Task.detached { [img = images[i + 1]] in try Self.prepare(img) } : nil
            let tokens = try await runVision(prepared)
            let tVision = Date()
            let vector = try await embedImageTokens(tokens, count: prepared.tokenCount)
            let tText = Date()
            timing.withLock {
                $0.images += 1
                $0.prepSeconds += prepared.seconds + tPrep.timeIntervalSince(t0)
                $0.visionSeconds += tVision.timeIntervalSince(tPrep)
                $0.textSeconds += tText.timeIntervalSince(tVision)
            }
            out.append(vector)
        }
        next?.cancel()
        return out
    }

    func embed(query: String) async throws -> [Float] {
        let inner = tokenizer.encode(text: Self.queryPrefix + query, addSpecialTokens: false).prefix(510).map(Int32.init)
        let ids = [Self.bosId] + inner + [Self.eosId]
        let length = Self.queryLengths.first { $0 >= ids.count } ?? 512
        return try await runText(length: length, count: ids.count) { dst in
            writeRows(ids + [Int32](repeating: Self.padId, count: length - ids.count), to: dst)
        }
    }

    private func runVision(_ p: PreparedImage) async throws -> MLMultiArray {
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "patches": MLFeatureValue(multiArray: p.patches),
            "positions": MLFeatureValue(multiArray: p.positionIndex),
            "position_embeddings": MLFeatureValue(multiArray: try positionEmbeddings(p)),
            "valid": MLFeatureValue(multiArray: p.valid),
            "pool": MLFeatureValue(multiArray: p.pool),
        ])
        let output = try await vision.prediction(from: input)
        guard let tokens = output.featureValue(for: "image_tokens")?.multiArrayValue else {
            throw CoreMLEmbedderError.missingOutput
        }
        return tokens
    }

    /// `table[0][x] + table[1][y]` per patch, zero for padding.
    private func positionEmbeddings(_ p: PreparedImage) throws -> MLMultiArray {
        let n = Self.patchCount
        let a = try MLMultiArray(shape: [1, NSNumber(value: n), 768], dataType: .float16)
        let dst = a.dataPointer.assumingMemoryBound(to: Float16.self)
        dst.update(repeating: 0, count: n * 768)
        positions.withUnsafeBytes { raw in
            let t = raw.bindMemory(to: Float16.self)
            for r in 0..<p.rows {
                for c in 0..<p.columns {
                    let base = (r * p.columns + c) * 768
                    let xRow = c * 768, yRow = (1024 + r) * 768
                    for j in 0..<768 { dst[base + j] = Float16(Float(t[xRow + j]) + Float(t[yRow + j])) }
                }
            }
        }
        return a
    }

    private func embedImageTokens(_ tokens: MLMultiArray, count: Int) async throws -> [Float] {
        let total = count + 4
        guard total <= 512 else { throw CoreMLEmbedderError.tooLong }
        let stride = tokens.strides[tokens.strides.count - 2].intValue
        let isHalf = tokens.dataType == .float16
        return try await runText(length: 512, count: total) { dst in
            writeRows([Self.bosId, Self.imageStartId], to: dst)
            let target = dst + 2 * Self.hidden
            for row in 0..<count {
                for col in 0..<Self.hidden {
                    let i = row * stride + col
                    target[row * Self.hidden + col] = isHalf
                        ? tokens.dataPointer.assumingMemoryBound(to: Float16.self)[i]
                        : Float16(tokens.dataPointer.assumingMemoryBound(to: Float.self)[i])
                }
            }
            writeRows([Self.imageEndId, Self.eosId] + [Int32](repeating: Self.padId, count: 512 - total),
                      to: dst + (2 + count) * Self.hidden)
        }
    }

    /// One `embed_<length>` call; `fill` writes `length` fp16 rows, the first `count` attended. Returns a unit vector.
    private func runText(length: Int, count: Int, fill: (UnsafeMutablePointer<Float16>) -> Void) async throws -> [Float] {
        guard let model = text[length] else { throw CoreMLEmbedderError.missingOutput }
        let embeds = try MLMultiArray(shape: [1, NSNumber(value: length), NSNumber(value: Self.hidden)], dataType: .float16)
        let mask = try MLMultiArray(shape: [1, NSNumber(value: length)], dataType: .float16)
        fill(embeds.dataPointer.assumingMemoryBound(to: Float16.self))
        let m = mask.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0..<length { m[i] = i < count ? 1 : 0 }
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "inputs_embeds": MLFeatureValue(multiArray: embeds), "attention_mask": MLFeatureValue(multiArray: mask),
        ])
        let output = try await model.prediction(from: input)
        guard let v = output.featureValue(for: "embedding")?.multiArrayValue, v.count == dimension else {
            throw CoreMLEmbedderError.missingOutput
        }
        var values = [Float](repeating: 0, count: dimension)
        if v.dataType == .float16 {
            let p = v.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0..<dimension { values[i] = Float(p[i]) }
        } else {
            let p = v.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<dimension { values[i] = p[i] }
        }
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
        guard norm.isFinite, norm > 0 else { throw CoreMLEmbedderError.invalidEmbedding }
        return values.map { $0 / norm }
    }

    /// Token rows: int8 × per-row scale × √512, as fp16.
    private func writeRows(_ ids: [Int32], to dst: UnsafeMutablePointer<Float16>) {
        table.withUnsafeBytes { tRaw in
            scales.withUnsafeBytes { sRaw in
                let t = tRaw.bindMemory(to: Int8.self), s = sRaw.bindMemory(to: Float16.self)
                for (pos, id) in ids.enumerated() {
                    let row = Int(id) * Self.hidden
                    let k = Float(s[Int(id)]) * Self.embedScale
                    let out = dst + pos * Self.hidden
                    for j in 0..<Self.hidden { out[j] = Float16(Float(t[row + j]) * k) }
                }
            }
        }
    }

    // MARK: Image preparation (port of mlx-swift-lm EmbeddingGemma2ImageProcessor)

    struct PreparedImage: @unchecked Sendable {
        let patches: MLMultiArray, positionIndex: MLMultiArray, valid: MLMultiArray, pool: MLMultiArray
        let columns: Int, rows: Int
        let seconds: Double
        var tokenCount: Int { rows * columns / (CoreMLEmbedder.pooling * CoreMLEmbedder.pooling) }
    }

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// HF `get_aspect_ratio_preserving_size`: sides multiples of 48 px, at most 9 × 280 patches.
    static func targetSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let side = patchSize * pooling
        let factor = (Double(patchCount * patchSize * patchSize) / Double(max(width * height, 1))).squareRoot()
        var th = Int((factor * Double(height) / Double(side)).rounded(.down))
        var tw = Int((factor * Double(width) / Double(side)).rounded(.down))
        if th == 0 {
            th = 1
            tw = max(min(width / max(height, 1), imageTokens), 1)
        } else if tw == 0 {
            tw = 1
            th = max(min(height / max(width, 1), imageTokens), 1)
        }
        return (tw * side, th * side)
    }

    static func prepare(_ image: CGImage) throws -> PreparedImage {
        let t0 = Date()
        let srgb = CIFilter.linearToSRGBToneCurve()
        srgb.inputImage = CIImage(cgImage: image)
        guard let ci = srgb.outputImage, !ci.extent.isEmpty, !ci.extent.isInfinite else { throw CoreMLEmbedderError.badImage }
        let bounds = ci.extent
        let inW = Int(bounds.width.rounded()), inH = Int(bounds.height.rounded())
        var half = [Float16](repeating: 0, count: inW * inH * 4)
        half.withUnsafeMutableBytes { buf in
            ciContext.render(ci, toBitmap: buf.baseAddress!, rowBytes: inW * 8, bounds: bounds, format: .RGBAh, colorSpace: nil)
        }
        ciContext.clearCaches()
        let (outW, outH) = targetSize(width: inW, height: inH)
        // Planar float32 per channel, then a separable resize as two matrix products, rounded to 8 bits.
        var planes = [[Float]](repeating: [], count: 3)
        for ch in 0..<3 {
            var plane = [Float](repeating: 0, count: inW * inH)
            for i in 0..<(inW * inH) { plane[i] = Float(half[i * 4 + ch]) }
            planes[ch] = plane
        }
        let resized: [[Float]]
        if outW == inW && outH == inH {
            resized = planes
        } else {
            let rowsW = bicubicWeights(input: inH, output: outH)  // [outH, inH]
            let colsW = bicubicWeights(input: inW, output: outW)  // [outW, inW]
            var colsT = [Float](repeating: 0, count: inW * outW)  // [inW, outW]
            for o in 0..<outW { for i in 0..<inW { colsT[i * outW + o] = colsW[o * inW + i] } }
            resized = planes.map { plane in
                var tmp = [Float](repeating: 0, count: outH * inW)
                vDSP_mmul(rowsW, 1, plane, 1, &tmp, 1, vDSP_Length(outH), vDSP_Length(inW), vDSP_Length(inH))
                var out = [Float](repeating: 0, count: outH * outW)
                vDSP_mmul(tmp, 1, colsT, 1, &out, 1, vDSP_Length(outH), vDSP_Length(outW), vDSP_Length(inW))
                return out.map { (min(max($0 * 255, 0), 255)).rounded(.toNearestOrEven) / 255 }
            }
        }
        let columns = outW / patchSize, rows = outH / patchSize
        let n = patchCount
        guard rows * columns <= n, rows <= 1024, columns <= 1024 else { throw CoreMLEmbedderError.badImage }
        let patches = try MLMultiArray(shape: [1, NSNumber(value: n), NSNumber(value: patchValues)], dataType: .float16)
        let positionIndex = try MLMultiArray(shape: [1, NSNumber(value: n), 2], dataType: .float16)
        let valid = try MLMultiArray(shape: [1, NSNumber(value: n)], dataType: .float16)
        let pool = try MLMultiArray(shape: [NSNumber(value: imageTokens), NSNumber(value: n)], dataType: .float16)
        let pp = patches.dataPointer.assumingMemoryBound(to: Float16.self)
        let pi = positionIndex.dataPointer.assumingMemoryBound(to: Float16.self)
        let pv = valid.dataPointer.assumingMemoryBound(to: Float16.self)
        let pl = pool.dataPointer.assumingMemoryBound(to: Float16.self)
        pp.update(repeating: 0, count: n * patchValues)
        pi.update(repeating: -1, count: n * 2)
        pv.update(repeating: 0, count: n)
        pl.update(repeating: 0, count: imageTokens * n)
        for r in 0..<rows {
            for c in 0..<columns {
                let k = r * columns + c
                let base = k * patchValues
                for y in 0..<patchSize {
                    let src = (r * patchSize + y) * outW + c * patchSize
                    for x in 0..<patchSize {
                        let o = base + (y * patchSize + x) * 3
                        pp[o] = Float16(resized[0][src + x])
                        pp[o + 1] = Float16(resized[1][src + x])
                        pp[o + 2] = Float16(resized[2][src + x])
                    }
                }
                pi[k * 2] = Float16(c)
                pi[k * 2 + 1] = Float16(r)
                pv[k] = 1
                // 3x3 average pooling, groups numbered row-major over the pooled grid.
                let group = (c / pooling) + (columns / pooling) * (r / pooling)
                pl[group * n + k] = Float16(1.0 / 9.0)
            }
        }
        return PreparedImage(patches: patches, positionIndex: positionIndex, valid: valid, pool: pool,
                             columns: columns, rows: rows, seconds: Date().timeIntervalSince(t0))
    }

    /// `[output, input]` weights of the antialiased bicubic filter (a = -0.5) of Pillow/torchvision, as mlx-swift-lm.
    static func bicubicWeights(input: Int, output: Int) -> [Float] {
        let scale = Double(input) / Double(output)
        let filterScale = max(scale, 1)
        let support = 2 * filterScale
        var weights = [Float](repeating: 0, count: output * input)
        for row in 0..<output {
            let center = (Double(row) + 0.5) * scale
            let first = max(Int(center - support + 0.5), 0)
            let last = min(Int(center + support + 0.5), input)
            guard first < last else { continue }
            let taps = (first..<last).map { cubic((Double($0) - center + 0.5) / filterScale) }
            let total = taps.reduce(0, +)
            guard total != 0 else { continue }
            for (offset, tap) in taps.enumerated() { weights[row * input + first + offset] = Float(tap / total) }
        }
        return weights
    }

    private static func cubic(_ x: Double) -> Double {
        let a = -0.5
        let x = abs(x)
        if x < 1 { return ((a + 2) * x - (a + 3)) * x * x + 1 }
        if x < 2 { return (((x - 5) * x + 8) * x - 4) * a }
        return 0
    }

    // MARK: Placement

    /// Ops per preferred compute device (`ane`, `gpu`, `cpu`) for the functions the app runs, from MLComputePlan on
    /// this device. Weight-dequantization ops (`constexpr_*`) have no device and are left out.
    static func placement(directory: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) async -> [String: [String: Int]] {
        var report: [String: [String: Int]] = [:]
        let functions = [(visionPath, "vision_\(imageTokens)")] + queryLengths.map { (textPath, "embed_\($0)") }
        for (path, name) in functions {
            let c = MLModelConfiguration()
            c.computeUnits = computeUnits
            c.functionName = name
            guard let plan = try? await MLComputePlan.load(contentsOf: directory.appendingPathComponent(path), configuration: c),
                  case .program(let program) = plan.modelStructure, let f = program.functions[name] else {
                report[name] = ["error": 1]
                continue
            }
            var counts: [String: Int] = [:]
            func walk(_ block: MLModelStructure.Program.Block) {
                for op in block.operations {
                    op.blocks.forEach(walk)
                    if op.operatorName == "const" || op.operatorName.hasPrefix("constexpr") { continue }
                    guard let usage = plan.deviceUsage(for: op) else { continue }
                    switch usage.preferred {
                    case .neuralEngine: counts["ane", default: 0] += 1
                    case .gpu: counts["gpu", default: 0] += 1
                    case .cpu: counts["cpu", default: 0] += 1
                    @unknown default: counts["other", default: 0] += 1
                    }
                }
            }
            walk(f.block)
            report[name] = counts
        }
        return report
    }
}

enum CoreMLEmbedderError: LocalizedError {
    case badAsset, badImage, missingOutput, tooLong, invalidEmbedding
    var errorDescription: String? {
        switch self {
        case .badAsset: "Core ML model files are malformed."
        case .badImage: "Image could not be prepared for the Core ML model."
        case .missingOutput: "Core ML model returned no output."
        case .tooLong: "Too many image tokens for the text model."
        case .invalidEmbedding: "Core ML model returned an invalid embedding."
        }
    }
}
