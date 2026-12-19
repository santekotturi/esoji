import SwiftUI

/// The menu bar extra, shown while Morning or Weekly esoji is on. Closing the window then leaves esoji running (see
/// AppDelegate.applicationShouldTerminateAfterLastWindowClosed) so the nightly digest work can happen; this menu is
/// how to get back to it, or quit it. Nothing here starts work: indexing and digests run as they would with the window
/// open (DigestScheduler: background priority, never waking the Mac or keeping it awake).
struct MenuBarMenu: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Open esoji") { showWindow() }
        Button(state.unopenedDigests > 0 ? "Today's Morning esoji (\(state.unopenedDigests) new)" : "Today's Morning esoji") {
            showWindow()
            state.select(.digests)
        }
        Divider()
        Text(Self.status(state))
        Divider()
        Button("Settings…") { NSApp.activate(); openSettings() }
            .keyboardShortcut(",", modifiers: [.command])
        Button("Quit esoji") { NSApp.terminate(nil) }      // applicationWillTerminate stops every worker process
            .keyboardShortcut("q", modifiers: [.command])
    }

    /// Brings back the esoji window: the one already open (or in the Dock), or a new one if it was closed.
    private func showWindow() {
        NSApp.activate()
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix(LibraryApp.mainWindow) == true && ($0.isVisible || $0.isMiniaturized) }) {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: LibraryApp.mainWindow)
        }
    }

    /// One line on the index, for the menu: "Index: up to date", "Index: understanding photos, 42%".
    static func status(_ state: AppState) -> String {
        switch state.phase {
        case .idle: "Index: starting"
        case .setup, .downloading: "Index: setting up"
        case .reading: "Index: reading Photos"
        case .extras: "Index: reading labels"
        case .embedding(_, let t): t > 0 ? "Index: understanding photos, \(Int(IndexingBanner.fraction(state) * 100))%" : "Index: understanding photos"
        case .ranking: "Index: learning your taste"
        case .faces(let d, let t): t > 0 ? "Index: finding faces, \(Int(Double(d) / Double(t) * 100))%" : "Index: finding faces"
        case .quality(let d, let t): t > 0 ? "Index: judging photo quality, \(Int(Double(d) / Double(t) * 100))%" : "Index: judging photo quality"
        case .finished: "Index: up to date"
        case .failed: "Index: needs attention"
        }
    }
}
