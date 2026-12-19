import CoreGraphics
import CoreML
import EsojiCore
import Foundation
import Vision

/// Finds faces in photos on this iPhone (Apple Vision) and keeps a numeric fingerprint of each, never an image: the
/// Mac's FaceScan's rows (`faces`: box 0..1 top-left origin, a unit-length fingerprint as float16), for Remove a
/// Person. Read-only: nothing here changes Photos, and nothing leaves the phone.
///
/// The fingerprint is the bundled face-identity model's (FaceIdentity: FaceNet, from the face's five landmarks), so one
/// person's photos land together. Without the model (a build without FaceModel/) it is Vision's general image feature
/// print of the face crop, as the Mac keeps, which can't tell people apart well. Each face also gets Vision's capture
/// quality (sharp, frontal), so the avatar is a good face.
enum FaceScan {
    /// px in the 512 px thumbnail; smaller faces are background strangers (the Mac's rule).
    static let minSide: CGFloat = 40

    /// The identity model, loaded once from the app bundle (no download, no connection).
    static let identity = FaceIdentity.bundled()

    /// The fingerprint's tag (`meta.faces_model`): the model's ("facenet-160/512"), or Vision's revision and length,
    /// so another one never mixes in.
    nonisolated(unsafe) static var tag: String? = identity?.tag
    /// The last failure, as "domain code" (Settings; no image data).
    nonisolated(unsafe) static var lastError: String?

    /// nil when Vision or the model couldn't look (the photo isn't marked as checked, so it's looked at again next
    /// launch).
    static func faces(in img: CGImage) -> [Faces.Found]? {
        let req = VNDetectFaceRectanglesRequest()
        onCPUInSimulator(req)
        do { try VNImageRequestHandler(cgImage: img).perform([req]) } catch { note(error); return nil }
        let W = CGFloat(img.width), H = CGFloat(img.height)
        // Vision's order numbers the faces (idx), before the small ones are left out, as on the Mac.
        let kept = (req.results ?? []).enumerated().filter { $0.element.boundingBox.width * W >= minSide && $0.element.boundingBox.height * H >= minSide }
        guard !kept.isEmpty else { return [] }
        let marks = VNDetectFaceLandmarksRequest(), quality = VNDetectFaceCaptureQualityRequest()
        marks.inputFaceObservations = kept.map(\.element)
        quality.inputFaceObservations = kept.map(\.element)
        onCPUInSimulator(marks)
        onCPUInSimulator(quality)
        if identity != nil {
            do { try VNImageRequestHandler(cgImage: img).perform([marks]) } catch { note(error); return nil }
        }
        // The quality only picks the avatar: without it the largest face is.
        try? VNImageRequestHandler(cgImage: img).perform([quality])
        var out: [Faces.Found] = []
        for (k, f) in kept {
            let b = f.boundingBox
            let vec: [Float]
            if let identity {
                // Aligned by its landmarks, or by its box when Vision's landmarks don't look like a face.
                let lm = marks.results?.first(where: { $0.uuid == f.uuid }) ?? f
                guard let crop = FaceIdentity.aligned(img, points: FaceIdentity.points(lm, width: img.width, height: img.height, spec: identity.spec),
                                                      spec: identity.spec) else { continue }
                guard let v = identity.embed(crop) else { lastError = "FaceIdentity predict"; return nil }
                vec = v
            } else {
                guard let v = visionPrint(img, b) else { return nil }
                guard !v.isEmpty else { continue }
                vec = v
            }
            let q = quality.results?.first { $0.uuid == f.uuid }?.faceCaptureQuality
            out.append(Faces.Found(idx: k, x: Double(b.minX), y: Double(1 - b.maxY), w: Double(b.width), h: Double(b.height),
                                   vec: vec, quality: q.map(Double.init)))
        }
        return out
    }

    /// Vision's image feature print of the face crop (the Mac's fingerprint): nil when Vision failed, empty when it
    /// gave nothing for this face.
    private static func visionPrint(_ img: CGImage, _ b: CGRect) -> [Float]? {
        let W = CGFloat(img.width), H = CGFloat(img.height)
        let w = b.width * W, h = b.height * H
        let m: CGFloat = 0.25
        let r = CGRect(x: b.minX * W - w * m, y: (1 - b.maxY) * H - h * m, width: w * (1 + 2 * m), height: h * (1 + 2 * m))
            .intersection(CGRect(x: 0, y: 0, width: W, height: H))
        guard let crop = img.cropping(to: r) else { return [] }
        let fp = VNGenerateImageFeaturePrintRequest()
        // In the simulator the feature print fails on every device (and gives one constant vector on the CPU), so
        // there a photo with a face stays unchecked; a phone makes it.
        do { try VNImageRequestHandler(cgImage: crop).perform([fp]) } catch { note(error); return nil }
        guard let obs = fp.results?.first, obs.elementType == .float else { return [] }
        var v = [Float](repeating: 0, count: obs.elementCount)
        obs.data.withUnsafeBytes { raw in for i in 0..<obs.elementCount { v[i] = raw.load(fromByteOffset: i * 4, as: Float.self) } }
        if tag == nil { tag = "vision-featureprint-r\(fp.revision)/\(obs.elementCount)" }
        return Vectors.normalized(v)
    }

    /// The simulator has no Neural Engine, and Vision's face requests fail there on their default device (error 9):
    /// the CPU works. A phone keeps Vision's own choice.
    private static func onCPUInSimulator(_ req: VNRequest) {
        #if targetEnvironment(simulator)
        if let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { true } else { false } }) {
            for stage in ((try? req.supportedComputeStageDevices) ?? [:]).keys { req.setComputeDevice(cpu, for: stage) }
        }
        #endif
    }

    private static func note(_ error: Error) {
        let e = error as NSError
        lastError = "\(e.domain) \(e.code)"
    }
}
