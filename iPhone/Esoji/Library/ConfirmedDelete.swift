import Photos
import UniformTypeIdentifiers

// The only code on the iPhone that deletes photos. scripts/check-safety.sh (section 11) fails the build if a PhotoKit
// delete appears anywhere else, if `perform` stops requiring a HumanDeleteConfirmation, or if that confirmation can be
// made anywhere but the confirm button of esoji's own dialog (Views/Cleanup/DeleteConfirmation.swift).
//
// The rule, as on the Mac: only a person's tap on the confirm button of esoji's confirmation, shown for a specific
// list of photos (Duplicates and Similar Shots, or the photos ticked on Remove a Person's review), may delete them;
// then iOS asks again with its own prompt (PhotoKit always does). Deleted photos go
// to Photos' Recently Deleted album for 30 days.

/// What a merge will do, worked out from Photos as it is now, before esoji's confirmation is shown. The dialog's
/// numbers come from this plan and the confirmation binds exactly its photos, so what the dialog says is what is
/// deleted. Building it only reads Photos.
struct DeletePlan: Identifiable, Sendable {
    struct Item: Sendable {
        /// The first kept photo: it gets the others' favorite and albums. nil: the person keeps none of the group.
        let keep: String?
        let alsoKeep: [String]
        /// localIdentifiers to delete.
        let remove: [String]
    }

    let id = UUID()
    /// "duplicates" or "similar", or "person" (Remove a Person: exactly the photos ticked, nothing kept).
    let kind: String
    let groupIDs: [String]
    let items: [Item]
    let removePhotos: Int, removeVideos: Int
    let keepPhotos: Int, keepVideos: Int
    /// Favorites among the photos to delete.
    let removeFavorites: Int
    /// Groups whose kept photo isn't a favorite but a deleted copy is: the kept photo becomes a favorite.
    let favoritesMoved: Int
    /// Favorites deleted with nothing to move to (Keep None).
    let favoritesLost: Int
    /// Groups where the person keeps none.
    let keepNoneGroups: Int
    /// Copies left alone because one is RAW and the kept one isn't, or the other way round (never mixed, as the Mac).
    let rawLeft: Int
    /// Photos the list had that Photos no longer has (left out of the plan).
    let missing: Int

    var removeIDs: [String] { items.flatMap(\.remove) }
    var removeCount: Int { removePhotos + removeVideos }
    var keepCount: Int { keepPhotos + keepVideos }
}

/// A group of copies and the person's choice of what to keep, as the screen has it.
struct MergeChoice: Sendable {
    let groupID: String
    let ids: [String]
    let keep: String?
    let alsoKeep: [String]
}

@MainActor
enum ConfirmedDelete {

    /// The plan for these groups, from Photos as it is now. Reads only (off the main thread: a few hundred groups take
    /// a moment, Merge All on thousands a few seconds).
    nonisolated static func plan(_ choices: [MergeChoice], kind: String) async -> DeletePlan {
        await Task.detached(priority: .userInitiated) { makePlan(choices, kind: kind) }.value
    }

    nonisolated private static func makePlan(_ choices: [MergeChoice], kind: String) -> DeletePlan {
        let now = fetch(choices.flatMap(\.ids))
        var items: [DeletePlan.Item] = [], groupIDs: [String] = []
        var rp = 0, rv = 0, kp = 0, kv = 0, rf = 0, moved = 0, lost = 0, none = 0, raw = 0, missing = 0
        for c in choices {
            let present = c.ids.filter { now[$0] != nil }
            missing += c.ids.count - present.count
            let kept = ([c.keep].compactMap { $0 } + c.alsoKeep).filter { now[$0] != nil }
            // A kept photo that's gone from Photos: nothing of its group is deleted (the Mac's rule).
            if let k = c.keep, now[k] == nil { continue }
            var remove = present.filter { !kept.contains($0) }
            if let k = c.keep, let ka = now[k] {
                let keepRaw = isRaw(ka)
                let mixed = remove.filter { now[$0].map(isRaw) != keepRaw }
                raw += mixed.count
                remove.removeAll { mixed.contains($0) }
            }
            guard !remove.isEmpty else { continue }
            let removed = remove.compactMap { now[$0] }
            rp += removed.filter { $0.mediaType != .video }.count
            rv += removed.filter { $0.mediaType == .video }.count
            let keptAssets = kept.compactMap { now[$0] }
            kp += keptAssets.filter { $0.mediaType != .video }.count
            kv += keptAssets.filter { $0.mediaType == .video }.count
            let favs = removed.filter(\.isFavorite).count
            rf += favs
            if let k = c.keep, let ka = now[k] {
                if favs > 0, !ka.isFavorite { moved += 1 }
            } else {
                none += 1
                lost += favs
            }
            items.append(.init(keep: c.keep, alsoKeep: c.alsoKeep, remove: remove))
            groupIDs.append(c.groupID)
        }
        return DeletePlan(kind: kind, groupIDs: groupIDs, items: items, removePhotos: rp, removeVideos: rv,
                          keepPhotos: kp, keepVideos: kv, removeFavorites: rf, favoritesMoved: moved, favoritesLost: lost,
                          keepNoneGroups: none, rawLeft: raw, missing: missing)
    }

    /// Remove a Person's plan: exactly these photos (the ticks on the review screen), nothing kept, no keeper logic,
    /// no favorites or albums moved. One item, so iOS asks once. Reads only.
    nonisolated static func plan(photos localIds: [String]) async -> DeletePlan {
        await Task.detached(priority: .userInitiated) { () -> DeletePlan in
            let ids = Array(NSOrderedSet(array: localIds)) as! [String]
            let now = fetch(ids)
            let remove = ids.filter { now[$0] != nil }
            let gone = remove.compactMap { now[$0] }
            let favs = gone.filter(\.isFavorite).count
            return DeletePlan(kind: "person", groupIDs: [], items: remove.isEmpty ? [] : [.init(keep: nil, alsoKeep: [], remove: remove)],
                              removePhotos: gone.filter { $0.mediaType != .video }.count, removeVideos: gone.filter { $0.mediaType == .video }.count,
                              keepPhotos: 0, keepVideos: 0, removeFavorites: favs, favoritesMoved: 0, favoritesLost: favs,
                              keepNoneGroups: 0, rawLeft: 0, missing: ids.count - remove.count)
        }.value
    }

    struct Outcome: Sendable {
        /// localIdentifiers Photos really deleted.
        var deleted: [String] = []
        var favoritesMoved = 0
        var albumAdds = 0
        /// The person cancelled iOS's own prompt.
        var cancelled = false
        /// Something in the plan changed in Photos before it ran: that batch and the rest were left alone.
        var changed = false
        var notConfirmed = false
        var error: String?
    }

    /// Deletes exactly the photos of a plan the person confirmed with a tap in esoji's dialog. iOS asks once per batch
    /// of 400 groups (as the Mac batches); a batch that's cancelled or fails stops the rest, and what really was
    /// deleted is reported. Before deleting, each kept photo gets the others' favorite and regular albums.
    static func perform(_ plan: DeletePlan, confirmation: HumanDeleteConfirmation) async -> Outcome {
        var out = Outcome()
        // Spends the confirmation: it must name exactly this plan's photos, be fresh, and not have been used before.
        guard confirmation.redeem(plan) else { out.notConfirmed = true; return out }
        for start in stride(from: 0, to: plan.items.count, by: 400) {
            let batch = Array(plan.items[start..<min(start + 400, plan.items.count)])
            let listed = batch.flatMap(\.remove)
            // Photos as they are now: every photo the dialog counted must still be there, and every kept one.
            let now = fetch(listed + batch.compactMap(\.keep))
            guard listed.allSatisfy({ now[$0] != nil }), batch.allSatisfy({ $0.keep.map { now[$0] != nil } ?? true }) else {
                out.changed = true
                break
            }
            var hearts: [PHAsset] = [], albums: [(PHAssetCollection, PHAsset)] = []
            for item in batch {
                guard let k = item.keep.flatMap({ now[$0] }) else { continue }
                let gone = item.remove.compactMap { now[$0] }
                if !k.isFavorite, gone.contains(where: \.isFavorite) { hearts.append(k) }
                var add: [String: PHAssetCollection] = [:]
                for a in gone {
                    PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
                        if c.assetCollectionSubtype == .albumRegular, c.canPerform(.addContent) { add[c.localIdentifier] = c }
                    }
                }
                PHAssetCollection.fetchAssetCollectionsContaining(k, with: .album, options: nil).enumerateObjects { c, _, _ in
                    add.removeValue(forKey: c.localIdentifier)
                }
                albums += add.values.map { ($0, k) }
            }
            let doomed = listed.compactMap { now[$0] }
            // What the dialog counted is what goes: never more, never fewer.
            guard doomed.count == listed.count else { out.changed = true; break }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for k in hearts { PHAssetChangeRequest(for: k).isFavorite = true }
                    for (album, k) in albums { PHAssetCollectionChangeRequest(for: album)?.addAssets([k] as NSArray) }
                    PHAssetChangeRequest.deleteAssets(doomed as NSArray)
                }
                out.deleted += listed
                out.favoritesMoved += hearts.count
                out.albumAdds += albums.count
            } catch {
                let e = error as NSError
                if e.code == PHPhotosError.userCancelled.rawValue { out.cancelled = true } else { out.error = error.localizedDescription }
                break
            }
        }
        assert(out.deleted.count <= plan.removeCount)
        assert(out.cancelled || out.changed || out.error != nil || out.deleted.count == plan.removeCount,
               "deleted \(out.deleted.count), the dialog said \(plan.removeCount)")
        return out
    }

    nonisolated private static func fetch(_ ids: [String]) -> [String: PHAsset] {
        var out: [String: PHAsset] = [:]
        for i in stride(from: 0, to: ids.count, by: 1000) {
            PHAsset.fetchAssets(withLocalIdentifiers: Array(ids[i..<min(i + 1000, ids.count)]), options: nil)
                .enumerateObjects { a, _, _ in out[a.localIdentifier] = a }
        }
        return out
    }

    /// The original is a RAW file (a RAW+JPEG pair stored as one photo counts as RAW too), asked of Photos, not the
    /// index, so an out-of-date index can't get it wrong (the Mac's PhotoLibrary.isRaw).
    nonisolated static func isRaw(_ a: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: a).contains { r in
            (r.type == .photo || r.type == .alternatePhoto) && (UTType(r.uniformTypeIdentifier)?.conforms(to: .rawImage) == true)
        }
    }
}
