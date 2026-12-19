import AppKit
import Photos
import SwiftUI

/// Duplicate cleanup, like Merge Duplicates on iOS: each group shows the copies, the one to keep is ticked
/// (click another to keep that instead), and Merge deletes the rest once macOS confirms (Merge All asks here first). Hearts and albums move
/// to the photo you keep. Deleted photos stay in Photos' Recently Deleted album for 30 days. ⌘-click the last ticked
/// copy to keep none: that group's copies all go, and the confirmation says so. Space (or a double-click) shows the
/// copy under the pointer full size; the arrow keys move between the group's copies, Space or Esc closes.
struct DuplicatesView: View {
    @Environment(AppState.self) private var state
    @State private var pending: [DupGroup]?
    @State private var focused: DupFocus?          // the copy under the pointer (or the last one clicked)
    @State private var preview: DupFocus?          // the copy shown full size
    @State private var keys: Any?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Color.clear.frame(height: 50)                      // room under the floating switch
                ScreenIntro(icon: "square.on.square", title: state.dupKind == "duplicates" ? "Duplicates" : "Similar Shots",
                            detail: state.dupKind == "duplicates"
                                ? "The same picture saved more than once. The ticked one is kept: favorites first, then the largest. ⌘-click to keep more than one, or none. Space shows a copy full size. RAW and JPEG are never mixed."
                                : "Bursts and retakes of the same moment. The ticked one is your best shot; click another to keep it instead, ⌘-click to keep several or none. Space shows a shot full size.")
                if state.dupFilter != nil {
                    HStack {
                        Label("Only the new ones from Morning esoji", systemImage: "sun.horizon").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Show All") { state.showAllDuplicates() }.controlSize(.small)
                    }
                    .padding(.horizontal, 20)
                }
                if let m = state.dupMessage {
                    Text(m).font(.callout).foregroundStyle(.orange).padding(.horizontal, 20)
                }
                LazyVStack(spacing: 0) {
                    ForEach(state.dupGroups) { g in
                        DupGroupRow(group: g, focused: $focused, open: { preview = $0 }, confirm: { pending = [$0] })
                        Divider().padding(.leading, 20)
                    }
                }
                Color.clear.frame(height: 100)                     // room under the floating bar
            }
            .padding(.vertical, 12)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay(alignment: .top) {
            FloatingStrip {
                Picker("", selection: Binding(get: { state.dupKind }, set: { state.setDupKind($0) })) {
                    Text("Duplicates\(count("duplicates"))").tag("duplicates")
                    Text("Similar Shots\(count("similar"))").tag("similar")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .fixedSize()
        }
        .overlay {
            if state.dupLoading && state.dupGroups.isEmpty { ProgressView("Finding duplicates…") }
            else if !state.dupLoading && state.dupGroups.isEmpty {
                ContentUnavailableView(state.dupKind == "duplicates" ? "No duplicates" : "No similar shots",
                                       systemImage: "checkmark.circle",
                                       description: Text("Nothing left to clean up here."))
            }
        }
        .overlay(alignment: .bottom) {
            if let t = state.toast { ToastBar(toast: t).padding(.bottom, 18) }
            else if !state.dupGroups.isEmpty {
                FloatingBar(title: "\(state.dupGroups.count.formatted()) groups · \(state.removable(state.dupGroups).formatted()) can go",
                            subtitle: "Favorites and albums move to the photo you keep") {
                    if state.dupBusy { ProgressView().controlSize(.small) }
                    Button { pending = state.dupGroups } label: { Label("Merge All…", systemImage: "arrow.triangle.merge") }
                        .buttonStyle(.glassProminent)
                        .disabled(state.dupBusy)
                }
            }
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            let p = pending ?? []
            HumanConfirmation.deleteButton("Delete \(state.removable(p)) \(state.removable(p) == 1 ? "Photo" : "Photos")",
                                           uuids: Set(p.flatMap(\.toDelete))) { ok in
                state.merge(p, confirmation: ok)
                pending = nil
            } refused: {
                state.dupMessage = "Deleting needs a click with the mouse on Delete. Nothing was deleted."
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(confirmMessage)
        }
        .overlay {
            if let p = preview, let g = state.dupGroups.first(where: { $0.id == p.group }) {
                DupPreview(group: g, uuid: p.uuid, close: { preview = nil }, step: { step($0) })
            }
        }
        .animation(.smooth, value: state.dupGroups)
        .onAppear { HumanConfirmation.watchClicks(); watchKeys() }
        .onDisappear { if let keys { NSEvent.removeMonitor(keys) }; keys = nil; preview = nil }
    }

    private var confirmTitle: String {
        let g = pending ?? []
        if g.count == 1, g[0].keepsNone { return "Delete all \(g[0].uuids.count) copies?" }
        return "Merge \(g.count.formatted()) \(g.count == 1 ? "group" : "groups")?"
    }

    private var confirmMessage: String {
        let g = pending ?? []
        let none = g.filter(\.keepsNone).count
        let after = "macOS will ask you to confirm, and deleted photos stay in Recently Deleted in Photos for 30 days."
        if g.count == 1, none == 1 { return "No copy is ticked, so every copy in this group will be deleted. \(after)" }
        let lead = none == 0 ? "" : none == 1
            ? "1 group has no copy kept: all its copies will be deleted. "
            : "\(none) groups have no copy kept: all their copies will be deleted. "
        return lead + "esoji keeps the ticked photos in each group and deletes the others. Favorites and albums move to your first pick. " + after
    }

    /// Space opens the copy under the pointer full size (or closes it); while it's open the arrows move through its
    /// group and Esc closes. Not while you're typing.
    private func watchKeys() {
        guard keys == nil else { return }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard NSApp.keyWindow?.firstResponder as? NSText == nil, pending == nil, state.viewer == nil,
                  e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return e }
            switch e.keyCode {
            case 49:                                                    // Space
                if preview != nil { preview = nil; return nil }
                if let f = focused ?? state.dupGroups.first.map({ DupFocus(group: $0.id, uuid: $0.keep ?? $0.uuids[0]) }),
                   state.dupGroups.contains(where: { $0.id == f.group }) { preview = f; return nil }
                return e
            case 53 where preview != nil: preview = nil; return nil   // Esc
            case 123 where preview != nil: step(-1); return nil       // ←
            case 124 where preview != nil: step(1); return nil        // →
            default: return e
            }
        }
    }

    private func step(_ d: Int) {
        guard let p = preview, let g = state.dupGroups.first(where: { $0.id == p.group }),
              let i = g.uuids.firstIndex(of: p.uuid), g.uuids.indices.contains(i + d) else { return }
        preview = DupFocus(group: g.id, uuid: g.uuids[i + d])
        focused = preview
    }

    private func count(_ k: String) -> String {
        state.dupCounts[k].map { " (\($0.formatted()))" } ?? ""
    }
}

/// A copy in a duplicate group.
struct DupFocus: Equatable {
    let group: String
    let uuid: String
}

struct DupGroupRow: View {
    @Environment(AppState.self) private var state
    let group: DupGroup
    @Binding var focused: DupFocus?
    let open: (DupFocus) -> Void
    let confirm: (DupGroup) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let d = group.created {
                    Text(d.formatted(date: .abbreviated, time: .shortened)).font(.subheadline.weight(.medium))
                }
                Text("· \(group.uuids.count) \(group.kind == "duplicates" ? "copies" : "shots")")
                    .font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Not Duplicates") { state.notDuplicates(group) }
                    .buttonStyle(.glass).controlSize(.small)
                if group.keepsNone {
                    // Nothing kept: esoji's own dialog says every copy goes, before macOS asks too
                    Button(role: .destructive) { confirm(group) } label: { Label("Delete All…", systemImage: "trash") }
                        .buttonStyle(.glass).controlSize(.small)
                        .disabled(state.dupBusy)
                        .help("No copy is ticked: asks first, then deletes all \(group.uuids.count). They stay in Recently Deleted for 30 days.")
                } else {
                    // A mouse click here, then macOS's own "Allow esoji to delete…" dialog: no second dialog from esoji
                    HumanConfirmation.deleteButton(uuids: Set(group.toDelete)) { ok in
                        state.merge([group], confirmation: ok)
                    } refused: {
                        state.dupMessage = "Merging needs a click with the mouse. Nothing was deleted."
                    } label: { Label("Merge", systemImage: "arrow.triangle.merge") }
                        .buttonStyle(.glass).controlSize(.small)
                        .disabled(state.dupBusy || group.toDelete.isEmpty)
                        .help("Deletes the unticked \(group.toDelete.count == 1 ? "copy" : "copies") after macOS asks you to confirm. They stay in Recently Deleted for 30 days.")
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(group.uuids, id: \.self) { u in
                        let here = DupFocus(group: group.id, uuid: u)
                        DupThumb(uuid: u, keep: group.kept(u), focused: focused == here) { adding in
                            focused = here
                            state.chooseKeeper(group, u, adding: adding)
                        } open: {
                            focused = here
                            open(here)
                        } keepNone: {
                            state.keepNone(group)
                        }
                        .onHover { if $0 { focused = here } }
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

private struct DupThumb: View {
    @Environment(AppState.self) private var state
    let uuid: String
    let keep: Bool
    let focused: Bool
    let action: (_ adding: Bool) -> Void
    let open: () -> Void
    let keepNone: () -> Void
    @State private var image: NSImage?

    var body: some View {
        Color.clear
            .frame(width: 150, height: 150)
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipShape(.rect(cornerRadius: 8))
            .opacity(keep ? 1 : 0.55)
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(keep ? Color.accentColor : .clear, lineWidth: 3)
            }
            .overlay(alignment: .topLeading) {
                Image(systemName: keep ? "checkmark.circle.fill" : "trash.circle.fill")
                    .font(.title3)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, keep ? Color.accentColor : .red.opacity(0.8))
                    .padding(6)
            }
            .overlay(alignment: .bottom) {
                if keep {
                    Text("Keep").font(.caption2.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 2)
                        .glassEffect(.regular, in: .capsule).padding(6)
                }
            }
            .overlay {
                if focused && !keep { RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.6), lineWidth: 1.5) }
            }
            .contentShape(.rect)
            // a double-click opens it full size; a single click (⌘ or not) waits until it can't be one
            .gesture(TapGesture(count: 2).onEnded(open)
                .exclusively(before: TapGesture().modifiers(.command).onEnded { action(true) })
                .exclusively(before: TapGesture().onEnded { action(false) }))
            .help(keep ? "Kept · ⌘-click to stop keeping it · Space or double-click to see it full size"
                       : "Click to keep this one instead · ⌘-click to keep it too · Space or double-click to see it full size")
            .contextMenu {
                Button("Show Full Size") { open() }
                Button("Show in Photos") { PhotoLibrary.shared.showInPhotos(uuid) }
                Button("Keep None of These") { keepNone() }
                Divider()
                Button { state.hidePhotos([uuid]) } label: { Label("Hide", systemImage: "eye.slash") }
                    .help("Moves it to Photos' Hidden album and out of esoji. Undo is on the message that follows.")
            }
            .task(id: uuid) { image = await ThumbCache.shared.image(uuid, side: 300) }
    }
}

/// One copy full size, over the duplicates (Quick Look style): which copy it is, whether it's kept, its size and file
/// name, so you can choose before merging. ← → move through the group; Space, Esc or a click outside closes.
private struct DupPreview: View {
    @Environment(AppState.self) private var state
    let group: DupGroup
    let uuid: String
    let close: () -> Void
    let step: (Int) -> Void
    @State private var image: NSImage?
    @State private var detail = ""

    private var index: Int { group.uuids.firstIndex(of: uuid) ?? 0 }

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.88)).ignoresSafeArea().onTapGesture(perform: close)
            Group {
                if let image { Image(nsImage: image).resizable().scaledToFit() } else { ProgressView().controlSize(.large) }
            }
            .padding(.horizontal, 70).padding(.top, 70).padding(.bottom, 90)
            HStack {
                nav("chevron.left", -1)
                Spacer()
                nav("chevron.right", 1)
            }
            .padding(.horizontal, 16)
        }
        .overlay(alignment: .top) {
            HStack(spacing: 10) {
                Button(action: close) { Image(systemName: "xmark") }
                    .buttonStyle(.glass).controlSize(.large).help("Close (Space or Esc)")
                Spacer()
                Button { state.chooseKeeper(group, uuid, adding: false) } label: { Label("Keep Only This", systemImage: "checkmark.circle") }
                    .buttonStyle(.glass).controlSize(.large)
                    .disabled(group.keep == uuid && group.alsoKeep.isEmpty)
                Button { state.chooseKeeper(group, uuid, adding: true) } label: {
                    Label(group.kept(uuid) ? "Don't Keep" : "Keep This Too", systemImage: group.kept(uuid) ? "minus.circle" : "plus.circle")
                }
                .buttonStyle(.glass).controlSize(.large)
            }
            .padding(14)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 3) {
                Text("\(group.kind == "duplicates" ? "Copy" : "Shot") \(index + 1) of \(group.uuids.count) · \(group.kept(uuid) ? "Kept" : "Will be deleted")")
                    .font(.headline)
                    .foregroundStyle(group.kept(uuid) ? Color.primary : Color.red)
                if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 12))
            .padding(16)
        }
        .task(id: uuid) { await load() }
    }

    private func nav(_ icon: String, _ d: Int) -> some View {
        Button { step(d) } label: { Image(systemName: icon).font(.title2).frame(width: 30, height: 40) }
            .buttonStyle(.glass)
            .disabled(!group.uuids.indices.contains(index + d))
    }

    private func load() async {
        image = await ThumbCache.shared.image(uuid, side: 760)
        detail = ""
        if let a = PhotoLibrary.shared.asset(uuid) {
            var parts = ["\(a.pixelWidth) × \(a.pixelHeight)"]
            if let r = PHAssetResource.assetResources(for: a).first { parts.append(r.originalFilename) }
            if a.isFavorite { parts.append("Favorite") }
            detail = parts.joined(separator: " · ")
        }
        if let big = await PhotoLibrary.shared.large(uuid), !Task.isCancelled { image = big }
    }
}
