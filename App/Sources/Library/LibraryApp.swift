import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        // Design review only, compiled out of Release: `-DesignAppearance light|dark` draws the app in that appearance
        // whatever the system's, so both can be screenshotted.
        if let look = UserDefaults.standard.string(forKey: "DesignAppearance") {
            NSApp.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
        }
        // `-DesignActivate YES` brings the window to the front once it's up, so an active window can be screenshotted.
        if UserDefaults.standard.bool(forKey: "DesignActivate") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                NSApp.activate()
                NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            }
        }
        #endif
        LocalData.secureAtLaunch()
        CloudPolicy.sync()
        ChatArchive.prune()
        ChatHistory.deleteRemembered(except: ChatArchive.resumableSessions())     // transcripts a crash left behind
    }
    func applicationWillTerminate(_ notification: Notification) {
        Subprocess.stopAllAndWait(refuseNew: true)     // every child has exited before its files are deleted
        ChatHistory.deleteRemembered(except: ChatArchive.resumableSessions())
        LocalData.sweepTemporary()
    }
    /// With Morning or Weekly esoji on, closing the window leaves esoji running, with its menu bar extra, so the nightly
    /// digest work can happen (Digests.swift). Otherwise closing the window quits, as it always has.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !DigestSettings.anyOn }
    /// Coming to the front (launch included): the automatic update check, which runs at most once a day and says
    /// nothing unless there's a newer version. A moment's wait so it never lands on top of the window opening.
    func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            UpdateCheck.checkAutomatically()
        }
    }
    /// The window opens once per launch's state: start() must run once even if the window is closed and reopened.
    var started = false
}

@main
struct LibraryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var state = AppState()
    @AppStorage(DigestSettings.dailyOnKey) private var dailyOn = false
    @AppStorage(DigestSettings.weeklyOnKey) private var weeklyOn = false
    static let mainWindow = "main"

    var body: some Scene {
        WindowGroup("esoji", id: Self.mainWindow) {
            ContentView()
                .environment(state)
                .frame(minWidth: 900, minHeight: 640)
                .task {
                    guard !delegate.started else { return }
                    delegate.started = true
                    await state.start()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About esoji") {
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: UpdateCheck.versionAndCommit, .version: ""])
                }
                Button("Check for Updates…") { UpdateCheck.run() }
            }
            CommandGroup(replacing: .help) {
                Button("esoji on GitHub") { NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateCheck.repo)")!) }
                Button("Report a Problem…") { NSWorkspace.shared.open(URL(string: "https://github.com/\(UpdateCheck.repo)/issues/new")!) }
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Find Photos") { state.findRequested += 1 }
                    .keyboardShortcut("f", modifiers: [.command])
                Button("Find More Like These") { state.findMoreLikeThese() }
                    .keyboardShortcut("l", modifiers: [.command])
                    .disabled(!state.canFindMoreLikeThese)
            }
            CommandGroup(after: .sidebar) {
                Button("Home") { state.select(.home) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Divider()
                Button(state.showChat ? "Hide Assistant" : "Show Assistant") { state.showChat.toggle() }
                    .keyboardShortcut("k", modifiers: [.command])
                    .disabled(!state.authorized)
                Divider()
                Button("Bigger Thumbnails") { state.tileSize = min(state.tileSize + 30, 360) }
                    .keyboardShortcut("+", modifiers: [.command])
                Button("Smaller Thumbnails") { state.tileSize = max(state.tileSize - 30, 90) }
                    .keyboardShortcut("-", modifiers: [.command])
            }
            CommandGroup(after: .newItem) {
                Button("Update Index") { state.reindex() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
        Settings {
            SettingsView().environment(state)
        }
        MenuBarExtra("esoji", systemImage: "sun.horizon", isInserted: Binding(get: { dailyOn || weeklyOn }, set: { _ in })) {
            MenuBarMenu().environment(state)
        }
    }
}
