import BackgroundAssets
import ExtensionFoundation
import StoreKit

@main
struct DownloaderExtension: StoreDownloaderExtension {
    // The only pack is on demand. The app explicitly requests it after consent.
    func shouldDownload(_ assetPack: AssetPack) -> Bool { true }
}
