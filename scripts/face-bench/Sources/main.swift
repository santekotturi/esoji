import CoreGraphics
import CoreML
import EsojiCore
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// face-bench: Remove a Person's grouping measured on public, identity-labelled faces (docs/iphone-app.md, Remove a Person).
//
//   face-bench extract <list.tsv> <out dir> [model.mlpackage]   faces, Vision prints and identity vectors
//   face-bench eval <out dir> vision|ident [threshold sweeps]   groups and how right they are
//   face-bench crops <list.tsv> <out dir> <model> <n>           the first n aligned crops as PNGs, to look at
//
// list.tsv: image path, identity, variation ("clean", "glasses", "hat", "small"). Nothing here reads a Photos library.

let args = CommandLine.arguments
func die(_ s: String) -> Never { FileHandle.standardError.write((s + "\n").data(using: .utf8)!); exit(1) }
guard args.count >= 3 else { die("usage: face-bench extract|eval|crops …") }

// MARK: Images and variations

func load(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func context(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
}

func landmarksOf(_ img: CGImage) -> [VNFaceObservation] {
    let r = VNDetectFaceLandmarksRequest()
    try? VNImageRequestHandler(cgImage: img).perform([r])
    return r.results ?? []
}

/// The variations a phone library has that LFW mostly doesn't: dark glasses over both eyes, a hat over the forehead,
/// a small face (the picture at 45%). Drawn from Vision's own landmarks on the original.
func vary(_ img: CGImage, _ how: String, seed: Int) -> CGImage {
    let W = img.width, H = img.height
    switch how {
    case "small":
        let w = Int(Double(W) * 0.45), h = Int(Double(H) * 0.45)
        let c = context(w, h)
        c.interpolationQuality = .high
        c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()!
    case "glasses", "hat":
        let faces = landmarksOf(img)
        // the face nearest the centre (LFW's labelled one)
        guard let f = faces.min(by: { hypot($0.boundingBox.midX - 0.5, $0.boundingBox.midY - 0.5) < hypot($1.boundingBox.midX - 0.5, $1.boundingBox.midY - 0.5) }) else { return img }
        let c = context(W, H)
        c.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        let b = f.boundingBox    // y-up, 0..1: CGContext's own orientation
        let bx = b.minX * Double(W), by = b.minY * Double(H), bw = b.width * Double(W), bh = b.height * Double(H)
        if how == "glasses", let lm = f.landmarks, let l = lm.leftEye, let r = lm.rightEye {
            c.setFillColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1)
            var centres: [CGPoint] = []
            for e in [l, r] {
                let p = e.pointsInImage(imageSize: CGSize(width: W, height: H))
                let xs = p.map(\.x), ys = p.map(\.y)
                let cx = (xs.min()! + xs.max()!) / 2, cy = (ys.min()! + ys.max()!) / 2
                let w = max(xs.max()! - xs.min()!, bw * 0.16) * 1.9, h = max(ys.max()! - ys.min()!, bh * 0.06) * 3.2
                c.fillEllipse(in: CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h))
                centres.append(CGPoint(x: cx, y: cy))
            }
            c.setStrokeColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1)
            c.setLineWidth(max(2, bw * 0.03))
            c.move(to: centres[0]); c.addLine(to: centres[1]); c.strokePath()
        } else if how == "hat" {
            let hues: [(CGFloat, CGFloat, CGFloat)] = [(0.75, 0.1, 0.1), (0.1, 0.2, 0.6), (0.9, 0.85, 0.75), (0.15, 0.15, 0.15), (0.2, 0.5, 0.25)]
            let (r, g, bl) = hues[seed % hues.count]
            c.setFillColor(red: r, green: g, blue: bl, alpha: 1)
            // crown above the face, brim across the forehead
            let brim = by + bh * 0.80
            c.fill(CGRect(x: bx - bw * 0.15, y: brim, width: bw * 1.3, height: Double(H) - brim))
            c.fill(CGRect(x: bx - bw * 0.35, y: brim - bh * 0.04, width: bw * 1.7, height: bh * 0.08))
        }
        return c.makeImage()!
    default:
        return img
    }
}

/// A list row's picture: one LFW photo with its variation, or for "pair" two (each mirrored, so no face is the
/// same numbers as its single photo) side by side, as a couple's photo.
func picture(_ e: (path: String, who: String, how: String), seed: Int) -> CGImage? {
    guard e.how == "pair" else { return load(e.path).map { vary($0, e.how, seed: seed) } }
    let p = e.path.split(separator: "|").map(String.init)
    guard p.count == 2, let a = load(p[0]), let b = load(p[1]) else { return nil }
    let c = context(a.width + b.width, max(a.height, b.height))
    for (img, x) in [(a, 0), (b, a.width)] {
        c.saveGState()
        c.translateBy(x: CGFloat(x + img.width), y: 0); c.scaleBy(x: -1, y: 1)
        c.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        c.restoreGState()
    }
    return c.makeImage()
}

// MARK: The phone's scan, on one picture

struct Face {
    var x, y, w, h: Double
    var quality: Double
    var vision: [Float]?
    var ident: [Float]?
}

let minSide: CGFloat = 40      // FaceScan.minSide

func scan(_ img: CGImage, identity: FaceIdentity?, wantVision: Bool) -> [Face] {
    let rect = VNDetectFaceRectanglesRequest()
    do { try VNImageRequestHandler(cgImage: img).perform([rect]) } catch { return [] }
    let W = CGFloat(img.width), H = CGFloat(img.height)
    let kept = (rect.results ?? []).filter { $0.boundingBox.width * W >= minSide && $0.boundingBox.height * H >= minSide }
    guard !kept.isEmpty else { return [] }
    let lm = VNDetectFaceLandmarksRequest(), q = VNDetectFaceCaptureQualityRequest()
    lm.inputFaceObservations = kept
    q.inputFaceObservations = kept
    try? VNImageRequestHandler(cgImage: img).perform([lm, q])
    var out: [Face] = []
    for (k, f) in kept.enumerated() {
        let b = f.boundingBox
        var face = Face(x: b.minX, y: 1 - b.maxY, w: b.width, h: b.height,
                        quality: Double(q.results?.first { $0.uuid == f.uuid }?.faceCaptureQuality ?? -1))
        if wantVision {
            let w = b.width * W, h = b.height * H, m: CGFloat = 0.25
            let r = CGRect(x: b.minX * W - w * m, y: (1 - b.maxY) * H - h * m, width: w * (1 + 2 * m), height: h * (1 + 2 * m))
                .intersection(CGRect(x: 0, y: 0, width: W, height: H))
            if let crop = img.cropping(to: r) {
                let fp = VNGenerateImageFeaturePrintRequest()
                if (try? VNImageRequestHandler(cgImage: crop).perform([fp])) != nil, let o = fp.results?.first, o.elementType == .float {
                    var v = [Float](repeating: 0, count: o.elementCount)
                    o.data.withUnsafeBytes { raw in for i in 0..<o.elementCount { v[i] = raw.load(fromByteOffset: i * 4, as: Float.self) } }
                    face.vision = Vectors.normalized(v)
                }
            }
        }
        if let identity, let obs = lm.results?.first(where: { $0.uuid == f.uuid }) ?? (k < (lm.results?.count ?? 0) ? lm.results?[k] : nil) {
            if ProcessInfo.processInfo.environment["FACE_BOXONLY"] != nil {
                // the plain box crop, to measure what aligning by the landmarks adds
                let bb = obs.boundingBox
                let box = CGRect(x: bb.minX * W, y: (1 - bb.maxY) * H, width: bb.width * W, height: bb.height * H)
                face.ident = FaceIdentity.aligned(img, points: FaceIdentity.boxPoints(box, spec: identity.spec), spec: identity.spec).flatMap(identity.embed)
            } else {
                face.ident = identity.fingerprint(img, face: obs)
            }
        }
        out.append(face)
    }
    return out
}

func readList(_ path: String) -> [(path: String, who: String, how: String)] {
    (try! String(contentsOfFile: path, encoding: .utf8)).split(separator: "\n").compactMap { l in
        let p = l.split(separator: "\t").map(String.init)
        return p.count >= 3 ? (p[0], p[1], p[2]) : nil
    }
}

// MARK: extract

func extract() {
    let list = readList(args[2])
    let out = URL(fileURLWithPath: args[3])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let identity = args.count > 4 ? (try? FaceIdentity(url: try MLModel.compileModel(at: URL(fileURLWithPath: args[4])), spec: benchSpec(), computeUnits: ProcessInfo.processInfo.environment["FACE_CPU"] != nil ? .cpuOnly : .all)) : nil
    if args.count > 4, identity == nil { die("couldn't load the model") }
    let wantVision = ProcessInfo.processInfo.environment["NO_VISION"] == nil
    var results = [[Face]?](repeating: nil, count: list.count)
    var ms = [Double](repeating: 0, count: list.count)
    let lock = NSLock()
    let t0 = Date()
    // SERIAL=1: one photo at a time, as the phone's scan, for its ms per photo
    let serial = ProcessInfo.processInfo.environment["SERIAL"] != nil
    func each(_ n: Int, _ body: (Int) -> Void) { if serial { for i in 0..<n { body(i) } } else { DispatchQueue.concurrentPerform(iterations: n, execute: body) } }
    each(list.count) { i in
        autoreleasepool {
            guard let img = picture(list[i], seed: i) else { return }
            let t = Date()
            let f = scan(img, identity: identity, wantVision: wantVision)
            lock.lock(); results[i] = f; ms[i] = Date().timeIntervalSince(t) * 1000; lock.unlock()
            if i % 1000 == 0 { print("…", i) }
        }
    }
    var meta = "photo\twho\thow\tidx\tx\ty\tw\th\tquality\tcentral\n"
    var vision = Data(), ident = Data()
    var vdim = 0, idim = 0, faces = 0
    for (i, fs) in results.enumerated() {
        guard let fs else { continue }
        // LFW labels the face in the middle; anyone else in the picture is a stranger of their own
        // (a couple's photo: the face nearest the middle of each half)
        func nearest(_ cx: Double) -> Int? {
            fs.indices.min { hypot(fs[$0].x + fs[$0].w / 2 - cx, fs[$0].y + fs[$0].h / 2 - 0.5) < hypot(fs[$1].x + fs[$1].w / 2 - cx, fs[$1].y + fs[$1].h / 2 - 0.5) }
        }
        let pair = list[i].how == "pair" ? list[i].who.split(separator: "|").map(String.init) : []
        let named: [Int: String] = pair.count == 2
            ? [nearest(0.25): pair[0], nearest(0.75): pair[1]].reduce(into: [:]) { d, e in if let k = e.key { d[k] = e.value } }
            : nearest(0.5).map { [$0: list[i].who] } ?? [:]
        for (k, f) in fs.enumerated() {
            guard (f.vision != nil || !wantVision), (f.ident != nil || identity == nil) else { continue }
            let who = named[k] ?? "stranger-\(i)-\(k)"
            meta += "\(i)\t\(who)\t\(list[i].how)\t\(k)\t\(f.x)\t\(f.y)\t\(f.w)\t\(f.h)\t\(f.quality)\t\(named[k] != nil ? 1 : 0)\n"
            if let v = f.vision { vdim = v.count; v.withUnsafeBufferPointer { vision.append(Data(buffer: $0)) } }
            if let v = f.ident { idim = v.count; v.withUnsafeBufferPointer { ident.append(Data(buffer: $0)) } }
            faces += 1
        }
    }
    try! meta.write(to: out.appendingPathComponent("meta.tsv"), atomically: true, encoding: .utf8)
    if vdim > 0 { try! vision.write(to: out.appendingPathComponent("vision.f32")) }
    if idim > 0 { try! ident.write(to: out.appendingPathComponent("ident.f32")) }
    let done = ms.filter { $0 > 0 }.sorted()
    let info: [String: Any] = ["photos": list.count, "faces": faces, "visionDim": vdim, "identDim": idim,
                               "tag": identity?.tag ?? "", "seconds": Date().timeIntervalSince(t0),
                               "msPerPhotoMedian": done.isEmpty ? 0 : done[done.count / 2]]
    try! JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]).write(to: out.appendingPathComponent("info.json"))
    print(info)
}

// MARK: The crop's template

/// The phone's template, or FACE_TEMPLATE's ten numbers (x, y of the five points in the 160 px crop) to try another.
func benchSpec() -> FaceIdentity.Spec {
    guard let t = ProcessInfo.processInfo.environment["FACE_TEMPLATE"] else { return FaceIdentity.facenet }
    let n = t.split(separator: ",").compactMap { Double($0) }
    precondition(n.count == 10)
    return FaceIdentity.Spec(name: "facenet", side: 160, template: (0..<5).map { CGPoint(x: n[2 * $0], y: n[2 * $0 + 1]) })
}

/// Where Vision's five points fall, on average, in a FaceNet-style crop: Vision's face box, square, widened by
/// `margin` of its side on every edge, at 160 px (facenet-pytorch crops its detector's box with a margin).
func template() {
    let list = readList(args[2]).filter { $0.how == "clean" }
    let margin = Double(args[3]) ?? 0.2
    var sum = [Double](repeating: 0, count: 10), n = 0
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: min(list.count, 1500)) { i in
        guard let img = load(list[i].path) else { return }
        let faces = landmarksOf(img)
        guard let f = faces.min(by: { hypot($0.boundingBox.midX - 0.5, $0.boundingBox.midY - 0.5) < hypot($1.boundingBox.midX - 0.5, $1.boundingBox.midY - 0.5) }),
              let p = FaceIdentity.fivePoints(f, width: img.width, height: img.height) else { return }
        let b = f.boundingBox
        let W = Double(img.width), H = Double(img.height)
        let side = max(b.width * W, b.height * H) * (1 + 2 * margin)
        let cx = b.midX * W, cy = (1 - b.midY) * H
        var v = [Double](repeating: 0, count: 10)
        for k in 0..<5 {
            v[2 * k] = (Double(p[k].x) - (cx - side / 2)) / side * 160
            v[2 * k + 1] = (Double(p[k].y) - (cy - side / 2)) / side * 160
        }
        lock.lock(); for k in 0..<10 { sum[k] += v[k] }; n += 1; lock.unlock()
    }
    print(sum.map { String(format: "%.2f", $0 / Double(n)) }.joined(separator: ","), "from", n)
}

// MARK: crops (to look at the alignment)

func crops() {
    let list = readList(args[2])
    let out = URL(fileURLWithPath: args[3])
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let spec = benchSpec()
    for (i, e) in list.prefix(Int(args[5]) ?? 8).enumerated() {
        guard let raw = load(e.path) else { continue }
        let img = vary(raw, e.how, seed: i)
        for (k, f) in landmarksOf(img).enumerated() {
            guard let p = FaceIdentity.fivePoints(f, width: img.width, height: img.height),
                  let c = FaceIdentity.aligned(img, points: p, spec: spec),
                  let d = CGImageDestinationCreateWithURL(out.appendingPathComponent("\(i)-\(k)-\(e.how).png") as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(d, c, nil)
            CGImageDestinationFinalize(d)
        }
        if let d = CGImageDestinationCreateWithURL(out.appendingPathComponent("\(i)-src-\(e.how).png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
        }
    }
}

switch args[1] {
case "extract": extract()
case "crops": crops()
case "template": template()
case "verify": verify()
case "eval": evaluate()
default: die("unknown command \(args[1])")
}
