import Foundation
import Photos
import Vision

/// Runs the layer-2 Apple Vision requests on sample thumbnails and times them, to size the overnight index.
struct VisionProbe {
    let report: Report

    func run(on samples: [(PHAsset, CGImage)], libraryCount: Int) async {
        report.h2("Apple Vision on this Mac (layer 2)")
        guard !samples.isEmpty else {
            report.line("No thumbnails to test.")
            report.verify("Apple Vision labels as the fallback for scene labels", .blocked, "no thumbnails")
            return
        }

        let classify = ClassifyImageRequest()
        let aesthetics = CalculateImageAestheticsScoresRequest()
        let animals = RecognizeAnimalsRequest()
        let faces = DetectFaceRectanglesRequest()
        let pose = DetectHumanBodyPoseRequest()
        let print = GenerateImageFeaturePrintRequest()

        var times: [String: Double] = [:]
        var failures: [String: Int] = [:]
        var labelCounts: [String: Int] = [:]
        var dogs = 0, cats = 0, withFaces = 0, withPose = 0, utility = 0
        var scores: [Float] = []
        var featureDims = 0

        func timed<T>(_ name: String, _ body: () async throws -> T) async -> T? {
            let t0 = Date()
            do {
                let r = try await body()
                times[name, default: 0] += Date().timeIntervalSince(t0)
                return r
            } catch {
                failures[name, default: 0] += 1
                return nil
            }
        }

        for (_, img) in samples {
            if let labels = await timed("Scene labels", { try await classify.perform(on: img) }) {
                for l in labels where l.confidence > 0.3 { labelCounts[l.identifier, default: 0] += 1 }
            }
            if let a = await timed("Aesthetics score", { try await aesthetics.perform(on: img) }) {
                scores.append(a.overallScore)
                if a.isUtility { utility += 1 }
            }
            if let an = await timed("Animals", { try await animals.perform(on: img) }) {
                let ids = an.flatMap { $0.labels.map(\.identifier) }
                if ids.contains("Dog") { dogs += 1 }
                if ids.contains("Cat") { cats += 1 }
            }
            if let f = await timed("Faces", { try await faces.perform(on: img) }), !f.isEmpty { withFaces += 1 }
            if let p = await timed("Body pose", { try await pose.perform(on: img) }), !p.isEmpty { withPose += 1 }
            if let fp = await timed("Similarity fingerprint", { try await print.perform(on: img) }) { featureDims = fp.elementCount }
        }

        let n = Double(samples.count)
        let perAsset = times.values.reduce(0, +) / n
        report.table(["Request", "Per photo", "Failures"], times.keys.sorted().map { [$0, fmt(times[$0]! / n), "\(failures[$0] ?? 0)"] })
        report.line("")
        report.bullet("All six together: \(fmt(perAsset)) per photo, one at a time. For \(libraryCount) assets that is about \(fmt(perAsset * Double(libraryCount))) on one core, before videos (a few frames each) and embeddings.")
        report.bullet("In the sample: \(dogs) with a dog, \(cats) with a cat, \(withFaces) with faces, \(withPose) with a body pose, \(utility) marked as utility (receipts, screenshots, documents).")
        if !scores.isEmpty {
            let s = scores.sorted()
            report.bullet(String(format: "Aesthetics score: min %.2f, median %.2f, max %.2f (scale −1 to 1).", s.first!, s[s.count / 2], s.last!))
        }
        report.bullet("Similarity fingerprint length: \(featureDims).")
        let top = labelCounts.sorted { $0.value > $1.value }.prefix(25).map { "\($0.key) (\($0.value))" }
        report.line("")
        report.line("Most common scene labels in the sample: " + top.joined(separator: ", "))

        let labelsOK = (failures["Scene labels"] ?? 0) == 0 && !labelCounts.isEmpty
        report.verify("Apple Vision labels as the fallback for scene labels", labelsOK ? .yes : .no, "\(labelCounts.count) distinct labels over \(samples.count) photos")
        report.verify("Apple aesthetics score available on-device", scores.count == samples.count ? .yes : .partial, "\(scores.count)/\(samples.count) scored")
    }
}
