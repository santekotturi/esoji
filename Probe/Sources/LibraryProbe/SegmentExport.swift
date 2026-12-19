import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Video moments: for every `every`-second window of a clip, two close frames at the window centre t and t + 0.2 s
/// (<uuid>_<t0 ms>_a.jpg / _b.jpg, short side ~448 px) plus a <uuid>.json sidecar {duration, every, segments: [{t0, t1, t}]}.
/// The sidecar is written last, so its presence means the clip is complete. Videos stored only in iCloud are
/// downloaded to this Mac by Photos; nothing is uploaded anywhere.
struct SegmentExport {
    let outDir: URL
    let every: Double
    let parallel: Int
    static let gap = 0.2
    static let shortSide = 448.0

    func run(uuids: [String]) async -> (videos: Int, written: Int, failed: [String]) {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: uuids.map { "\($0)/L0/001" }, options: o)
        var byId: [String: PHAsset] = [:]
        fetched.enumerateObjects { a, _, _ in if a.mediaType == .video { byId[String(a.localIdentifier.split(separator: "/")[0])] = a } }
        let list = uuids.compactMap { byId[$0] }   // keep the caller's order (newest first)
        var written = 0, failed: [String] = []
        await withTaskGroup(of: (String, Bool).self) { g in
            var next = 0
            func add() {
                guard next < list.count else { return }
                let a = list[next]; next += 1
                g.addTask { let u = String(a.localIdentifier.split(separator: "/")[0]); return (u, await one(a, uuid: u)) }
            }
            for _ in 0..<parallel { add() }
            for await (u, ok) in g {
                if ok { written += 1 } else { failed.append(u) }
                add()
            }
        }
        return (list.count, written, failed)
    }

    /// Window centres: every `every` s, at least one; the last partial window counts if it is at least half a window.
    static func centres(duration d: Double, every: Double) -> [(t0: Double, t1: Double, t: Double)] {
        var out: [(Double, Double, Double)] = []
        var k = 0.0
        while true {
            let t0 = k * every, t1 = min(t0 + every, d)
            if t0 >= d || (t1 - t0 < every / 2 && !out.isEmpty) { break }
            let t = min(t0 + every / 2, max(0, d - gap - 0.05))
            out.append((t0, t1, max(0, t)))
            k += 1
        }
        if out.isEmpty { out.append((0, d, max(0, d / 2 - gap / 2))) }
        return out
    }

    private func one(_ a: PHAsset, uuid: String) async -> Bool {
        let sidecar = outDir.appendingPathComponent("\(uuid).json")
        if FileManager.default.fileExists(atPath: sidecar.path) { return true }
        guard let av = await avAsset(a) else { return false }
        let dur = (try? await av.load(.duration).seconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? max(a.duration, 0.1)
        var display = CGSize(width: a.pixelWidth, height: a.pixelHeight)
        if let tr = try? await av.loadTracks(withMediaType: .video).first,
           let (n, tf) = try? await tr.load(.naturalSize, .preferredTransform) {
            let r = CGRect(origin: .zero, size: n).applying(tf)
            display = CGSize(width: abs(r.width), height: abs(r.height))
        }
        let s = Self.shortSide / max(1, min(display.width, display.height))
        let gen = AVAssetImageGenerator(asset: av)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: (display.width * s).rounded(), height: (display.height * s).rounded())
        let tol = CMTime(seconds: 0.05, preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        let segs = Self.centres(duration: dur, every: every)
        var times: [CMTime] = []
        var names: [String] = []
        for sg in segs {
            let ms = Int((sg.t0 * 1000).rounded())
            times.append(CMTime(seconds: sg.t, preferredTimescale: 600)); names.append("\(uuid)_\(ms)_a.jpg")
            times.append(CMTime(seconds: min(sg.t + Self.gap, max(sg.t, dur - 0.01)), preferredTimescale: 600)); names.append("\(uuid)_\(ms)_b.jpg")
        }
        var ok = 0
        for (i, t) in times.enumerated() {
            guard let (img, _) = try? await gen.image(at: t) else { continue }
            if save(img, outDir.appendingPathComponent(names[i])) { ok += 1 }
        }
        guard ok == times.count else { return false }
        let json: [String: Any] = ["uuid": uuid, "duration": dur, "every": every,
                                   "segments": segs.map { ["t0": $0.t0, "t1": $0.t1, "t": $0.t] }]
        guard let d = try? JSONSerialization.data(withJSONObject: json) else { return false }
        return (try? d.write(to: sidecar)) != nil
    }

    private func save(_ img: CGImage, _ url: URL) -> Bool {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(d)
    }

    private func avAsset(_ a: PHAsset) async -> AVAsset? {
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true          // download from iCloud to this Mac if needed
        o.deliveryMode = .mediumQualityFormat
        o.version = .current
        return await withCheckedContinuation { c in
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in c.resume(returning: av) }
        }
    }
}
