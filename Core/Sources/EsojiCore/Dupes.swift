import Foundation

/// Duplicate groups, like Merge Duplicates on iOS, with the one to keep suggested (taste/dupes.py). This only finds
/// and suggests: deleting is the app's, after the person confirms, and Photos keeps Recently Deleted for 30 days.
///
/// duplicates: the same picture saved more than once: both photos or both videos, not two frames of one burst, and
/// visually identical (similarity >= 0.999) within a near-duplicate group. Every photo in a set of copies is a copy of
/// every other. (Frames of a burst and shots a second apart sit at 0.985 to 0.998 on a real library, saved copies at
/// 0.999 and up.) similar: bursts and retakes, the near-duplicate groups that aren't exact copies. RAW files are only
/// ever grouped with other RAW files.
public enum Dupes {
    public static let copySim: Float = 0.999
    public static let dismissed = "dupes:not-duplicates"

    public struct Group: Sendable, Equatable {
        public let uuids: [String]; public let keep: String; public let kind: String; public let created: Double?
        /// Photos that can go if the suggested keeper is kept.
        public var extras: Int { uuids.count - 1 }
    }

    /// Both kinds at once (the phone's Duplicates and Similar Shots share one pass over the index).
    public struct Both: Sendable {
        public var duplicates: [Group]
        public var similar: [Group]
    }

    public struct Found: Sendable {
        public var groups: [Group]
        public var duplicates = 0, duplicateExtras = 0, similar = 0, similarExtras = 0
    }

    struct R { let uuid: String; let created: Double?; let width, height, kind, dupGroup, favorite: Int?; let suggest, taste, aesthetic: Double?; let fileType, burst: String? }

    /// Hearted first, then the largest file (for copies) or the best shot.
    static func keeperKey(_ r: R, exact: Bool) -> (Int, Int, Double, Int) {
        let best = r.suggest ?? r.taste ?? (r.aesthetic ?? 0)
        let pixels = (r.width ?? 0) * (r.height ?? 0)
        return (r.favorite ?? 0, exact ? pixels : 0, best, pixels)
    }

    public static func find(_ store: IndexStore, kind: String = "duplicates", limit: Int = 3000) throws -> Found {
        let b = try both(store)
        let (dup, sim) = (b.duplicates, b.similar)
        let groups = kind == "duplicates" ? dup : sim
        return Found(groups: Array(groups.prefix(limit)), duplicates: dup.count, duplicateExtras: dup.reduce(0) { $0 + $1.extras },
                     similar: sim.count, similarExtras: sim.reduce(0) { $0 + $1.extras })
    }

    /// Every group of both kinds, newest first, as `find` returns them (same rules, same order).
    public static func both(_ store: IndexStore) throws -> Both {
        var rows: [R] = []
        try store.db.each("""
            SELECT uuid, created, width, height, kind, dup_group, favorite, suggest, taste, aesthetic, file_type, burst
            FROM assets WHERE is_screenshot = 0 ORDER BY created DESC
            """) { c in
            rows.append(R(uuid: c.string(0) ?? "", created: c.double(1), width: c.int(2), height: c.int(3), kind: c.int(4),
                          dupGroup: c.int(5), favorite: c.int(6), suggest: c.double(7), taste: c.double(8), aesthetic: c.double(9), fileType: c.string(10),
                          burst: c.string(11)))
        }
        var dismissedIDs = Set<String>()
        try store.db.each("SELECT uuid FROM feedback WHERE context = ?", [dismissed]) { c in if let u = c.string(0) { dismissedIDs.insert(u) } }
        // Only photos in a near-duplicate group are ever compared, so only their vectors are loaded (a fraction of the
        // library's, which a phone has no memory to hold twice).
        var seen = Set<String>()
        let mat = try store.loadVectors(rows.filter { $0.dupGroup != nil }.map(\.uuid).filter { seen.insert($0).inserted })
        var pos: [String: Int] = [:]
        for (i, u) in mat.ids.enumerated() { pos[u] = i }

        // RAW and non-RAW are kept apart: a RAW is never a "copy" of its JPEG
        struct Key: Hashable { let group: Int; let raw: Bool }
        var byGroup: [Key: [R]] = [:], keyOrder: [Key] = []
        for r in rows {
            guard let g = r.dupGroup, pos[r.uuid] != nil else { continue }
            let k = Key(group: g, raw: r.fileType == "raw")
            if byGroup[k] == nil { keyOrder.append(k) }
            byGroup[k, default: []].append(r)
        }
        var exactGroups: [[R]] = [], similarGroups: [[R]] = []
        for key in keyOrder {
            var g = byGroup[key]!
            guard g.count >= 2 else { continue }
            g = g.enumerated().sorted { ($0.element.created ?? 0, $0.offset) < ($1.element.created ?? 0, $1.offset) }.map(\.element)
            let M = mat.rows(g.map { pos[$0.uuid]! })
            // Sets of copies inside this group. A photo joins a set only when it is a copy of every photo already in
            // it (first fit, in time order): linking pair by pair would let two frames of one burst, or two merely
            // similar shots, end up in one set through a third photo that is a copy of both.
            let S = (0..<g.count).map { M.dot(M.row($0)) }
            func copies(_ i: Int, _ j: Int) -> Bool {
                let a = g[i], b = g[j]
                // A photo is never a copy of a video, and two frames of one burst are different pictures.
                let oneBurst = a.burst != nil && a.burst == b.burst
                return a.kind == b.kind && !oneBurst && S[i][j] >= copySim
            }
            var clusters: [[Int]] = []
            for i in 0..<g.count {
                if let k = clusters.firstIndex(where: { $0.allSatisfy { copies(i, $0) } }) { clusters[k].append(i) }
                else { clusters.append([i]) }
            }
            let sets = clusters.map { $0.map { g[$0] } }
            for members in sets where members.count > 1 { exactGroups.append(members) }
            // the whole near-duplicate group is a "similar shots" set when it's more than one exact set
            if sets.count > 1 && g.allSatisfy({ $0.kind == g[0].kind }) { similarGroups.append(g) }
        }

        func pack(_ groups: [[R]], exact: Bool) -> [Group] {
            var out: [Group] = []
            for g in groups {
                let us = g.map(\.uuid)
                if us.allSatisfy(dismissedIDs.contains) { continue }
                // max(): the first of equal keys
                var keep = g[0]
                for r in g.dropFirst() where keeperKey(r, exact: exact) > keeperKey(keep, exact: exact) { keep = r }
                out.append(Group(uuids: us, keep: keep.uuid, kind: exact ? "duplicates" : "similar", created: g[0].created))
            }
            return out.enumerated().sorted { a, b in
                let x = -(a.element.created ?? 0), y = -(b.element.created ?? 0)
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }
        return Both(duplicates: pack(exactGroups, exact: true), similar: pack(similarGroups, exact: false))
    }

    /// "Not duplicates": this group won't be offered again (a feedback row per photo; nothing changes in Photos).
    public static func dismiss(_ store: IndexStore, _ uuids: [String]) throws {
        try store.db.transaction {
            for u in uuids {
                try store.db.run("INSERT INTO feedback(uuid, context, signal, created) VALUES (?, ?, 1, strftime('%s','now'))", u, dismissed)
            }
        }
    }
}
