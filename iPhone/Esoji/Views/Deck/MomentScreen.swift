import Photos
import SwiftUI

/// Every photo of a deck card's moment (MomentModel), pushed from the card's moment line or the deck's … menu: the
/// grid of every gallery with a heart on each thumbnail (as See All), "esoji's pick" on what the deck suggested, and
/// a tap opens the viewer to zoom and compare, paging through the moment. At the bottom, Skip This Moment: esoji stops
/// suggesting the photos here that aren't favorites, they stay in the library, and the deck's Undo takes it back.
struct MomentScreen: View {
    let photoID: String
    @Environment(LibraryModel.self) private var library
    @State private var model: MomentModel?
    @State private var deck = SuggestedDeck.shared

    var body: some View {
        Group {
            if let model {
                GalleryContent(model: model.gallery, title: model.title, subtitle: model.subtitle) {
                    if !model.loaded {
                        ProgressView()
                    } else {
                        ContentUnavailableView("Nothing to Show", systemImage: "photo.on.rectangle",
                                               description: Text(model.problem ?? "The photos of this moment aren't on this device."))
                    }
                }
                .overlay(alignment: .bottom) { skipButton(model) }
                .onChange(of: model.gallery.version) { model.photosChanged() }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(model?.title ?? "This Moment")
        .task {
            guard model == nil else { return }
            let m = MomentModel(photoID: photoID)
            model = m
            await m.load()
        }
        .onAppear { deck.momentOpen = true }
        .onDisappear { deck.momentOpen = false }
    }

    /// Skip This Moment, floating at the bottom: one glass button that says what it does and that nothing leaves the
    /// library (neutral: no red, no bin). Hidden in select mode, where the selection's toolbar is, and when there's
    /// nothing left to skip. The grid gets its height as room below the last row.
    private func skipButton(_ m: MomentModel) -> some View {
        let n = m.toSkip.count
        return ZStack {
            if m.loaded, n > 0, !m.gallery.selecting {
                Button { skip(m) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "forward").font(.title3.weight(.semibold))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Skip This Moment").font(.headline)
                            Text(n == 1 ? "esoji stops suggesting the 1 that isn't a favorite. It stays in your library."
                                 : "esoji stops suggesting the \(n.formatted()) that aren't favorites. They stay in your library.")
                                .font(.footnote).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.roundedRectangle(radius: 22))
                .frame(maxWidth: 560)
                .padding(.horizontal, 16).padding(.bottom, 8)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in m.gallery.bottomInset = h > 1 ? h + 8 : 0 }
        .animation(.easeInOut(duration: 0.2), value: n == 0 || m.gallery.selecting)
    }

    /// Back to the deck, which says what happened, with Undo.
    private func skip(_ m: MomentModel) {
        m.skip()
        library.close(.moment(photoID))
    }
}
