import CoreGraphics
import Foundation
import Photos
import Vision

/// Finds faces in photos on this Mac (Apple Vision) and keeps a numeric fingerprint of each, never an image.
/// Used by Remove a Person: tick a few photos of someone and esoji ranks every face by how closely it matches.
/// Tested Oct 31 on 380 photos tagged as the owner: from 5 examples, 86% of the top 25 matches were the owner
/// (chance 45%). The fingerprint is Vision's general image feature print of the face crop, not an identity model,
/// so it ranks well but can't decide "same person" alone: you review every match before anything changes.
enum FaceScan {
    static let minSide: CGFloat = 40     // px in the 512 px thumbnail; smaller faces are background strangers

    struct Face { let idx: Int; let box: CGRect; let vec: [Float] }

    static func faces(in img: CGImage) -> [Face] {
        let req = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: img).perform([req])
        let W = CGFloat(img.width), H = CGFloat(img.height)
        var out: [Face] = []
        for (k, f) in (req.results ?? []).enumerated() {
            let b = f.boundingBox
            let w = b.width * W, h = b.height * H
            guard w >= minSide, h >= minSide else { continue }
            let m: CGFloat = 0.25
            let r = CGRect(x: b.minX * W - w * m, y: (1 - b.maxY) * H - h * m, width: w * (1 + 2 * m), height: h * (1 + 2 * m))
                .intersection(CGRect(x: 0, y: 0, width: W, height: H))
            guard let crop = img.cropping(to: r) else { continue }
            let fp = VNGenerateImageFeaturePrintRequest()
            try? VNImageRequestHandler(cgImage: crop).perform([fp])
            guard let obs = fp.results?.first as? VNFeaturePrintObservation, obs.elementType == .float else { continue }
            var v = [Float](repeating: 0, count: obs.elementCount)
            obs.data.withUnsafeBytes { raw in for i in 0..<obs.elementCount { v[i] = raw.load(fromByteOffset: i * 4, as: Float.self) } }
            let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
            if n > 0 { v = v.map { $0 / n } }
            out.append(Face(idx: k, box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), vec: v))
        }
        return out
    }

    static func float16Data(_ v: [Float]) -> Data {
        var h = v.map { Float16($0) }
        return Data(bytes: &h, count: h.count * MemoryLayout<Float16>.size)
    }
}
