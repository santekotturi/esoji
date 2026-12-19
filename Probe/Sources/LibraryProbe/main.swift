import Foundation
import Photos
import AppKit
import Vision

// Phase 0 probe: checks the PRD's *verify* items on this Mac. Read-only; never changes Photos.
//
// Usage: LibraryProbe.app/Contents/MacOS/LibraryProbe --out <dir> [--samples N] [--library <path>]

func arg(_ name: String) -> String? {
    let a = CommandLine.arguments
    guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
    return a[i + 1]
}

let outDir = URL(fileURLWithPath: arg("--out") ?? FileManager.default.currentDirectoryPath)
let sampleSize = Int(arg("--samples") ?? "") ?? 200
let libraryURL = URL(fileURLWithPath: arg("--library")
    ?? (NSHomeDirectory() as NSString).appendingPathComponent("Pictures/Photos Library.photoslibrary"))

func log(_ s: String) {
    FileHandle.standardError.write((s + "\n").data(using: .utf8)!)
    let url = outDir.appendingPathComponent("probe.log")
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write((s + "\n").data(using: .utf8)!); try? h.close() }
    else { try? (s + "\n").write(to: url, atomically: true, encoding: .utf8) }
}

if CommandLine.arguments.contains("--nsapp") { _ = NSApplication.shared; NSApplication.shared.setActivationPolicy(.accessory) }

// Export mode: Apple's per-asset scores to CSV for the taste model, then exit.
if let csv = arg("--export-scores") {
    let url = URL(fileURLWithPath: csv)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard await PhotoKitProbe(report: Report()).authorize() == .authorized else { log("export: no Photos access"); exit(1) }
    let o = PHFetchOptions(); o.includeHiddenAssets = false; o.includeAllBurstAssets = true
    var visible = Set<String>()
    PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in visible.insert(String(a.localIdentifier.split(separator: "/")[0])) }
    do {
        let r = try ScoreExport(libraryURL: libraryURL, outURL: url).run(visible: visible)
        log("export: PhotoKit sees \(visible.count); wrote \(r.written) rows, dropped \(r.dropped) (not visible in PhotoKit, or duplicate) to \(url.path)")
    } catch {
        log("export: failed: \(error.localizedDescription)")
        exit(1)
    }
    exit(0)
}

// Frame mode: N frames per video for a list of asset ids, then exit.
if let dir = arg("--export-frames"), let list = arg("--uuids") {
    guard await PhotoKitProbe(report: Report()).authorize() == .authorized else { log("frames: no Photos access"); exit(1) }
    let uuids = ((try? String(contentsOfFile: list, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    let n = Int(arg("--frames") ?? "") ?? 8
    let t0 = Date()
    let r = await FrameExport(outDir: URL(fileURLWithPath: dir), frames: n).run(uuids: uuids)
    log("frames: \(r.written)/\(r.videos) videos, \(n) frames each, in \(fmt(Date().timeIntervalSince(t0))); failed: \(r.failed.count)")
    exit(0)
}

func readUUIDs(_ list: String) -> [String] {
    ((try? String(contentsOfFile: list, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
}

// OCR mode: text in photos and screenshots (Vision, on device, local images only), JSON lines appended to a file.
if let file = arg("--ocr-out"), let list = arg("--uuids") {
    guard await PhotoKitProbe(report: Report()).authorize() == .authorized else { log("ocr: no Photos access"); exit(1) }
    let uuids = readUUIDs(list)
    let level: VNRequestTextRecognitionLevel = arg("--ocr-level") == "fast" ? .fast : .accurate
    let t0 = Date()
    let r = OCRExport(outURL: URL(fileURLWithPath: file), photoLevel: level, workers: Int(arg("--workers") ?? "") ?? 4).run(uuids: uuids)
    log("ocr: \(r.written)/\(r.seen) images (\(r.withText) with text, \(r.noImage) not on this Mac) in \(fmt(Date().timeIntervalSince(t0)))")
    exit(0)
}

// Segment mode: two close frames per few-second window of each video, plus a sidecar per clip.
if let dir = arg("--export-segments"), let list = arg("--uuids") {
    guard await PhotoKitProbe(report: Report()).authorize() == .authorized else { log("segments: no Photos access"); exit(1) }
    let uuids = readUUIDs(list)
    let t0 = Date()
    let r = await SegmentExport(outDir: URL(fileURLWithPath: dir), every: Double(arg("--every") ?? "") ?? 3,
                                parallel: Int(arg("--parallel") ?? "") ?? 3).run(uuids: uuids)
    log("segments: \(r.written)/\(r.videos) videos in \(fmt(Date().timeIntervalSince(t0))); failed: \(r.failed.count) \(r.failed.prefix(5).joined(separator: ","))")
    exit(0)
}

// Audio mode: each video's sound as 16 kHz mono WAV.
if let dir = arg("--export-audio"), let list = arg("--uuids") {
    guard await PhotoKitProbe(report: Report()).authorize() == .authorized else { log("audio: no Photos access"); exit(1) }
    let uuids = readUUIDs(list)
    let t0 = Date()
    let r = await AudioExport(outDir: URL(fileURLWithPath: dir), parallel: Int(arg("--parallel") ?? "") ?? 3).run(uuids: uuids)
    log("audio: \(r.written)/\(r.videos) wavs, \(r.silent) without sound, in \(fmt(Date().timeIntervalSince(t0))); failed: \(r.failed.count)")
    exit(0)
}

// Thumbnail mode: JPEGs for a list of asset ids (one per line), then exit.
if let dir = arg("--export-thumbs"), let list = arg("--uuids") {
    guard await PhotoKitProbe(report: Report()).authorize() == .authorized else { log("thumbs: no Photos access"); exit(1) }
    let uuids = ((try? String(contentsOfFile: list, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    let t0 = Date()
    let r = ThumbExport(outDir: URL(fileURLWithPath: dir)).run(uuids: uuids)
    log("thumbs: wrote \(r.written)/\(uuids.count) (\(r.at512) at 512 px) in \(fmt(Date().timeIntervalSince(t0))); not found: \(r.missing.count)")
    exit(0)
}

let report = Report()
report.verify("Create a smart album through Photos' AppleScript", .no,
              "Photos' scripting dictionary has `make album` and `make folder` but no smart album; use living albums")

try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
log("probe: starting, library \(libraryURL.path)")

let pk = PhotoKitProbe(report: report)
let status = await pk.authorize()
log("probe: photos authorization = \(status.rawValue)")

var sampleUUIDs: [String] = []
if status == .authorized {
    let sample = pk.survey(sampleSize: sampleSize)
    log("probe: survey done, \(sample.count) sample photos")
    sampleUUIDs = sample.prefix(50).map { String($0.localIdentifier.split(separator: "/").first ?? "") }
    pk.thumbnailModes(for: Array(sample.prefix(40)))
    log("probe: thumbnail modes done")
    let thumbs = pk.thumbnails(for: sample)
    log("probe: thumbnails done, \(thumbs.count)")
    let total = PHAsset.fetchAssets(with: nil).count
    await VisionProbe(report: report).run(on: thumbs, libraryCount: total)
    log("probe: vision done")
} else {
    let why = status == .limited ? "limited access (only some photos); needs Full Access" : "Photos access not granted (status \(status.rawValue))"
    report.h2("PhotoKit")
    report.line("Stopped: \(why). Grant it in System Settings → Privacy & Security → Photos → LibraryProbe → Full Access, then run again.")
    report.verify("Read every asset and its metadata (PhotoKit)", .blocked, why)
}

DatabaseProbe(report: report, libraryURL: libraryURL).run(sampleUUIDs: sampleUUIDs)
log("probe: database done")

let md = report.markdown(title: "Library · Phase 0 probe")
let reportURL = outDir.appendingPathComponent("phase0-report.md")
try md.write(to: reportURL, atomically: true, encoding: .utf8)
log("probe: wrote \(reportURL.path)")
