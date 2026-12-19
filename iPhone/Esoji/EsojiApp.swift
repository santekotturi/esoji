import BackgroundTasks
import SwiftUI

/// Registers the overnight task before launch finishes, as BGTaskScheduler requires.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: AppModel.backgroundTaskId, using: .main) { task in
            MainActor.assumeIsolated {
                guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
                AppModel.shared.handleBackgroundTask(task)
            }
        }
        return true
    }
}

@main
struct EsojiApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel.shared
    @State private var library = LibraryModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(library)
                .task { await model.start() }
                .task(id: scenePhase) {
                    if scenePhase == .active { await model.resumeForegroundWork() }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            // Stop foreground GPU work before iOS suspends the app; it continues when the app is active again.
            case .inactive: model.pauseIndexing(userAsked: false)
            case .background:
                model.pauseIndexing(userAsked: false)
                model.scheduleOvernightOnBackground()
            case .active: break
            @unknown default: break
            }
        }
    }
}
