import Foundation
import Photos
import Vision

/// Reads text in photos and screenshots with Apple Vision, on this Mac. Images come from Photos' local cache only
/// (no iCloud downloads). Appends one JSON line per asset to `outURL`: {"uuid": ..., "text": ...}, where text is the
/// recognised lines with confidence >= 0.4 joined by " · " (empty when none). Assets with no local image get no line.
struct OCRExport {
    let outURL: URL
    let photoLevel: VNRequestTextRecognitionLevel   // screenshots always use .accurate
    let workers: Int

    func run(uuids: [String]) -> (seen: Int, written: Int, withText: Int, noImage: Int) {
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: outURL.path) { FileManager.default.createFile(atPath: outURL.path, contents: nil) }
        guard let out = try? FileHandle(forWritingTo: outURL) else { return (0, 0, 0, 0) }
        out.seekToEndOfFile()
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: uuids.map { "\($0)/L0/001" }, options: o)
        var list: [PHAsset] = []
        fetched.enumerateObjects { a, _, _ in if a.mediaType == .image { list.append(a) } }

        let lock = NSLock()
        var written = 0, withText = 0, noImage = 0
        var fetchSecs = 0.0, visionSecs = 0.0
        // Dedicated threads, not GCD's concurrentPerform: Vision dispatches onto its own queues internally and
        // deadlocked when called from the GCD worker pool.
        let doneSem = DispatchSemaphore(value: 0)
        // Watchdog: Apple's TextRecognition occasionally never returns (waits on an internal semaphore, about once per
        // 500-2000 images). If one image takes > 30 s, write {"uuid", "hung": true} and exit so the caller restarts.
        var busy = [(String, Date)?](repeating: nil, count: workers)
        Thread {
            while true {
                Thread.sleep(forTimeInterval: 2)
                lock.lock()
                if let (u, _) = busy.compactMap({ $0 }).first(where: { Date().timeIntervalSince($0.1) > 30 }) {
                    if let line = try? JSONSerialization.data(withJSONObject: ["uuid": u, "hung": true]) {
                        out.write(line); out.write("\n".data(using: .utf8)!)
                    }
                    try? out.synchronize()
                    log("ocr: Vision hung on \(u) after \(written) images; exiting")
                    exit(3)
                }
                lock.unlock()
            }
        }.start()
        for w in 0..<workers { Thread {
            defer { doneSem.signal() }
            var i = w
            while i < list.count {
                let a = list[i]; i += workers
                autoreleasepool {
                    let uuid = String(a.localIdentifier.split(separator: "/")[0])
                    lock.lock(); busy[w] = (uuid, Date()); lock.unlock()
                    defer { lock.lock(); busy[w] = nil; lock.unlock() }
                    let shot = a.mediaSubtypes.contains(.photoScreenshot)
                    let t0 = Date()
                    var img: CGImage?
                    for side in (shot ? [1600.0, 1024, 512] : [1024.0, 512]) where img == nil { img = image(a, side: side) }
                    let t1 = Date()
                    lock.lock(); fetchSecs += t1.timeIntervalSince(t0); lock.unlock()
                    guard let img else {
                        lock.lock(); noImage += 1; lock.unlock(); return
                    }
                    let text = recognise(img, level: shot ? .accurate : photoLevel)
                    lock.lock(); visionSecs += Date().timeIntervalSince(t1); lock.unlock()
                    guard let line = try? JSONSerialization.data(withJSONObject: ["uuid": uuid, "text": text]) else { return }
                    lock.lock()
                    out.write(line); out.write("\n".data(using: .utf8)!)
                    written += 1; if !text.isEmpty { withText += 1 }
                    lock.unlock()
                }
            }
        }.start() }
        for _ in 0..<workers { doneSem.wait() }
        try? out.close()
        log(String(format: "ocr: cumulative %.1f s fetching images, %.1f s in Vision (%d workers)", fetchSecs, visionSecs, workers))
        return (list.count, written, withText, noImage)
    }

    private func image(_ a: PHAsset, side: Double) -> CGImage? {
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true; opts.isNetworkAccessAllowed = false
        opts.deliveryMode = .highQualityFormat; opts.resizeMode = .fast
        var img: CGImage?
        PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: opts) { image, _ in
            img = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return img
    }

    private func recognise(_ img: CGImage, level: VNRequestTextRecognitionLevel) -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = level
        req.usesLanguageCorrection = true
        req.automaticallyDetectsLanguage = true
        do { try VNImageRequestHandler(cgImage: img, options: [:]).perform([req]) } catch { return "" }
        let lines = (req.results ?? []).compactMap { obs -> String? in
            guard let c = obs.topCandidates(1).first, c.confidence >= 0.4 else { return nil }
            let s = c.string.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
        return lines.joined(separator: " · ")
    }
}
