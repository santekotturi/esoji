import SwiftUI

/// What the plan is, and what it left out and why. Sits above the review grid.
struct PlanHeader: View {
    @Environment(AppState.self) private var state
    let plan: Plan

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if plan.kind == .album {
                let target = state.targetAlbum(plan)
                Button { state.select(target?.albumLocalID.map { Source.photosAlbum($0) } ?? .albums) } label: {
                    Label(target.map { $0.title } ?? "Suggested Albums", systemImage: "chevron.left")
                }
                    .buttonStyle(.borderless)
                    .font(.callout)
            }
            HStack(spacing: 8) {
                Image(systemName: plan.kind == .album ? "rectangle.stack.badge.plus" : "heart.circle.fill")
                    .font(.title2)
                    .foregroundStyle(plan.kind == .album ? Color.accentColor : .pink)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.planTitle(plan)).font(.title3.weight(.semibold))
                    Text(plan.kind == .album ? (state.targetAlbum(plan) != nil ? "Photos to add to your album in Photos" : "New album in the esoji folder") : "Favorites to add (they sync to all your devices)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                StatusBadge(status: plan.status)
            }
            if let s = plan.summary, !s.isEmpty {
                Text(s).font(.callout)
            }
            if !plan.leftOut.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Left out").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(plan.leftOut, id: \.self) { l in
                        Text("· \(l.count.map { "\($0) " } ?? "")\(l.reason)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if plan.status == .proposed {
                Text("Least confident first. Click a photo to untick it; hover for why it was picked.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
    }
}

/// Review actions and the number of photos that will be applied.
struct PlanBar: View {
    @Environment(AppState.self) private var state
    let plan: Plan

    var body: some View {
        let kept = plan.items.count - plan.items.filter { state.unticked.contains($0.uuid) }.count
        GridActionBar(title: plan.kind == .album ? "\(kept) of \(plan.items.count) photos" : "\(kept) favorites", subtitle: state.planError ?? caption, detailIsError: state.planError != nil) {
            switch plan.status {
            case .proposed:
                Button("Discard", role: .destructive) { state.discard(plan) }
                    .buttonStyle(.bordered)
                Button {
                    state.apply(plan)
                } label: {
                    if state.applying { ProgressView().controlSize(.small) }
                    else { Label(plan.kind == .album ? (state.targetAlbum(plan) != nil ? "Add to Album" : "Create Album") : "Add to Favorites", systemImage: plan.kind == .album ? "plus" : "heart.fill") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.applying || kept == 0)
                .keyboardShortcut(.return, modifiers: [.command])
            case .applied:
                Button {
                    state.undo(plan)
                } label: {
                    Label("Undo", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .disabled(state.applying)
            case .undone, .discarded:
                EmptyView()
            }
        }
    }

    private var caption: String {
        switch plan.status {
        case .proposed: "Review, then apply. Nothing changes in Photos until you do."
        case .applied: "Applied to Photos. Undo restores exactly what was there before."
        case .undone: "Undone. Photos is back as it was."
        case .discarded: ""
        }
    }
}

/// Lets a ternary pick between two different button styles.
struct AnyButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}


/// Actions for the selected photos.
struct SelectionBar: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let n = state.selection.count
        let unhearted = state.shown.filter { state.selection.contains($0.uuid) && !$0.favorite }.count
        GridActionBar(title: "\(n) selected") {
            Button("Clear") { state.selection = [] }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
            Button {
                state.heartSelection()
            } label: {
                if state.applying { ProgressView().controlSize(.small) }
                else { Label(unhearted == n ? "Favorite" : "Favorite \(unhearted)", systemImage: "heart.fill") }
            }
            .buttonStyle(.borderedProminent)
            .disabled(unhearted == 0 || state.applying)
            .help("Favorites sync to all your devices. You can undo right after.")
            Button { state.hidePhotos(Array(state.selection)) } label: {
                Label("Hide", systemImage: "eye.slash")
            }
            .buttonStyle(.bordered)
            .help("Moves them to Photos' Hidden album and out of esoji. You can undo right after.")
            Button(role: .destructive) { state.pendingDelete = Array(state.selection) } label: {
                Label("Delete…", systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .disabled(state.deleting)
            .help("Asks first. Deleted items stay in Recently Deleted in Photos for 30 days.")
        }
    }
}

/// After hearting a selection: what happened, with Undo.
struct ToastBar: View {
    @Environment(AppState.self) private var state
    let toast: AppState.Toast

    var docked = false

    var body: some View {
        if docked {
            GridActionBar(title: toast.text) {
                actions.buttonStyle(.bordered)
            }
        } else {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    Label(toast.text, systemImage: toast.planID == nil ? "checkmark" : "heart.fill")
                        .font(.headline)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                    actions.buttonStyle(.glass).controlSize(.large)
                }
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if toast.planID != nil || toast.unhide != nil {
            Button { state.undoToast() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .disabled(state.applying)
        }
        Button("Dismiss", systemImage: "xmark") { state.toast = nil }
            .labelStyle(.iconOnly)
    }
}
