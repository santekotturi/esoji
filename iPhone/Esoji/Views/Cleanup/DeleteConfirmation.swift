import SwiftUI
import UIKit

// The only way to delete photos on the iPhone: a person's tap on the confirm button of the dialog below, which shows
// exactly how many photos and videos a merge deletes and keeps (or, for Remove a Person, how many of the photos ticked
// go); then iOS asks again with its own prompt.
// scripts/check-safety.sh (section 11) fails the build if this changes.

/// Proof that a person tapped Delete in esoji's confirmation for one specific plan. Deleting photos requires one
/// (ConfirmedDelete.perform). Its initializer is fileprivate and the only code that makes one is the dialog's confirm
/// button below, so nothing else can: not a background task, search, a chat tool, a launch argument or the search
/// benchmark. It binds the exact photos the dialog counted, is good for 10 minutes, and is spent on first use.
///
/// An iPhone has no equivalent of the Mac's hardware-click check (HumanConfirmation.swift on the Mac): a tap from UI
/// automation looks the same as a finger. What stands in for it: the token exists only inside the button's action,
/// the dialog must have been on screen for at least half a second, and the app must be in the foreground.
struct HumanDeleteConfirmation: Sendable {
    let id = UUID()
    let planID: UUID
    let ids: Set<String>
    let count: Int
    let at: Date

    fileprivate init(plan: DeletePlan) {
        planID = plan.id
        ids = Set(plan.removeIDs)
        count = plan.removeIDs.count
        at = Date()
    }

    nonisolated(unsafe) private static var spent: Set<UUID> = []
    private static let lock = NSLock()

    /// Spends the confirmation for this plan: true only if it was made for this very plan, names exactly its photos
    /// (no more, no fewer), is less than 10 minutes old and wasn't used before.
    func redeem(_ plan: DeletePlan) -> Bool {
        guard plan.id == planID, Set(plan.removeIDs) == ids, plan.removeIDs.count == count,
              Date().timeIntervalSince(at) < 600 else { return false }
        return Self.lock.withLock { Self.spent.insert(id).inserted }
    }

    /// Only from DeleteConfirmationDialog's confirm button below.
    @MainActor fileprivate static func fromConfirmTap(_ plan: DeletePlan, shownAt: Date) -> HumanDeleteConfirmation? {
        guard UIApplication.shared.applicationState == .active, Date().timeIntervalSince(shownAt) >= 0.5,
              plan.removeCount > 0 else { return nil }
        return HumanDeleteConfirmation(plan: plan)
    }
}

/// esoji's confirmation before a merge: what will be deleted and kept, in numbers that are the plan's own, then
/// "Delete n Photos". `confirmed` gets the proof of the tap; Cancel (or a tap that doesn't count) deletes nothing.
struct DeleteConfirmationDialog: ViewModifier {
    @Binding var plan: DeletePlan?
    let confirmed: @MainActor (DeletePlan, HumanDeleteConfirmation) -> Void
    let refused: @MainActor () -> Void
    @State private var shownAt = Date.distantFuture

    func body(content: Content) -> some View {
        content
            // An alert, centred, rather than an action sheet: on iOS 27 an action sheet is a popover pointing at
            // whatever row it hangs from, which for a delete must never look like a different group's.
            .alert(plan.map(Self.title) ?? "",
                   isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }),
                   presenting: plan) { p in
                Button(Self.button(p), role: .destructive) {
                    if let ok = HumanDeleteConfirmation.fromConfirmTap(p, shownAt: shownAt) { confirmed(p, ok) } else { refused() }
                    plan = nil
                }
                Button("Cancel", role: .cancel) { plan = nil }
            } message: { p in
                Text(Self.message(p))
            }
            .onChange(of: plan?.id) { _, id in shownAt = id == nil ? .distantFuture : Date() }
    }

    // MARK: Wording (the Mac's, with the counts this plan really deletes)

    static func title(_ p: DeletePlan) -> String {
        if p.kind == "person" { return "Delete \(things(photos: p.removePhotos, videos: p.removeVideos)) of this person?" }
        let copies = p.kind == "duplicates" ? "Copies" : "Shots"
        if p.items.count == 1, p.keepNoneGroups == 1 { return "Delete All \(p.removeCount) \(copies)?" }
        if p.items.count == 1 { return p.kind == "duplicates" ? "Merge \(p.removeCount + p.keepCount) Copies?" : "Keep \(p.keepCount), Delete \(p.removeCount)?" }
        return "Merge \(p.items.count.formatted()) Groups?"
    }

    static func button(_ p: DeletePlan) -> String { "Delete " + things(photos: p.removePhotos, videos: p.removeVideos, capitalized: true) }

    static func message(_ p: DeletePlan) -> String {
        var lines: [String] = []
        if p.kind == "person" {
            lines.append("Exactly the \(p.removeCount == 1 ? "one" : (p.removeCount == 2 ? "two" : p.removeCount.formatted())) you ticked.")
            if p.removeFavorites > 0 { lines.append(p.removeFavorites == 1 ? "1 of them is a favorite." : "\(p.removeFavorites.formatted()) of them are favorites.") }
            if p.missing > 0 { lines.append("\(p.missing.formatted()) \(p.missing == 1 ? "is" : "are") no longer in Photos and \(p.missing == 1 ? "is" : "are") left out.") }
            lines.append("iOS will ask you to confirm, and deleted photos stay in Recently Deleted in Photos for 30 days. Hide instead if you might want them back.")
            return lines.joined(separator: " ")
        }
        if p.items.count == 1, p.keepNoneGroups == 1 {
            lines.append("No \(p.kind == "duplicates" ? "copy" : "shot") is kept, so every one in this group will be deleted: \(things(photos: p.removePhotos, videos: p.removeVideos)).")
        } else {
            if p.keepNoneGroups == 1 { lines.append("1 group has no photo kept: all its photos will be deleted.") }
            if p.keepNoneGroups > 1 { lines.append("\(p.keepNoneGroups.formatted()) groups have no photo kept: all their photos will be deleted.") }
            lines.append("esoji deletes \(things(photos: p.removePhotos, videos: p.removeVideos)) and keeps \(things(photos: p.keepPhotos, videos: p.keepVideos))\(p.items.count > 1 ? " in \(p.items.count.formatted()) groups" : "").")
        }
        if p.favoritesMoved > 0 {
            lines.append(p.favoritesMoved == 1 ? "A favorite is among them: the photo you keep becomes a favorite." :
                            "Favorites are among them: in \(p.favoritesMoved.formatted()) groups the photo you keep becomes a favorite.")
        }
        if p.favoritesLost > 0 {
            lines.append(p.favoritesLost == 1 ? "1 of the photos deleted is a favorite." : "\(p.favoritesLost.formatted()) of the photos deleted are favorites.")
        }
        if p.keepCount > 0 { lines.append("Albums move to the photo you keep.") }
        if p.rawLeft > 0 { lines.append("\(p.rawLeft.formatted()) RAW \(p.rawLeft == 1 ? "file stays" : "files stay"): RAW and JPEG are never mixed.") }
        if p.missing > 0 { lines.append("\(p.missing.formatted()) \(p.missing == 1 ? "photo is" : "photos are") no longer in Photos and \(p.missing == 1 ? "is" : "are") left out.") }
        lines.append("iOS will ask you to confirm, and deleted photos stay in Recently Deleted in Photos for 30 days.")
        return lines.joined(separator: " ")
    }

    /// "3 photos", "1 video", "2 photos and 1 video".
    static func things(photos: Int, videos: Int, capitalized: Bool = false) -> String {
        func n(_ k: Int, _ one: String, _ many: String) -> String { "\(k.formatted()) \(k == 1 ? one : many)" }
        let (p1, pn, v1, vn) = capitalized ? ("Photo", "Photos", "Video", "Videos") : ("photo", "photos", "video", "videos")
        switch (photos, videos) {
        case (_, 0): return n(photos, p1, pn)
        case (0, _): return n(videos, v1, vn)
        default: return n(photos, p1, pn) + " and " + n(videos, v1, vn)
        }
    }
}
