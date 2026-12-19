import Photos
import SwiftUI

/// Receipts & Documents: the photos Vision's quality pass flags as utility (receipts, documents, whiteboards;
/// screenshots are their own media type), newest first, in the normal grid with its viewer and select mode. Browse
/// only: favorite, add to album, share and Find More Like These, as in any grid. Nothing here deletes.
struct ReceiptsScreen: View {
    @Environment(AppModel.self) private var app
    @State private var cleanup = CleanupModel.shared
    @State private var model: GalleryModel?

    var body: some View {
        Group {
            if let model {
                GalleryContent(model: model, title: "Receipts & Documents", subtitle: subtitle(model)) {
                    ContentUnavailableView("No Receipts or Documents", systemImage: "doc.text.viewfinder",
                                           description: Text("Photos of receipts, documents and whiteboards appear here once esoji has checked your photos' quality."))
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Receipts & Documents")
        .task {
            if !cleanup.loaded { await cleanup.load() }
            if model == nil { model = GalleryModel(source: .results, items: PhotoSource.assets(cleanup.utility)) }
        }
    }

    private func subtitle(_ m: GalleryModel) -> String {
        m.list.count == 1 ? "1 Item" : "\(m.list.count.formatted()) Items"
    }
}
