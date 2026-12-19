import AVKit
import SwiftUI

/// One photo or video, large, over the grid. Arrow keys move, Esc closes.
struct ViewerView: View {
    @Environment(AppState.self) private var state
    let asset: Asset
    @State private var image: NSImage?
    @State private var player: AVPlayer?
    @Namespace private var glass

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.92)).ignoresSafeArea()
                .onTapGesture { close() }
            Group {
                if let player {
                    PlayerView(player: player)
                } else if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    ProgressView().controlSize(.large)
                }
            }
            .padding(.horizontal, 70)
            .padding(.vertical, 60)

            HStack {
                navButton("chevron.left", -1)
                Spacer()
                navButton("chevron.right", 1)
            }
            .padding(.horizontal, 16)
        }
        .overlay(alignment: .top) { topBar.padding(14) }
        .overlay(alignment: .bottom) { InfoPanel(asset: asset).padding(16) }
        .task(id: asset.uuid) { await load() }
        .onKeyPress(.escape) { close(); return .handled }
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .focusable()
        .focusEffectDisabled()
        .onDisappear { player?.pause() }
    }

    private var topBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Button { close() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.glass).controlSize(.large)
                    .help("Close (Esc)")
                Spacer()
                if asset.isVideo, let t = state.seek[asset.uuid], asset.duration > 6 {
                    Button { player?.seek(to: CMTime(seconds: t, preferredTimescale: 600)); player?.play() } label: {
                        Label("Best moment · \(Duration.seconds(t).formatted(.time(pattern: .minuteSecond)))", systemImage: "play.circle")
                    }
                    .buttonStyle(.glass).controlSize(.large)
                    .help("Jump back to the moment that matched")
                }
                Button { state.findSimilar(asset) } label: {
                    Label(asset.isVideo ? "More Videos Like This" : "More Like This", systemImage: "square.stack.3d.down.right")
                }
                .buttonStyle(.glass).controlSize(.large)
                Button { state.toggleHeart(asset) } label: {
                    Image(systemName: asset.favorite ? "heart.fill" : "heart")
                        .foregroundStyle(asset.favorite ? .pink : .primary)
                }
                .buttonStyle(.glass).controlSize(.large)
                .help(asset.favorite ? "Unfavorite" : "Favorite")
                Button { PhotoLibrary.shared.showInPhotos(asset.uuid) } label: {
                    Label("Show in Photos", systemImage: "photo")
                }
                .buttonStyle(.glass).controlSize(.large)
                Button { state.hidePhotos([asset.uuid]) } label: { Image(systemName: "eye.slash") }
                    .buttonStyle(.glass).controlSize(.large)
                    .help("Hide: moves it to Photos' Hidden album and out of esoji (Undo on the message that follows)")
                Button(role: .destructive) { state.pendingDelete = [asset.uuid] } label: { Image(systemName: "trash") }
                    .buttonStyle(.glass).controlSize(.large)
                    .disabled(state.deleting)
                    .help("Delete… (asks first)")
            }
        }
    }

    private func navButton(_ icon: String, _ d: Int) -> some View {
        Button { step(d) } label: { Image(systemName: icon).font(.title2).frame(width: 30, height: 40) }
            .buttonStyle(.glass)
            .disabled(index.map { $0 + d < 0 || $0 + d >= state.shown.count } ?? true)
    }

    private var index: Int? { state.shown.firstIndex { $0.uuid == asset.uuid } }

    private func step(_ d: Int) {
        let list = state.shown
        guard let i = index, list.indices.contains(i + d) else { return }
        state.viewer = list[i + d]
    }

    private func close() { player?.pause(); state.viewer = nil }

    private func load() async {
        player?.pause()
        player = nil
        image = await ThumbCache.shared.image(asset.uuid, side: 760)
        if asset.isVideo, let item = await PhotoLibrary.shared.playerItem(asset.uuid) {
            let p = AVPlayer(playerItem: item)
            if let t = state.seek[asset.uuid], asset.duration > 6 {
                // open at the moment that matched, a second early so it has context
                await p.seek(to: CMTime(seconds: max(0, t - 1), preferredTimescale: 600))
            }
            player = p
            p.play()
        } else if let big = await PhotoLibrary.shared.large(asset.uuid) {
            image = big
        }
    }
}

struct InfoPanel: View {
    let asset: Asset

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                if let d = asset.created {
                    Text(d.formatted(date: .long, time: .shortened)).font(.headline)
                }
                if let p = asset.places, !p.isEmpty {
                    Text(p.split(separator: "|").prefix(3).joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                }
                if let people = asset.people, !people.isEmpty {
                    Label(people.split(separator: "|").joined(separator: ", "), systemImage: "person.crop.circle")
                        .font(.callout)
                }
            }
            if let l = asset.labels, !l.isEmpty {
                Divider().frame(height: 40)
                Text(l.split(separator: " ").prefix(14).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: 360, alignment: .leading)
                    .lineLimit(3)
            }
            if let t = asset.tastePct {
                Divider().frame(height: 40)
                VStack(spacing: 0) {
                    Text("\(Int(t * 100))").font(.title2.weight(.semibold).monospacedDigit())
                    Text("taste").font(.caption2).foregroundStyle(.secondary)
                }
                .help("Better than \(Int(t * 100))% of your library, by similarity to your favorites")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

/// AppKit's video player in SwiftUI. SwiftUI's own VideoPlayer crashes on macOS 27.0.1 while setting itself up
/// (an abort inside Apple's _AVKit_SwiftUI, before any of esoji's code runs), so esoji uses AVPlayerView directly.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .floating
        v.showsFullScreenToggleButton = true
        v.videoGravity = .resizeAspect
        v.player = player
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}
