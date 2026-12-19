import SwiftUI

/// Settings (docs/iphone-design.md › Settings): what's waiting to be indexed, with Process Now and the overnight
/// switch, at the top; then Search and Places; everything else (the model, the index's numbers, overnight runs,
/// debug) under Details, so the sheet opens clean.
struct SettingsView: View {
    /// Settings › Places (PlaceLookup.settingKey), off by default.
    @AppStorage(PlaceLookup.settingKey) private var placeLookup = false

    var body: some View {
        Form {
            IndexingSection()

            Section {
                if let reason = OnDeviceSearch.unavailableReason {
                    LabeledContent("Apple Intelligence", value: "Off")
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Apple Intelligence", value: "On")
                }
            } header: {
                Text("Search")
            } footer: {
                Text("With Apple Intelligence, each search is also read for other ways to say it, dates, places, favorites and what to leave out, on this device only. Without it, search uses your words as typed.")
            }

            Section {
                Toggle("Look up places with Apple Maps", isOn: $placeLookup)
            } header: {
                Text("Places")
            } footer: {
                Text("Searching for a place, like “dogs in Paris”, needs to know where that place is. \(PlaceNotice.whatIsSent) esoji keeps each answer on this device, so a place is looked up once.")
            }

            Section("About esoji") {
                Link("Privacy Policy", destination: URL(string: "https://santekotturi.github.io/esoji/privacy.html")!)
                Link("Help & Support", destination: URL(string: "https://santekotturi.github.io/esoji/support.html")!)
                NavigationLink("Acknowledgments") { Acknowledgments() }
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            }

            #if DEBUG
            Section {
                NavigationLink("Details") { IndexDetailsView().navigationTitle("Details") }
            } footer: {
                Text("The image model, the index's numbers, overnight runs and tools for testing.")
            }
            #endif
        }
        .monospacedDigit()
    }
}

/// The top of Settings: how many photos wait to be indexed (or that everything is), Process Now with its progress,
/// what happens otherwise (overnight, or nothing until Process Now), and the overnight switch.
private struct IndexingSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// iOS's Background App Refresh switch for esoji: off, the overnight task never runs. Read when Settings appears
    /// or the app comes back (it isn't observable).
    @State private var backgroundRefresh = UIApplication.shared.backgroundRefreshStatus

    var body: some View {
        @Bindable var model = model
        Section {
            if model.showSetup && model.phase != .ready {
                ModelSetup()
            } else {
                status
            }
            if embedding {
                Button { model.pauseIndexing(userAsked: true) } label: { Label("Pause", systemImage: "pause.fill") }
            } else if model.phase == .ready, let n = model.waitingCount, n > 0, !model.runActive || model.runMode == .maintenance {
                Button { model.processNow() } label: { Label("Process Now", systemImage: "play.fill") }
                    .disabled(!canProcess)
                if let why = notReady {
                    Text(why).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Toggle("Index overnight", isOn: $model.overnightEnabled)
        } header: {
            Text("Indexing")
        } footer: {
            Text(otherwise)
        }
        .onAppear { backgroundRefresh = UIApplication.shared.backgroundRefreshStatus }
        .onChange(of: scenePhase) { _, p in if p == .active { backgroundRefresh = UIApplication.shared.backgroundRefreshStatus } }
    }

    // MARK: The status row

    private var embedding: Bool { model.isIndexing && model.runStep == "embedding" && model.embedTotal > 0 }

    @ViewBuilder private var status: some View {
        if model.indexState != .ready || model.waitingCount == nil {
            HStack(spacing: 10) {
                ProgressView()
                Text(model.indexState == .ready ? "Checking your library…" : "Opening the index…").foregroundStyle(.secondary)
            }
        } else if embedding {
            VStack(alignment: .leading, spacing: 8) {
                Text("Indexing \(model.embedDone.formatted()) of \(model.embedTotal.formatted())")
                    .font(.title3.weight(.semibold))
                    .contentTransition(.numericText(value: Double(model.embedDone)))
                    .animation(.smooth, value: model.embedDone)
                ProgressView(value: Double(model.embedDone), total: Double(max(model.embedTotal, 1)))
                Text(paceLine).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        } else if let n = model.waitingCount, n > 0 {
            VStack(alignment: .leading, spacing: 2) {
                Text(n.formatted()).font(.system(.largeTitle, design: .rounded, weight: .bold))
                Text(n == 1 ? "photo waiting to be indexed" : "photos waiting to be indexed").foregroundStyle(.secondary)
                if finishing != nil { ProgressView().controlSize(.small).accessibilityLabel("Finishing up") }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Label("Everything is indexed", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .symbolRenderingMode(.hierarchical)
                Text(model.counts.embedded == 1 ? "1 photo" : "\(model.counts.embedded.formatted()) photos")
                    .foregroundStyle(.secondary)
                if finishing != nil { ProgressView().controlSize(.small).accessibilityLabel("Finishing up") }
                if model.unreadableCount > 0 {
                    Text(model.unreadableCount == 1 ? "1 photo couldn't be read (no copy on this device or in iCloud right now)."
                         : "\(model.unreadableCount.formatted()) photos couldn't be read (no copy on this device or in iCloud right now).")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        }
    }

    /// After the photos are embedded, a run checks quality and learns from favorites before it's done.
    private var finishing: String? {
        switch model.runStep {
        case "quality" where model.qualityTotal > 0:
            return "Finishing up: checking photo quality, \(model.qualityDone.formatted()) of \(model.qualityTotal.formatted())"
        case "ranking":
            return "Finishing up: learning from your favorites…"
        default:
            return nil
        }
    }

    /// The measured pace (photos done per second over the last 64, rests included) as time left, once there's enough
    /// to go on; the foreground rule in one line under it.
    private var paceLine: String {
        let left = model.embedTotal - model.embedDone
        var parts: [String] = []
        if left <= 0 {
            parts.append("Finishing up…")
        } else if model.embedDone >= 8, left > 0, let rate = model.stats.photosPerSecond, rate > 0 {
            let s = Double(left) / rate
            parts.append(s < 60 ? "Less than a minute left"
                         : "About \(Duration.seconds(s).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))) left")
        } else {
            parts.append("Working out how long it takes…")
        }
        switch model.stats.pace {
        case "easing": parts.append("going slower while your device is warm")
        case "cooling": parts.append("waiting for your device to cool down")
        default: break
        }
        return parts.joined(separator: " · ")
    }

    // MARK: Process Now's readiness

    private var canProcess: Bool { model.phase == .ready && model.indexState == .ready && notReady == nil }

    private var notReady: String? {
        switch model.phase {
        case .ready: return nil
        case .needsDownload: return "Download the search model to begin."
        case .needsPhotos: return "Waiting for Photos access."
        case .photosDenied: return "Photos access is off. Turn it on in Settings › Apps › esoji › Photos."
        case .downloading:
            let pct = model.downloadTotal > 0 ? Int(Double(model.downloadDone) / Double(model.downloadTotal) * 100) : 0
            return "Downloading the image model first (\(pct)%)."
        case .loading: return "Loading the image model…"
        case .failed: return "The image model couldn't load. Try again above."
        }
    }

    // MARK: What happens otherwise

    private var otherwise: String {
        let foreground = "Process Now runs while esoji is open: the screen stays on, it pauses when you leave the app, and it slows down when your device gets warm."
        // With nothing waiting: only what happens to the next new photos.
        let waiting = (model.waitingCount ?? 0) > 0 || embedding
        let night: String
        if !model.overnightEnabled {
            night = "Overnight indexing is off, so new photos wait until you tap Process Now."
        } else if backgroundRefresh != .available {
            night = "Background App Refresh is off for esoji (iOS Settings › Apps › esoji), so overnight indexing can't run and new photos wait for Process Now."
        } else {
            night = waiting ? "Otherwise new photos are indexed overnight, while your device is charging and locked."
                : "New photos are indexed overnight, while your device is charging and locked."
        }
        return waiting ? "\(night) \(foreground)" : night
    }
}

extension AppModel {
    var showSetup: Bool {
        switch phase {
        case .needsDownload, .downloading, .failed: return true
        case .loading: return counts.embedded == 0
        case .ready: return counts.embedded == 0 && (waitingCount ?? 0) > 0 && !isIndexing
        default: return false
        }
    }
}

/// No network request is made until the person chooses Download. Browsing is still available without it.
struct ModelSetup: View {
    @Environment(AppModel.self) private var model
    @AppStorage("postponedModel") private var postponed = false
    @State private var expanded = false

    var body: some View {
        let size = ByteCountFormatter.string(fromByteCount: model.embedderKind.spec.totalBytes, countStyle: .file)
        VStack(alignment: .leading, spacing: 12) {
            switch model.phase {
            case .needsDownload:
                if postponed && !expanded {
                    Button("Set up photo search") { expanded = true }
                } else {
                    Label("Search your photos", systemImage: "sparkle.magnifyingglass")
                        .font(.title2.bold())
                    Text("Download the \(size) model to find photos by description, get suggestions and spot duplicates. esoji analyzes photos and groups faces on this device.")
                    Text("Wi-Fi recommended").font(.footnote).foregroundStyle(.secondary)
                    Button("Download \(size)") { download() }.buttonStyle(.borderedProminent)
                    Button("Later") { postponed = true; expanded = false }.buttonStyle(.borderless)
                }
            case .downloading:
                Text("Downloading the search model").font(.headline)
                ProgressView(value: Double(model.downloadDone), total: Double(max(1, model.downloadTotal)))
                Text("\(ByteCountFormatter.string(fromByteCount: model.downloadDone, countStyle: .file)) of \(size)")
                    .font(.footnote).foregroundStyle(.secondary)
            case .loading:
                ProgressView("Preparing search on this device…")
            case .failed(let reason):
                Text("Couldn’t prepare search").font(.headline)
                Text(reason).font(.callout)
                Button("Retry (up to \(size))") { download() }.buttonStyle(.borderedProminent)
            case .ready where model.showSetup:
                Text("Make your photos searchable").font(.title2.bold())
                Text(model.overnightEnabled
                     ? "Index your library on this device now, or let esoji work overnight while charging."
                     : "Index your library on this device while esoji is open.")
                Button("Process Now") { model.processNow() }.buttonStyle(.borderedProminent)
            default: EmptyView()
            }
        }
        .tint(Color.homeAccent)
    }

    private func download() {
        postponed = false
        Task { await model.prepareModel(allowDownload: true) }
    }
}

private struct Acknowledgments: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("EmbeddingGemma 2").font(.headline)
                Text("Google · Core ML conversion by FluidInference and OpenInfinity. Tokenizer configuration by MLX Community.")
                if let url = Bundle.main.url(forResource: "Notices", withExtension: "txt"),
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    Text(verbatim: text).font(.footnote)
                }
            }.padding()
        }
        .navigationTitle("Acknowledgments")
    }
}
