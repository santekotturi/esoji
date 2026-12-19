import Photos
import SwiftUI

/// Remove a Person's review: every photo esoji thinks is this person, in the shared grid, in three sections (Just Them,
/// With Others, May Also Be Them). Wrong matches are expected, so ticking is quick: a tap ticks or unticks, a hold and
/// drag ticks or unticks a run of photos, a hold shows one large. Nothing changes until the person taps one of the two
/// buttons at the bottom:
///
/// - **Hide** (the primary, undoable): one plain confirmation with the exact count, then the ticked photos move to
///   Photos' Hidden album (PhotoActions.hide); iOS then asks to allow it with its own prompt (iOS 27 does, showing a
///   photo). Showing them again (Undo, Hidden by esoji) asks nothing.
///   esoji keeps a record of the batch (the index's hidden_batches) for Undo here and for Hidden by esoji later.
/// - **Delete…**: the same path as every delete on the phone: the plan for exactly the ticked photos
///   (CleanupModel.askToDeletePhotos → ConfirmedDelete.plan), esoji's confirmation with the counts
///   (DeleteConfirmationDialog: only its Delete button makes the HumanDeleteConfirmation), CleanupModel.merge →
///   ConfirmedDelete.perform, then iOS's own prompt; deleted photos stay in Recently Deleted for 30 days.
///
/// scripts/check-safety.sh (section 11) holds both to this screen.
struct PersonReviewScreen: View {
    let personID: String
    @Environment(AppModel.self) private var app
    @State private var review: PersonReview
    @State private var section = 0
    @State private var cleanup = CleanupModel.shared
    /// The Hide confirmation on screen, for exactly these photos.
    @State private var hidePlan: HidePlan?
    @State private var hiding = false
    /// The last hide, for Undo: what was hidden and the grids before it.
    @State private var lastHide: (ids: [String], assets: [PHAsset], snapshot: PersonReview.Snapshot)?
    @State private var notice: String?
    @State private var errorMessage: String?

    init(personID: String) {
        self.personID = personID
        _review = State(initialValue: PersonReview(personID: personID))
    }

    /// What the Hide confirmation counted: hiding hides exactly these.
    struct HidePlan: Identifiable {
        let id = UUID()
        let ids: [String]
        let photos: Int, videos: Int
    }

    var body: some View {
        content
            .navigationTitle("Their Photos")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(Subtitle(text: review.loaded && !review.gone ? tickedLine : nil))
            .safeAreaBar(edge: .top) { if review.loaded, !review.gone { picker } }
            .safeAreaBar(edge: .bottom) { if review.loaded, !review.gone { actionBar } }
            .overlay {
                if cleanup.preparing || cleanup.busy || hiding {
                    ProgressView(hiding ? "Hiding…" : cleanup.preparing ? "Checking the photos…" : "Waiting for Photos…")
                        .padding(20).glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
            }
            .overlay(alignment: .bottom) { CleanupMessage() }
            .alert(hidePlan.map { "Hide \(DeleteConfirmationDialog.things(photos: $0.photos, videos: $0.videos))?" } ?? "",
                   isPresented: Binding(get: { hidePlan != nil }, set: { if !$0 { hidePlan = nil } }),
                   presenting: hidePlan) { p in
                Button("Hide \(DeleteConfirmationDialog.things(photos: p.photos, videos: p.videos, capitalized: true))") {
                    hidePlan = nil
                    Task { await hideConfirmed(p) }
                }
                Button("Cancel", role: .cancel) { hidePlan = nil }
            } message: { _ in
                Text("They move to Hidden in Photos; iOS asks you to allow it. You can bring them back: Undo here, or later in Photos › Hidden.")
            }
            .alert("Couldn't Change the Photos", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .modifier(DeleteConfirmationDialog(plan: cleanup.confirmation(for: "person"),
                                               confirmed: { plan, ok in cleanup.merge(plan, confirmation: ok) },
                                               refused: { cleanup.refused() }))
            .task { await review.load() }
            .onAppear { cleanup.message = nil }
    }

    @ViewBuilder private var content: some View {
        if !review.loaded {
            ProgressView()
        } else if review.gone {
            ContentUnavailableView("This Group Changed", systemImage: "person.crop.circle.badge.questionmark",
                                   description: Text("esoji found more faces since you opened it. Go back and choose again."))
        } else {
            let s = review.sections[section]
            VStack(spacing: 0) {
                Text(s.hint)
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                GalleryGrid(model: s.model)
                    .id(s.id)
                    .overlay {
                        if s.model.list.count == 0 {
                            ContentUnavailableView(s.id == 2 ? "No One Else Looks Like Them" : "None", systemImage: "photo.on.rectangle")
                        }
                    }
                    .onAppear { s.model.allActions = { ids in tickActions(s.model, ids) } }
                    .fullScreenCover(isPresented: Binding(get: { s.model.viewerIndex != nil }, set: { if !$0 { s.model.viewerIndex = nil } })) {
                        ViewerView(model: s.model)
                    }
            }
        }
    }

    /// The long-press menu (and the large preview with it): tick or untick.
    private func tickActions(_ m: GalleryModel, _ ids: [String]) -> [GalleryAction] {
        let on = !ids.allSatisfy(m.selected.contains)
        return [GalleryAction(id: "tick", title: on ? "Tick" : "Untick", icon: on ? "checkmark.circle" : "circle") { ids in
            if on { m.selected.formUnion(ids) } else { m.selected.subtract(ids) }
            m.grid?.refreshVisible()
        }]
    }

    private var picker: some View {
        Picker("Section", selection: $section) {
            ForEach(review.sections) { s in Text("\(s.title) \(s.model.list.count.formatted())").tag(s.id) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var tickedLine: String {
        let c = review.tickedCounts
        if c.photos + c.videos == 0 { return "Nothing ticked" }
        return DeleteConfirmationDialog.things(photos: c.photos, videos: c.videos) + " ticked"
    }

    /// Hide (primary, glass) and Delete… under the grid, with the count of what's ticked.
    private var actionBar: some View {
        let c = review.tickedCounts
        let n = c.photos + c.videos
        let busy = cleanup.busy || cleanup.preparing || hiding
        return VStack(spacing: 8) {
            Text(n == 0 ? "Tick the photos to hide or delete" : "\(DeleteConfirmationDialog.things(photos: c.photos, videos: c.videos)) ticked of \(review.total.formatted())")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .contentTransition(.numericText())
            GlassEffectContainer {
                HStack(spacing: 12) {
                    Button(role: .destructive) {
                        cleanup.askToDeletePhotos(review.ticked, from: "person")
                    } label: {
                        Label("Delete…", systemImage: "trash").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glass)
                    .disabled(n == 0 || busy)
                    Button {
                        hidePlan = HidePlan(ids: review.ticked, photos: c.photos, videos: c.videos)
                    } label: {
                        Label("Hide", systemImage: "eye.slash").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(n == 0 || busy)
                }
            }
            if let notice {
                HideNotice(text: notice, undo: lastHide == nil ? nil : { Task { await undoHide() } }) { self.notice = nil }
            } else {
                Text("Hiding can be undone. Deleting asks you, then iOS; deleted photos stay in Recently Deleted for 30 days.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    // MARK: Hide, Undo

    /// Only from the Hide confirmation's button: exactly the photos it counted go to Photos' Hidden album, then esoji
    /// records the batch so it can be shown again.
    private func hideConfirmed(_ p: HidePlan) async {
        guard !hiding else { return }
        hiding = true
        defer { hiding = false }
        let assets = PhotoSource.assets(p.ids)
        do {
            let n = try await PhotoActions.hide(assets)
            let hidden = assets.map(\.localIdentifier)
            let videos = assets.filter { $0.mediaType == .video }.count
            try? await app.index?.recordHidden(hidden, photos: assets.count - videos, videos: videos)
            let snap = review.take(Set(hidden))
            lastHide = (hidden, assets, snap)
            let left = p.ids.count - assets.count
            notice = "Hid \(n == 1 ? "1 photo" : "\(n.formatted()) photos"). They're in Hidden in Photos."
                + (left > 0 ? " \(left.formatted()) had left Photos and were left out." : "")
        } catch {
            errorMessage = "Photos didn't hide them: \(error.localizedDescription)"
        }
    }

    /// The notice's Undo: the photos just hidden come back, and the grids are as they were.
    private func undoHide() async {
        guard let last = lastHide else { return }
        do {
            let shown = try await PhotoActions.unhide(last.ids, held: last.assets)
            try? await app.index?.recordShown(shown)
            review.restore(last.snapshot)
            lastHide = nil
            notice = "Shown again. They're back in your library."
        } catch {
            errorMessage = "Photos didn't show them again: \(error.localizedDescription)"
        }
    }
}

/// The line under the buttons after a hide: what happened, and Undo (for 30 seconds; Hidden by esoji keeps the batch).
private struct HideNotice: View {
    let text: String
    let undo: (() -> Void)?
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(text).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
            if let undo {
                Button("Undo", action: undo).font(.subheadline.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
            }
        }
        .frame(maxWidth: .infinity)
        .onTapGesture { if undo == nil { dismiss() } }
        .task(id: text) {
            try? await Task.sleep(for: .seconds(undo == nil ? 4 : 30))
            withAnimation { dismiss() }
        }
    }
}
