import CoreLocation
import Photos
import SwiftUI

/// The full-screen viewer over a gallery: swipe between its photos, tap to hide the bars, pull down to close.
struct ViewerView: View {
    let model: GalleryModel
    /// The screen's actions for the photo on screen (Not This One, thumbs, Find More Like This).
    var actions: ([String]) -> [GalleryAction] = { _ in [] }
    @State private var chrome = true
    @State private var pull: CGFloat = 0
    @State private var share: ShareItems?
    @State private var preparingShare = false
    @State private var errorMessage: String?

    private var asset: PHAsset? {
        _ = model.version
        guard let i = model.viewerIndex, i < model.list.count else { return nil }
        return model.list[i]
    }

    var body: some View {
        ZStack {
            Color.black.opacity(1 - pull).ignoresSafeArea()
            AssetPager(model: model,
                       onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } },
                       onPull: { pull = $0 },
                       onClose: close)
                .ignoresSafeArea()
        }
        .overlay(alignment: .top) {
            if chrome, pull == 0 { topBar.transition(.opacity) }
        }
        .overlay(alignment: .bottom) {
            if chrome, pull == 0 { bottomBar.transition(.opacity) }
        }
        .overlay {
            if preparingShare {
                ProgressView("Preparing…").padding(20).glassEffect(.regular, in: .rect(cornerRadius: 16))
            }
        }
        .statusBarHidden(!chrome)
        .environment(\.colorScheme, .dark)
        .sheet(item: $share) { ShareSheet(items: $0.urls) }
        .alert("Couldn't change the photo", isPresented: Binding(get: { errorMessage != nil },
                                                                set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    /// Floating glass over the photo, as in Photos: Close, and the date (time, GPS) in a small capsule.
    private var topBar: some View {
        GlassEffectContainer(spacing: 12) {
            ZStack {
                HStack {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Close")
                    Spacer()
                }
                if let asset {
                    VStack(spacing: 1) {
                        if let d = asset.creationDate {
                            Text(d.formatted(.dateTime.weekday(.wide).day().month(.wide).year())).font(.subheadline.weight(.semibold))
                            Text(d.formatted(date: .omitted, time: .shortened) + (asset.location.map { " · " + Self.place($0) } ?? ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.center)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityElement(children: .combine)
                    // Clear of the close button, centred on the screen.
                    .padding(.horizontal, 60)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    /// Share on its own; the screen's actions, Find More Like This and the heart together in one capsule. The heart is
    /// the only tinted control (pink once a favorite).
    private var bottomBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack {
                Button { Task { await shareCurrent() } } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Share")
                Spacer()
                if let asset {
                    let id = asset.localIdentifier
                    HStack(spacing: 4) {
                        ForEach(actions([id])) { a in
                            Button(role: a.destructive ? .destructive : nil) { a.run([id]) } label: {
                                Image(systemName: a.icon).frame(width: 44, height: 44)
                            }
                            .accessibilityLabel(a.title)
                        }
                        Button { toggleFavorite(asset) } label: {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .foregroundStyle(asset.isFavorite ? .pink : .primary)
                                .frame(width: 44, height: 44)
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .accessibilityLabel(asset.isFavorite ? "Unfavorite" : "Favorite")
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 4)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
            }
        }
        .font(.title3)
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private func close() {
        let i = model.viewerIndex
        model.viewerIndex = nil
        if let i { model.grid?.scrollToItem(i) }
    }

    private func toggleFavorite(_ asset: PHAsset) {
        Task {
            do { try await PhotoActions.setFavorite([asset], !asset.isFavorite) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func shareCurrent() async {
        guard let asset, !preparingShare else { return }
        preparingShare = true
        let urls = await ShareExport.files(for: [asset])
        preparingShare = false
        if !urls.isEmpty { share = ShareItems(urls: urls) }
    }

    /// GPS as plain coordinates (no network geocoding).
    static func place(_ l: CLLocation) -> String {
        let c = l.coordinate
        return String(format: "%.4f° %@, %.4f° %@", abs(c.latitude), c.latitude >= 0 ? "N" : "S",
                      abs(c.longitude), c.longitude >= 0 ? "E" : "W")
    }
}

struct ShareItems: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// The system share sheet. The person chooses where the photos go.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in ShareExport.clear() }
        return vc
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
