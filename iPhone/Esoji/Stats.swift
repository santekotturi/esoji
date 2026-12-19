import Darwin
import Foundation
import os
import UIKit

struct Stats {
    var indexed = 0
    var total = 0
    var done = 0
    var skipped = 0
    var errors = 0
    var elapsed: Double = 0
    var photosPerSecond: Double?
    var embedMsPerPhoto: Double?
    var lastQueryMs: Double?
    var availableMB: Double = 0
    var footprintMB: Double = 0
    var residentMB: Double = 0
    var thermal: ProcessInfo.ThermalState = .nominal
    /// "full", "easing" (warm: resting between batches) or "cooling" (hot: waiting to cool down)
    var pace = "full"
    var restedSeconds: Double = 0

    var msPerPhoto: Double? { photosPerSecond.map { 1000 / $0 } }

    var thermalName: String {
        switch thermal {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    var coreML: CoreMLEmbedder.Timings?

    /// Documents/stats.json: numbers and enums only. No photo ids, filenames, locations, image data or query text.
    func write(extra: [String: Any]) {
        var d: [String: Any] = [
            "dimensions": 768,
            "thumbnailPx": 512,
            "timestamp": Date().timeIntervalSince1970,
            "indexed": indexed,
            "total": total,
            "done": done,
            "skipped": skipped,
            "errors": errors,
            "elapsedSeconds": elapsed,
            "availableMB": availableMB,
            "footprintMB": footprintMB,
            "residentMB": residentMB,
            "thermalState": thermal.rawValue,
            "pace": pace,
            "restedSeconds": restedSeconds,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "batteryLevel": Double(UIDevice.current.batteryLevel),
            "batteryState": UIDevice.current.batteryState.rawValue,
        ]
        d["photosPerSecond"] = photosPerSecond
        d["msPerPhoto"] = msPerPhoto
        d["embedMsPerPhoto"] = embedMsPerPhoto
        d["lastQueryMs"] = lastQueryMs
        if let c = coreML {
            d["coreMLPrepMs"] = c.prepMs
            d["coreMLVisionMs"] = c.visionMs
            d["coreMLTextMs"] = c.textMs
        }
        for (k, v) in extra {
            if let o = v as? OptionalProtocol, o.isNil { continue }
            d[k] = v
        }
        guard JSONSerialization.isValidJSONObject(d),
              let data = try? JSONSerialization.data(withJSONObject: d, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: AppPaths.documents.appendingPathComponent("stats.json"), options: .atomic)
    }
}

/// Lets `write(extra:)` drop nil values boxed in `Any`.
private protocol OptionalProtocol { var isNil: Bool { get } }
extension Optional: OptionalProtocol { var isNil: Bool { self == nil } }

/// One overnight run, for stats.json and the Index screen. Numbers and enums only.
struct BackgroundRun: Codable, Sendable {
    var start: Double
    var end: Double = 0
    var embedder: String
    var photos = 0
    var skipped = 0
    var errors = 0
    var remaining = 0
    var reason: EndReason = .error
    var thermalStart: Int
    var thermalEnd = 0
    var batteryStart: Double
    var batteryEnd = 0.0
    var lowPower: Bool

    var seconds: Double { max(end - start, 0) }
    var msPerPhoto: Double? { photos > 0 ? seconds / Double(photos) * 1000 : nil }

    @MainActor static func begin(embedder: EmbedderKind) -> BackgroundRun {
        BackgroundRun(start: Date().timeIntervalSince1970, embedder: embedder.rawValue,
                      thermalStart: ProcessInfo.processInfo.thermalState.rawValue,
                      batteryStart: Double(UIDevice.current.batteryLevel),
                      lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    @MainActor mutating func finish(_ o: AppModel.RunOutcome) {
        end = Date().timeIntervalSince1970
        photos = o.indexed
        skipped = o.skipped
        errors = o.errors
        remaining = max(o.remaining, 0)
        reason = o.reason
        thermalEnd = ProcessInfo.processInfo.thermalState.rawValue
        batteryEnd = Double(UIDevice.current.batteryLevel)
    }

    var json: [String: Any] {
        var d: [String: Any] = [
            "start": start, "end": end, "seconds": seconds, "embedder": embedder, "photos": photos,
            "skipped": skipped, "errors": errors, "remaining": remaining, "reason": reason.rawValue,
            "thermalStart": thermalStart, "thermalEnd": thermalEnd, "batteryStart": batteryStart,
            "batteryEnd": batteryEnd, "lowPower": lowPower,
        ]
        d["msPerPhoto"] = msPerPhoto
        return d
    }

    private static var url: URL { AppPaths.support.appendingPathComponent("background-runs.json") }
    static func load() -> [BackgroundRun] {
        (try? JSONDecoder().decode([BackgroundRun].self, from: Data(contentsOf: url))) ?? []
    }
    /// Keeps the last 30 runs.
    static func append(_ run: BackgroundRun) -> [BackgroundRun] {
        let runs = Array((load() + [run]).suffix(30))
        if let data = try? JSONEncoder().encode(runs) { try? data.write(to: url, options: .atomic) }
        return runs
    }
}

enum ProcessMemory {
    /// Headroom before jetsam (`os_proc_available_memory`), physical footprint (what jetsam counts) and resident size.
    static func process() -> (availableMB: Double, footprintMB: Double, residentMB: Double) {
        let mb = 1_048_576.0
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let available = Double(os_proc_available_memory()) / mb
        guard kr == KERN_SUCCESS else { return (available, 0, 0) }
        return (available, Double(info.phys_footprint) / mb, Double(info.resident_size) / mb)
    }
}
