import AppKit
import SwiftUI

// The only way to delete photos in esoji: a person's physical mouse click on a Delete button in a confirmation
// dialog, or on a single group's Merge button, which macOS then confirms with its own delete dialog.
// scripts/check-safety.sh fails the build if this changes.

/// Proof that a person physically clicked Delete in the confirmation dialog below. Deleting photos requires one
/// (PhotoLibrary.mergeAndDelete). Its initializer is fileprivate, so nothing outside this file can make one:
/// not the chat agent, the Python worker, a plan, a launch argument or any other code path. And it is only made
/// when the click came from the mouse hardware (HID), within the last second and a half: scripted clicks,
/// accessibility "press" actions and keyboard shortcuts don't count. It covers exactly the photos the dialog
/// listed, each photo once (redeem).
struct HumanDeleteConfirmation {
    let id = UUID()
    let uuids: Set<String>
    let at: Date

    fileprivate init(uuids: Set<String>) { self.uuids = uuids; self.at = Date() }

    nonisolated(unsafe) private static var spent: [UUID: Set<String>] = [:]
    private static let spentLock = NSLock()

    /// Spends the confirmation for these photos: true only if every one was listed in the dialog, the click was in
    /// the last 10 minutes, and none was already deleted with it. Merge All deletes in batches, so one confirmation
    /// covers several calls, but never the same photo twice.
    func redeem(_ ids: Set<String>) -> Bool {
        guard ids.isSubset(of: uuids), Date().timeIntervalSince(at) < 600 else { return false }
        return Self.spentLock.withLock {
            let used = Self.spent[id, default: []]
            guard used.isDisjoint(with: ids) else { return false }
            Self.spent[id] = used.union(ids)
            return true
        }
    }

    /// Only from HumanConfirmation.deleteButton below.
    @MainActor fileprivate static func fromDialogClick(uuids: Set<String>) -> HumanDeleteConfirmation? {
        guard HumanClicks.shared.recentHardwareClick() else { return nil }
        return HumanDeleteConfirmation(uuids: uuids)
    }
}

/// Remembers when the mouse button was last pressed by hand (events from the HID system, not posted by software).
@MainActor
private final class HumanClicks {
    static let shared = HumanClicks()
    private var last = Date.distantPast
    private var monitor: Any?

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
            if let cg = e.cgEvent,
               cg.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue) {
                self?.last = Date()
            }
            return e
        }
    }

    func recentHardwareClick() -> Bool { Date().timeIntervalSince(last) < 1.5 }
}


/// Confirmation dialogs build their Delete button here, so the proof of a click is made in this file only.
@MainActor
enum HumanConfirmation {
    /// Call when a screen that can delete appears: starts noticing hardware mouse clicks.
    static func watchClicks() { HumanClicks.shared.start() }

    /// A destructive dialog button. `confirmed` gets the proof only if the click came from the mouse;
    /// otherwise `refused` runs and nothing is deleted.
    static func deleteButton(_ title: String, uuids: Set<String>,
                             confirmed: @escaping (HumanDeleteConfirmation) -> Void,
                             refused: @escaping () -> Void) -> some View {
        deleteButton(uuids: uuids, confirmed: confirmed, refused: refused) { Text(title) }
    }

    /// The same, with any label: a single duplicate group's Merge button, where macOS's own delete dialog is the
    /// confirmation (one group, the photos shown right next to the button).
    static func deleteButton<Label: View>(uuids: Set<String>,
                                          confirmed: @escaping (HumanDeleteConfirmation) -> Void,
                                          refused: @escaping () -> Void,
                                          @ViewBuilder label: () -> Label) -> some View {
        Button(role: .destructive) {
            if let ok = HumanDeleteConfirmation.fromDialogClick(uuids: uuids) { confirmed(ok) } else { refused() }
        } label: { label() }
    }
}
