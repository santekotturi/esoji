import AVFoundation
import Foundation
import Photos

/// Each video's sound as 16 kHz mono 16-bit WAV (<uuid>.wav), decoded with AVAssetReader on this Mac.
/// Clips without a sound track get an empty <uuid>.noaudio marker. Videos stored only in iCloud are downloaded
/// to this Mac by Photos; nothing is uploaded anywhere.
struct AudioExport {
    let outDir: URL
    let parallel: Int
    static let rate = 16000

    func run(uuids: [String]) async -> (videos: Int, written: Int, silent: Int, failed: [String]) {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let o = PHFetchOptions(); o.includeHiddenAssets = false
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: uuids.map { "\($0)/L0/001" }, options: o)
        var byId: [String: PHAsset] = [:]
        fetched.enumerateObjects { a, _, _ in if a.mediaType == .video { byId[String(a.localIdentifier.split(separator: "/")[0])] = a } }
        let list = uuids.compactMap { byId[$0] }
        var written = 0, silent = 0, failed: [String] = []
        await withTaskGroup(of: (String, Int).self) { g in
            var next = 0
            func add() {
                guard next < list.count else { return }
                let a = list[next]; next += 1
                g.addTask { let u = String(a.localIdentifier.split(separator: "/")[0]); return (u, await one(a, uuid: u)) }
            }
            for _ in 0..<parallel { add() }
            for await (u, r) in g {
                switch r { case 1: written += 1; case 0: silent += 1; default: failed.append(u) }
                add()
            }
        }
        return (list.count, written, silent, failed)
    }

    /// 1 = wav written, 0 = no sound track, -1 = failed.
    private func one(_ a: PHAsset, uuid: String) async -> Int {
        let wav = outDir.appendingPathComponent("\(uuid).wav"), none = outDir.appendingPathComponent("\(uuid).noaudio")
        if FileManager.default.fileExists(atPath: wav.path) { return 1 }
        if FileManager.default.fileExists(atPath: none.path) { return 0 }
        guard let av = await avAsset(a) else { return -1 }
        guard let track = try? await av.loadTracks(withMediaType: .audio).first else {
            FileManager.default.createFile(atPath: none.path, contents: nil); return 0
        }
        guard let reader = try? AVAssetReader(asset: av) else { return -1 }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Self.rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false])
        guard reader.canAdd(out) else { return -1 }
        reader.add(out)
        guard reader.startReading() else { return -1 }
        var pcm = Data()
        while let sb = out.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var len = 0; var ptr: UnsafeMutablePointer<CChar>?
            if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
               let ptr, CMBlockBufferIsRangeContiguous(bb, atOffset: 0, length: len) {
                pcm.append(UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self), count: len)
            } else {
                var d = Data(count: len)
                d.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: $0.baseAddress!) }
                pcm.append(d)
            }
        }
        guard reader.status == .completed else { return -1 }
        var h = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { h.append(contentsOf: $0) } }
        h.append("RIFF".data(using: .ascii)!); u32(UInt32(36 + pcm.count)); h.append("WAVEfmt ".data(using: .ascii)!)
        u32(16); u16(1); u16(1); u32(UInt32(Self.rate)); u32(UInt32(Self.rate * 2)); u16(2); u16(16)
        h.append("data".data(using: .ascii)!); u32(UInt32(pcm.count))
        let tmp = outDir.appendingPathComponent("\(uuid).wav.part")
        guard (try? (h + pcm).write(to: tmp)) != nil, (try? FileManager.default.moveItem(at: tmp, to: wav)) != nil else { return -1 }
        return 1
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
