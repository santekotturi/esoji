import SwiftUI

/// Settings › Details: the index and debug screen of the test app, unchanged in function (model, embedder, limit,
/// start/pause, overnight runs, live stats, errors). What a person needs (waiting photos, Process Now, the
/// overnight switch, Search, Places) is on Settings itself (SettingsView).
struct IndexDetailsView: View {
    @State private var confirmPause = false
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Model") {
                LabeledContent("Embedder", value: model.embedderKind.title)
                LabeledContent("Checkpoint", value: model.embedderKind.spec.variant)
                LabeledContent("Vector", value: "768-d, 280 image tokens, 512 px")
                switch model.phase {
                case .needsDownload:
                    ModelSetup()
                case .needsPhotos:
                    Text("Waiting for Photos access…")
                case .photosDenied:
                    Text("Photos access is off. Turn it on in Settings › Apps › esoji › Photos.")
                        .foregroundStyle(.red)
                case .downloading:
                    VStack(alignment: .leading) {
                        ProgressView(value: Double(model.downloadDone), total: Double(max(model.downloadTotal, 1)))
                        Text("Downloading \(mb(model.downloadDone)) of \(mb(model.downloadTotal)) (once; Wi-Fi recommended)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .loading:
                    HStack {
                        ProgressView()
                        Text("Loading model… The first load compiles for the Neural Engine and can take minutes.")
                    }
                case .ready:
                    LabeledContent("Status", value: "Loaded")
                case .failed(let message):
                    Text(message).foregroundStyle(.red)
                    Button("Retry") { Task { await model.prepareModel(allowDownload: true) } }
                }
                if let s = model.downloadSeconds { LabeledContent("Download", value: secs(s)) }
                if let s = model.modelLoadSeconds { LabeledContent("Model load", value: secs(s)) }
            }

            Section {
                switch model.indexState {
                case .closed, .opening:
                    HStack { ProgressView(); Text("Opening the index…") }
                case .converting(let done, let total):
                    VStack(alignment: .leading) {
                        ProgressView(value: Double(done), total: Double(max(total, 1)))
                        Text("Moving the index to the new format (once): \(done.formatted()) of \(total.formatted()) photos")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .ready:
                    row("Photos indexed", model.counts.embedded.formatted())
                case .failed(let message):
                    Text("The index can't be used, so search and indexing are off: \(message)")
                        .foregroundStyle(.red)
                    Text("Nothing was deleted: the first index's files are kept as they were.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Try again") { model.retryIndex() }
                }
                if let c = model.conversionNote ?? convertedEarlier { Text(c).font(.caption).foregroundStyle(.secondary) }
                if model.indexState == .ready {
                    row("Library", "\(model.counts.photos.formatted()) photos, \(model.counts.videos.formatted()) videos, \(model.counts.screenshots.formatted()) screenshots")
                    row("Photo quality", "\(model.counts.qualityDone.formatted()) scored, \(model.counts.qualityTodo.formatted()) to go")
                    if model.runStep == "quality", model.qualityTotal > 0 {
                        ProgressView(value: Double(model.qualityDone), total: Double(model.qualityTotal))
                    }
                    if let ms = model.qualityMsPerPhoto { row("Quality ms / photo", String(format: "%.0f", ms)) }
                    if model.counts.qualityDone == 0, let e = PhotoQuality.lastError {
                        Text("Apple Vision couldn't score photos here (\(e)).").font(.caption).foregroundStyle(.secondary)
                    }
                    row("Faces (Remove a Person)", "\(model.counts.facesChecked.formatted()) of \(model.counts.facesTotal.formatted()) photos looked at, \(model.counts.facesFound.formatted()) with faces")
                    if model.runStep == "faces", model.facesRunTotal > 0 {
                        ProgressView(value: Double(model.facesRunDone), total: Double(model.facesRunTotal))
                    }
                    if let ms = model.faceMsPerPhoto { row("Faces ms / photo", String(format: "%.0f", ms)) }
                    if let t = FaceScan.tag { row("Face fingerprint", t) }
                    if model.counts.facesFound == 0, let e = FaceScan.lastError {
                        Text("Apple Vision couldn't look for faces here (\(e)).").font(.caption).foregroundStyle(.secondary)
                    }
                    if let r = model.lastRank {
                        row("Ranking pass", "\(r.photos.formatted()) photos in \(String(format: "%.1f", r.seconds)) s\(r.keeper ? ", learns from \(r.hearts) favorites" : "")")
                    } else if let at = model.counts.rankedAt {
                        row("Ranked", Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened))
                    } else {
                        row("Ranked", "not yet")
                    }
                    if let s = model.reconcileSeconds { row("Library read", String(format: "%.1f s", s)) }
                    if let s = model.libraryLoadSeconds, let mb = model.libraryFootprintMB {
                        row("Search matrix", String(format: "%.1f s, %.0f MB", s, mb))
                    }
                    if let n = model.reconcileNote { Text(n).font(.caption).foregroundStyle(.secondary) }
                    if let step = model.runStep, !model.isIndexing {
                        row("Now", step == "quality" ? "scoring photo quality" : step == "faces" ? "looking for faces" : step)
                    }
                }
            } header: {
                Text("Index")
            } footer: {
                Text("Photo quality is Apple Vision's score of each photo, made on this device. The ranking pass learns from your favorites what you keep, for suggestions. Faces are found on this device too, for Remove a Person, and kept only as numbers.")
            }

            Section {
                Picker("Newest photos", selection: $model.limit) {
                    ForEach(AppModel.limits, id: \.self) { Text($0 == 0 ? "All" : $0.formatted()).tag($0) }
                }
                .disabled(model.isIndexing)
                if model.isIndexing {
                    // Easy to hit while scrolling the stats, so it asks first.
                    Button(model.runMode == .background ? "Pause (overnight run)" : "Pause") { confirmPause = true }
                        .confirmationDialog("Pause indexing?", isPresented: $confirmPause, titleVisibility: .visible) {
                            Button("Pause", role: .destructive) { model.pauseIndexing(userAsked: true) }
                            Button("Keep indexing", role: .cancel) {}
                        } message: {
                            Text("Everything indexed so far is kept, and Start continues where it stopped.")
                        }
                } else {
                    Button(model.stats.indexed > 0 ? "Start / continue" : "Start") { model.startIndexing() }
                        .disabled(model.phase != .ready || model.indexState != .ready)
                }
                if model.stats.total > 0 {
                    ProgressView(value: Double(model.stats.done), total: Double(model.stats.total))
                }
                if model.limitedLibrary {
                    Text("Photos access is limited to selected photos.").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Indexing the newest photos")
            } footer: {
                Text("Indexes only the newest photos you pick (Settings' Process Now does everything waiting). Runs while the app is open; the screen stays on. Like iOS's own indexing it takes it slow: gentle while the phone is cool, much slower when it's warm and waiting when it's hot. Leave the app and it pauses, then continues when you come back.")
            }

            Section {
                row("Index overnight", model.overnightEnabled ? "on (Settings)" : "off (Settings)")
                row("Scheduled", model.overnightScheduled ? "yes" : "no")
                row("New since full pass", model.newSinceFullPass.map { $0.formatted() } ?? "no full pass yet")
                if let r = model.backgroundRuns.last {
                    row("Last overnight run", "\(r.photos.formatted()) photos, \(secs(r.seconds))")
                    row("Ended", "\(r.reason.rawValue), \(Date(timeIntervalSince1970: r.end).formatted(date: .abbreviated, time: .shortened))")
                    if let ms = r.msPerPhoto { row("ms / photo (overnight)", String(format: "%.0f", ms)) }
                    row("Left after run", r.remaining.formatted())
                }
                if model.backgroundRuns.count > 1 {
                    NavigationLink("All overnight runs (\(model.backgroundRuns.count))") { BackgroundRunsView() }
                }
            } header: {
                Text("Overnight")
            } footer: {
                Text("Indexes the whole library, newest first, while the phone is charging and idle (plug in, lock it, leave it overnight). Stops when iOS ends the task, when it gets hot, in Low Power Mode or when unplugged, then reschedules until done. After that only new photos are indexed.")
            }

            Section("Live stats") {
                row("Done", "\(model.stats.done.formatted()) / \(model.stats.total.formatted())")
                row("Indexed (all runs)", model.stats.indexed.formatted())
                row("Photos / s", model.stats.photosPerSecond.map { String(format: "%.2f", $0) } ?? "–")
                row("ms / photo (overall)", model.stats.msPerPhoto.map { String(format: "%.0f", $0) } ?? "–")
                row("ms / photo (embed only)", model.stats.embedMsPerPhoto.map { String(format: "%.0f", $0) } ?? "–")
                row("Elapsed", secs(model.stats.elapsed))
                row("Available memory", String(format: "%.0f MB", model.stats.availableMB))
                row("Footprint / resident", String(format: "%.0f / %.0f MB", model.stats.footprintMB, model.stats.residentMB))
                if let c = model.stats.coreML, let v = c.visionMs, let t = c.textMs, let p = c.prepMs {
                    row("Core ML prep / vision / text", String(format: "%.0f / %.0f / %.0f ms", p, v, t))
                }
                row("Thermal", model.stats.thermalName)
                row("Pace", model.stats.pace == "easing" ? "slow (warm)" : model.stats.pace == "cooling" ? "cooling down (hot)" : model.stats.pace == "gentle" ? "gentle (cool)" : "idle")
                row("Skipped / errors", "\(model.stats.skipped) / \(model.stats.errors)")
                if let q = model.stats.lastQueryMs { row("Last query", String(format: "%.0f ms", q)) }
            }

            if !model.recentErrors.isEmpty {
                Section("Errors") {
                    ForEach(Array(model.recentErrors.enumerated()), id: \.offset) { _, e in
                        Text(e).font(.caption).foregroundStyle(.red)
                    }
                }
            }

            Section {
                Button("Delete index (not photos)", role: .destructive) { model.resetIndex() }
                    .disabled(model.isIndexing || model.indexState != .ready)
            } footer: {
                Text("Deletes the \(model.embedderKind.title) vectors only, never photos (and never the first index's files). Numeric stats are written to Documents/stats.json every 5 s. No photo ids, images or searches are in it.")
            }
        }
        .monospacedDigit()
        .task { await model.refreshCounts() }
    }

    private func row(_ label: String, _ value: String) -> some View { LabeledContent(label, value: value) }

    /// The conversion from the first index, as the index recorded it (meta flat_migration).
    private var convertedEarlier: String? {
        guard let json = model.counts.converted?.data(using: .utf8),
              let d = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let n = d["written"] as? Int, let at = d["at"] as? Double else { return nil }
        return "Converted \(n.formatted()) photos from the first index on \(Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened)). Its files are kept for now."
    }
    private func mb(_ bytes: Int64) -> String { String(format: "%.0f MB", Double(bytes) / 1_048_576) }
    private func secs(_ s: Double) -> String {
        s < 60 ? String(format: "%.1f s", s) : String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
    }
}

struct BackgroundRunsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(Array(model.backgroundRuns.reversed().enumerated()), id: \.offset) { _, r in
            VStack(alignment: .leading) {
                Text(Date(timeIntervalSince1970: r.start).formatted(date: .abbreviated, time: .shortened))
                Text("\(r.photos) photos in \(Int(r.seconds)) s · \(r.reason.rawValue) · \(r.remaining) left")
                    .font(.caption).foregroundStyle(.secondary)
                Text(String(format: "thermal %d→%d · battery %.0f%%→%.0f%%", r.thermalStart, r.thermalEnd,
                            r.batteryStart * 100, r.batteryEnd * 100))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .navigationTitle("Overnight runs")
    }
}
