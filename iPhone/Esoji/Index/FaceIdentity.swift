import CoreGraphics
import CoreML
import EsojiCore
import Foundation
import Vision

/// The face-identity fingerprint: each face Vision finds is aligned from its landmarks (eyes, nose tip, mouth corners:
/// a similarity transform onto the model's canonical crop, Core's `Faces.similarity`) and run through a face
/// recognition model bundled with the app (FaceModel/, Core ML, on the Neural Engine or the CPU). Unlike Vision's
/// general image feature print, two photos of one person land close together whatever the hat, glasses or angle.
/// Numbers only: the crop lives for one prediction and is never kept. No network: the model is in the app bundle.
///
/// Shared, unchanged, with the Mac benchmark (scripts/face-bench), so what is measured there is what the phone runs.
final class FaceIdentity: @unchecked Sendable {
    /// The model's canonical crop: its side in px and where the five points go in it.
    struct Spec: Sendable {
        var name: String
        var side: Int
        var template: [CGPoint]
    }

    /// FaceNet (facenet-pytorch's VGGFace2 Inception-ResNet-v1, MIT): a 160 × 160 crop, 512 numbers. It was trained on
    /// face boxes with a margin, not on a landmark template, so the template is where Vision's five points fall, on
    /// average, in such a crop (FACE_TEMPLATE in scripts/face-bench); aligning to it also levels a tilted head.
    static let facenet = Spec(name: "facenet", side: 160, template: [
        // Vision's box, square, 10% wider on each side (the best of 0 to 30% on LFW: docs/iphone-app.md)
        CGPoint(x: 55.41, y: 49.70), CGPoint(x: 105.41, y: 49.06), CGPoint(x: 81.51, y: 80.48),
        CGPoint(x: 59.52, y: 104.98), CGPoint(x: 103.02, y: 104.37),
    ])

    let spec: Spec
    private let model: MLModel
    private let input: String
    private let output: String
    private let constraint: MLImageConstraint
    /// "facenet-160/512": the faces table's tag (`meta.faces_model`), so another model's numbers never mix in.
    let tag: String

    init(url: URL, spec: Spec = FaceIdentity.facenet, computeUnits: MLComputeUnits = .all) throws {
        let c = MLModelConfiguration()
        c.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: c)
        self.spec = spec
        let d = model.modelDescription
        guard let (name, desc) = d.inputDescriptionsByName.first(where: { $0.value.type == .image }),
              let ic = desc.imageConstraint,
              let out = d.outputDescriptionsByName.first(where: { $0.value.type == .multiArray }) else {
            throw NSError(domain: "FaceIdentity", code: 1)
        }
        input = name
        constraint = ic
        output = out.key
        let n = out.value.multiArrayConstraint?.shape.last?.intValue ?? 0
        tag = "\(spec.name)-\(spec.side)/\(n)"
    }

    /// The bundled model (FaceModel/FaceNet.mlpackage, compiled into the app as FaceNet.mlmodelc), or nil when it's
    /// missing.
    static func bundled() -> FaceIdentity? {
        guard let url = Bundle.main.url(forResource: "FaceNet", withExtension: "mlmodelc") else { return nil }
        #if targetEnvironment(simulator)
        let units = MLComputeUnits.cpuOnly          // the simulator has no Neural Engine or Metal model runtime
        #else
        let units = MLComputeUnits.all
        #endif
        return try? FaceIdentity(url: url, computeUnits: units)
    }

    // MARK: Landmarks and alignment

    /// The five points, in image px (top-left origin), ordered as the template: the eye on the image's left, the other
    /// eye, the nose tip, the mouth corner on the left, the other. nil without the landmarks they come from.
    static func fivePoints(_ face: VNFaceObservation, width: Int, height: Int) -> [CGPoint]? {
        guard let lm = face.landmarks else { return nil }
        let size = CGSize(width: width, height: height)
        func pts(_ r: VNFaceLandmarkRegion2D?) -> [CGPoint]? {
            guard let r, r.pointCount > 0 else { return nil }
            return r.pointsInImage(imageSize: size).map { CGPoint(x: $0.x, y: CGFloat(height) - $0.y) }
        }
        func centre(_ p: [CGPoint]) -> CGPoint {
            CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        // Pupils when Vision has them, else the middle of the eye's outline.
        guard let e1 = pts(lm.leftPupil).map(centre) ?? pts(lm.leftEye).map(centre),
              let e2 = pts(lm.rightPupil).map(centre) ?? pts(lm.rightEye).map(centre),
              let crest = pts(lm.noseCrest), let lips = pts(lm.outerLips), lips.count >= 2 else { return nil }
        // The crest runs from between the eyes to the tip: its point farthest from the eyes' midpoint is the tip.
        let mid = CGPoint(x: (e1.x + e2.x) / 2, y: (e1.y + e2.y) / 2)
        let tip = crest.max { hypot($0.x - mid.x, $0.y - mid.y) < hypot($1.x - mid.x, $1.y - mid.y) }!
        // The mouth corners: the lips' outline points farthest apart along the eyes' line (a tilted head too).
        let ax = CGPoint(x: e2.x - e1.x, y: e2.y - e1.y)
        let along = lips.map { $0.x * ax.x + $0.y * ax.y }
        let m1 = lips[along.firstIndex(of: along.min()!)!], m2 = lips[along.firstIndex(of: along.max()!)!]
        let eyes = e1.x <= e2.x ? [e1, e2] : [e2, e1]
        let mouth = m1.x <= m2.x ? [m1, m2] : [m2, m1]
        return [eyes[0], eyes[1], tip, mouth[0], mouth[1]]
    }

    /// Where the five points sit for a face box (image px, top-left), on average: the template's place in the box's
    /// square, widened as the template was measured. Aligning to these is the plain box crop FaceNet was trained on,
    /// for a face whose landmarks Vision got wrong.
    static func boxPoints(_ box: CGRect, spec: Spec, margin: CGFloat = 0.1) -> [CGPoint] {
        let side = max(box.width, box.height) * (1 + 2 * margin)
        let x0 = box.midX - side / 2, y0 = box.midY - side / 2, k = side / CGFloat(spec.side)
        return spec.template.map { CGPoint(x: x0 + $0.x * k, y: y0 + $0.y * k) }
    }

    /// The five points if they look like a face in its box (eyes apart by a quarter of its width or more, nose and
    /// mouth below them), else nil. The simulator's Vision returns them bunched together, and a phone can for a face
    /// mostly covered.
    static func plausible(_ p: [CGPoint], box: CGRect) -> [CGPoint]? {
        guard p.count == 5 else { return nil }
        let eyes = hypot(p[1].x - p[0].x, p[1].y - p[0].y)
        let eyeY = (p[0].y + p[1].y) / 2, mouthY = (p[3].y + p[4].y) / 2
        guard eyes >= box.width * 0.25, p[2].y > eyeY, mouthY > p[2].y, box.insetBy(dx: -box.width * 0.2, dy: -box.height * 0.2).contains(p[2]) else { return nil }
        return p
    }

    /// The points to align a face by: its landmarks when plausible, else its box's.
    static func points(_ face: VNFaceObservation, width: Int, height: Int, spec: Spec) -> [CGPoint] {
        let b = face.boundingBox
        let box = CGRect(x: b.minX * CGFloat(width), y: (1 - b.maxY) * CGFloat(height), width: b.width * CGFloat(width), height: b.height * CGFloat(height))
        return fivePoints(face, width: width, height: height).flatMap { plausible($0, box: box) } ?? boxPoints(box, spec: spec)
    }

    /// The face drawn into the model's square crop by the similarity transform that puts `points` on the template.
    static func aligned(_ img: CGImage, points: [CGPoint], spec: Spec) -> CGImage? {
        guard let m = Faces.similarity(from: points.map { [Double($0.x), Double($0.y)] },
                                       to: spec.template.map { [Double($0.x), Double($0.y)] }) else { return nil }
        let s = spec.side
        guard let ctx = CGContext(data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
        // CGContext is y-up: flip to the crop's top-left px, apply the transform (image px → crop px, both
        // top-left), then flip the image (drawn y-up in its own px).
        ctx.translateBy(x: 0, y: CGFloat(s))
        ctx.scaleBy(x: 1, y: -1)
        ctx.concatenate(CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5]))
        ctx.translateBy(x: 0, y: CGFloat(img.height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return ctx.makeImage()
    }

    // MARK: The fingerprint

    /// The unit-length identity vector of an aligned crop, or nil when the model couldn't run.
    func embed(_ crop: CGImage) -> [Float]? {
        guard let fv = try? MLFeatureValue(cgImage: crop, constraint: constraint, options: nil),
              let p = try? MLDictionaryFeatureProvider(dictionary: [input: fv]),
              let out = try? model.prediction(from: p).featureValue(for: output)?.multiArrayValue else { return nil }
        var v = [Float](repeating: 0, count: out.count)
        for i in 0..<out.count { v[i] = out[i].floatValue }
        return Vectors.normalized(v)
    }

    /// A face's fingerprint from the whole picture: landmarks (or its box) → aligned crop → model. nil when a step
    /// failed.
    func fingerprint(_ img: CGImage, face: VNFaceObservation) -> [Float]? {
        guard let crop = Self.aligned(img, points: Self.points(face, width: img.width, height: img.height, spec: spec), spec: spec) else { return nil }
        return embed(crop)
    }
}
