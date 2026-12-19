import Foundation
import Photos
import AppKit
import ImageIO

/// Reads the library through PhotoKit only. Never writes; never fetches the Hidden album.
struct PhotoKitProbe {
    let report: Report

    func authorize() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current != .notDetermined { return current }
        return await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    /// Counts and shape of the library. Returns a random sample of asset ids for the thumbnail and Vision checks.
    func survey(sampleSize: Int) -> [PHAsset] {
        let opts = PHFetchOptions()
        opts.includeHiddenAssets = false
        opts.includeAllBurstAssets = true
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let all = PHAsset.fetchAssets(with: opts)

        var images = 0, videos = 0, audio = 0, favorites = 0, withGPS = 0
        var live = 0, screenshots = 0, burstMembers = 0, burstPicks = 0, panoramas = 0, hdr = 0, slomo = 0
        var userLibrary = 0, cloudShared = 0, itunes = 0
        var videoSeconds = 0.0
        var bursts = Set<String>()
        var byYear: [Int: Int] = [:]
        var favByYear: [Int: Int] = [:]
        let cal = Calendar.current

        let t0 = Date()
        all.enumerateObjects { a, _, _ in
            switch a.mediaType {
            case .image: images += 1
            case .video: videos += 1; videoSeconds += a.duration
            case .audio: audio += 1
            default: break
            }
            if a.isFavorite { favorites += 1 }
            if a.location != nil { withGPS += 1 }
            let st = a.mediaSubtypes
            if st.contains(.photoLive) { live += 1 }
            if st.contains(.photoScreenshot) { screenshots += 1 }
            if st.contains(.photoPanorama) { panoramas += 1 }
            if st.contains(.photoHDR) { hdr += 1 }
            if st.contains(.videoHighFrameRate) { slomo += 1 }
            if let b = a.burstIdentifier {
                burstMembers += 1; bursts.insert(b)
                if a.burstSelectionTypes.contains(.userPick) { burstPicks += 1 }
            }
            switch a.sourceType {
            case .typeUserLibrary: userLibrary += 1
            case .typeCloudShared: cloudShared += 1
            case .typeiTunesSynced: itunes += 1
            default: break
            }
            if let d = a.creationDate {
                let y = cal.component(.year, from: d)
                byYear[y, default: 0] += 1
                if a.isFavorite { favByYear[y, default: 0] += 1 }
            }
        }
        let enumerateTime = Date().timeIntervalSince(t0)

        report.h2("Library at a glance (PhotoKit)")
        report.table(["What", "Count"], [
            ["All assets (Hidden excluded, burst frames included)", "\(all.count)"],
            ["Photos", "\(images)"],
            ["Videos", "\(videos) (\(fmt(videoSeconds)) total)"],
            ["Favorites (hearts)", "\(favorites)"],
            ["With GPS", "\(withGPS) (\(pct(withGPS, all.count)))"],
            ["Live Photos", "\(live)"],
            ["Screenshots", "\(screenshots)"],
            ["Panoramas / HDR / slo-mo", "\(panoramas) / \(hdr) / \(slomo)"],
            ["Burst frames / bursts / your burst picks", "\(burstMembers) / \(bursts.count) / \(burstPicks)"],
            ["Source: your library / shared albums / synced", "\(userLibrary) / \(cloudShared) / \(itunes)"],
            ["Time to read all metadata", fmt(enumerateTime)],
        ])
        if let first = all.firstObject?.creationDate, let last = all.lastObject?.creationDate {
            report.line("")
            report.line("Date range: \(first.formatted(date: .abbreviated, time: .omitted)) to \(last.formatted(date: .abbreviated, time: .omitted)).")
        }
        report.line("")
        report.line("By year (assets / hearts):")
        report.line("")
        report.table(["Year", "Assets", "Hearts"], byYear.keys.sorted().map { ["\($0)", "\(byYear[$0]!)", "\(favByYear[$0] ?? 0)"] })

        report.verify("Read every asset and its metadata (PhotoKit)", all.count > 0 ? .yes : .no,
                      "\(all.count) assets, metadata read in \(fmt(enumerateTime))")
        report.verify("Enough hearts to learn taste from", favorites >= 300 ? .yes : (favorites >= 50 ? .partial : .no),
                      "\(favorites) hearts; the PRD fallback is This-or-that pairs")

        collections()

        // Random sample, photos only, spread across the library.
        guard all.count > 0 else { return [] }
        var picked: [PHAsset] = []
        var tries = 0
        while picked.count < sampleSize && tries < sampleSize * 20 {
            tries += 1
            let a = all.object(at: Int.random(in: 0..<all.count))
            if a.mediaType == .image && !picked.contains(a) { picked.append(a) }
        }
        return picked
    }

    private func collections() {
        // Smart albums, minus Hidden (anti-goal: never read it) and Recently Deleted.
        let skip: Set<PHAssetCollectionSubtype> = [.smartAlbumAllHidden]
        let smart = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil)
        var smartRows: [[String]] = []
        smart.enumerateObjects { c, _, _ in
            guard !skip.contains(c.assetCollectionSubtype) else { return }
            let o = PHFetchOptions(); o.includeHiddenAssets = false
            let n = PHAsset.fetchAssets(in: c, options: o).count
            guard n > 0 else { return }
            smartRows.append([c.localizedTitle ?? "?", "\(n)"])
        }
        report.h2("Smart albums Photos already has (readable as filters)")
        report.table(["Smart album", "Assets"], smartRows.sorted { Int($0[1])! > Int($1[1])! })
        report.verify("Read existing smart albums and their contents", smartRows.isEmpty ? .no : .yes, "\(smartRows.count) non-empty smart albums")

        // User albums and folders.
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
        let folders = PHCollectionList.fetchCollectionLists(with: .folder, subtype: .regularFolder, options: nil)
        var existingLibraryFolder = false
        folders.enumerateObjects { f, _, _ in if f.localizedTitle == "Library" { existingLibraryFolder = true } }
        report.h2("Your albums")
        report.bullet("\(albums.count) albums, \(folders.count) folders.")
        report.bullet(existingLibraryFolder
                      ? "A folder named \"Library\" already exists. The app should use a different folder name or adopt that one on purpose."
                      : "No folder named \"Library\" yet, so the app can create it.")
        let canEdit = albums.count > 0 ? (0..<min(albums.count, 50)).filter { albums.object(at: $0).canPerform(.addContent) }.count : 0
        report.bullet("\(canEdit) of the first \(min(albums.count, 50)) albums accept new photos through PhotoKit (shared and synced ones do not).")
    }

    /// Tries several request settings on the same assets, off the main thread, to find what Photos will serve offline.
    func thumbnailModes(for assets: [PHAsset]) {
        struct Mode { let name: String; let delivery: PHImageRequestOptionsDeliveryMode; let size: CGFloat; let network: Bool }
        let modes = [
            Mode(name: "high quality, 512, offline", delivery: .highQualityFormat, size: 512, network: false),
            Mode(name: "opportunistic, 512, offline", delivery: .opportunistic, size: 512, network: false),
            Mode(name: "fast, 512, offline", delivery: .fastFormat, size: 512, network: false),
            Mode(name: "high quality, 256, offline", delivery: .highQualityFormat, size: 256, network: false),
            Mode(name: "high quality, 512, iCloud allowed", delivery: .highQualityFormat, size: 512, network: true),
        ]
        var rows: [[String]] = []
        for m in modes {
            let opts = PHImageRequestOptions()
            opts.isSynchronous = true
            opts.isNetworkAccessAllowed = m.network
            opts.deliveryMode = m.delivery
            opts.resizeMode = .fast
            var ok = 0, sizes: [Int] = [], degraded = 0
            let t0 = Date()
            let q = DispatchQueue(label: "thumbs")
            q.sync {
                for a in assets {
                    var px = 0, deg = false
                    PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: m.size, height: m.size), contentMode: .aspectFit, options: opts) { image, info in
                        if let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) { px = max(cg.width, cg.height) }
                        if (info?[PHImageResultIsDegradedKey] as? Bool) == true { deg = true }
                    }
                    if px > 0 { ok += 1; sizes.append(px) }
                    if deg { degraded += 1 }
                }
            }
            let dt = Date().timeIntervalSince(t0) / Double(max(assets.count, 1))
            sizes.sort()
            let med = sizes.isEmpty ? 0 : sizes[sizes.count / 2]
            rows.append([m.name, "\(ok)/\(assets.count)", "\(med) px", "\(degraded)", fmt(dt)])
        }
        // Diagnostics: does the handler fire, with what image and info?
        var fired = 0, nsImages = 0, cgOK = 0, dataOK = 0, dataPx: [Int] = []
        var infoKeys = Set<String>()
        let o = PHImageRequestOptions(); o.isSynchronous = true; o.isNetworkAccessAllowed = false; o.deliveryMode = .highQualityFormat
        for a in assets.prefix(10) {
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFit, options: o) { image, info in
                fired += 1
                if let image { nsImages += 1; if image.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil { cgOK += 1 } }
                info?.keys.forEach { infoKeys.insert("\($0)") }
            }
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { data, uti, _, _ in
                guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return }
                let thumbOpts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 512, kCGImageSourceCreateThumbnailWithTransform: true]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) { dataOK += 1; dataPx.append(max(cg.width, cg.height)) }
            }
        }
        // Async (non-synchronous) request, waited on from a background thread so main stays free.
        var asyncOK = 0, asyncPx: [Int] = []
        let ao = PHImageRequestOptions(); ao.isSynchronous = false; ao.isNetworkAccessAllowed = false; ao.deliveryMode = .highQualityFormat
        DispatchQueue.global().sync {
            for a in assets.prefix(10) {
                let sem = DispatchSemaphore(value: 0)
                PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFit, options: ao) { image, info in
                    if let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) { asyncOK += 1; asyncPx.append(max(cg.width, cg.height)) }
                    if (info?[PHImageResultIsDegradedKey] as? Bool) != true { sem.signal() }
                }
                _ = sem.wait(timeout: .now() + 5)
            }
        }
        rows.append(["diag async (10): \(asyncOK) images", "", "\(asyncPx.max() ?? 0) px", "", ""])
        rows.append(["diag (10): handler fired \(fired), NSImage \(nsImages), CGImage \(cgOK), via image data \(dataOK)", "", "\(dataPx.max() ?? 0) px", "", ""])
        rows.append(["info keys: " + infoKeys.sorted().joined(separator: " "), "", "", "", ""])
        report.h2("Thumbnail request modes (off main thread, \(assets.count) photos)")
        report.table(["Mode", "Got", "Median long side", "Degraded", "Per photo"], rows)
    }

    /// Asks Photos for 512 px thumbnails with network access off, the way the indexer would with Optimize Mac Storage on.
    func thumbnails(for assets: [PHAsset]) -> [(PHAsset, CGImage)] {
        let mgr = PHImageManager.default()
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.isNetworkAccessAllowed = false
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast

        var got: [(PHAsset, CGImage)] = []
        var missing = 0, small = 0
        var reasons: [String: Int] = [:]
        var at512 = 0
        let t0 = Date()
        DispatchQueue(label: "thumbs-main").sync {
        for a in assets {
            var img: CGImage?
            var why = ""
            // 512 px when Photos has it locally, else the small local copy every asset keeps.
            mgr.requestImage(for: a, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFit, options: opts) { image, _ in
                img = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
            if img != nil { at512 += 1; got.append((a, img!)); continue }
            mgr.requestImage(for: a, targetSize: CGSize(width: 256, height: 256), contentMode: .aspectFit, options: opts) { image, info in
                img = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                if image == nil {
                    let err = (info?[PHImageErrorKey] as? NSError).map { "\($0.domain) \($0.code)" } ?? "no error"
                    let cloud = (info?[PHImageResultIsInCloudKey] as? Bool) == true ? ", in iCloud" : ""
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) == true ? ", cancelled" : ""
                    why = err + cloud + cancelled
                }
            }
            guard let img else { missing += 1; reasons[why, default: 0] += 1; continue }
            if max(img.width, img.height) < 200 { small += 1 }
            got.append((a, img))
        }
        }
        let dt = Date().timeIntervalSince(t0)
        let per = assets.isEmpty ? 0 : dt / Double(assets.count)

        report.h2("Thumbnails without downloading from iCloud")
        report.table(["What", "Result"], [
            ["Sample", "\(assets.count) random photos"],
            ["Thumbnail returned", "\(got.count) (\(at512) at 512 px, \(got.count - at512) at 256 px)"],
            ["No thumbnail offline", "\(missing)"],
            ["Returned but under 200 px", "\(small)"],
            ["Time per thumbnail", fmt(per)],
        ] + reasons.sorted { $0.value > $1.value }.map { ["Failed: \($0.key)", "\($0.value)"] })
        let ok = assets.isEmpty ? false : Double(got.count - small) / Double(assets.count) > 0.95
        report.verify("Index works from Photos' thumbnails, no iCloud downloads", ok ? .yes : (got.isEmpty ? .no : .partial),
                      "\(got.count - small)/\(assets.count) offline (\(at512) at 512 px, rest at 256 px), \(fmt(per)) each")
        return got
    }
}

func pct(_ a: Int, _ b: Int) -> String { b == 0 ? "–" : String(format: "%.0f%%", 100.0 * Double(a) / Double(b)) }
