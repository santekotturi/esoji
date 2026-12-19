import SwiftUI

/// The glass buttons at the top right of a screen (docs/iphone-design.md): Library's filter beside Select, and
/// Suggested Favorites' lens menu (the deck's … button, and the lens button of its See All grid).

/// Library's filter, as Photos' Sort and Filter button: three decreasing lines; when a filter is on, the filter's own
/// icon, white in a filled, tinted circle. The menu lists the filters with a checkmark on the current one.
struct LibraryFilterMenu: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        Menu {
            // Toggles, not an inline picker: a picker inside the section hides the section's "Filter" title.
            Section("Filter") {
                ForEach(LibraryFilter.allCases) { f in
                    Toggle(isOn: Binding(get: { library.filter == f }, set: { if $0 { library.filter = f } })) {
                        Label(f.menuTitle, systemImage: f.icon)
                    }
                }
            }
            if library.filter != .all {
                Section {
                    Button { library.filter = .all } label: { Label("Remove Filter", systemImage: "minus.circle") }
                }
            }
        } label: {
            if library.filter == .all {
                Label("Filter", systemImage: "line.3.horizontal.decrease").labelStyle(.iconOnly)
            } else {
                // As Photos: the filter's icon, white in a filled tinted circle, inside the glass button.
                Image(systemName: library.filter.icon + ".circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .font(.system(size: 28))
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel(library.filter == .all ? "Filter" : "Filtered by \(library.filter.title)")
    }
}

/// Suggested Favorites' controls in one menu, opening down from the top: the lenses and your own words first (the most
/// used, nearest the button), then what it's based on, the Taste Machine, and at the far end what the list is, in
/// words. As the deck's … button (style .more) it shows an ellipsis; in See All, the current lens's icon, spinning
/// while suggestions load. Either way a change rebuilds the deck (SuggestedModel.onSettingsChanged).
struct LensMenu: View {
    enum Style { case lens, more }
    var style: Style = .lens
    /// The deck's top card's moment (how many photos, and how to open it): See This Moment comes first.
    var moment: (size: Int, open: () -> Void)?
    @Environment(AppModel.self) private var app
    @Environment(LibraryModel.self) private var library
    @State private var model = SuggestedModel.shared
    @State private var taste = TasteModel.shared

    var body: some View {
        Menu {
            if let moment {
                Section {
                    Button(action: moment.open) {
                        Label("See This Moment", systemImage: "square.grid.3x3")
                        Text("\(moment.size.formatted()) photos to choose from")
                    }
                }
            }
            if taste.basedOnTitle == nil {
                Section {
                    Picker("Lens", selection: Binding(get: { model.prompt == nil ? model.lens : "" }, set: { model.setLens($0) })) {
                        ForEach(SuggestedModel.lenses, id: \.id) { l in Label(l.title, systemImage: l.icon).tag(l.id) }
                    }
                    .pickerStyle(.inline)
                    Button {
                        model.wordsDraft = model.prompt ?? ""
                        model.askingWords = true
                    } label: {
                        Label(model.prompt.map { "Your Words: “\($0)”" } ?? "Your Words…", systemImage: "text.cursor")
                    }
                }
            }
            Picker(selection: Binding(get: { taste.basis }, set: { model.setBasedOn($0) })) {
                Label("Your Favorites", systemImage: "heart").tag("hearts")
                if !taste.saved.isEmpty {
                    Section("Sets") {
                        ForEach(taste.saved, id: \.id) { s in Text(s.name).tag("set:\(s.id)") }
                    }
                }
                if !library.albums.isEmpty {
                    Section("Albums") {
                        ForEach(library.albums) { a in Text(a.title).tag("album:\(a.id)") }
                    }
                }
            } label: {
                Label("Based On", systemImage: "square.stack.3d.up")
                Text(taste.basedOnTitle ?? "Your Favorites")
            }
            .pickerStyle(.menu)
            Section {
                Button { taste.playing = true } label: {
                    Label("Taste Machine", systemImage: "rectangle.on.rectangle.angled")
                    if app.counts.pairs > 0 { Text("\(app.counts.pairs.formatted()) picks so far") }
                }
            }
            Section {
                Text(explanation.ranked)
                Text(explanation.scope)
            }
        } label: {
            if style == .more {
                Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
            } else if model.loading {
                ProgressView()
            } else {
                Label(LensMenu.title(model: model, taste: taste), systemImage: icon).labelStyle(.iconOnly)
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel(style == .more ? "Lens and more" : "Suggestions")
        .accessibilityValue(LensMenu.title(model: model, taste: taste))
    }

    /// What's showing: the lens, your words, or "Like “Set”".
    @MainActor
    static func title(model: SuggestedModel, taste: TasteModel) -> String {
        if let b = taste.basedOnTitle { return "Like \(b)" }
        return model.lensTitle
    }

    private var icon: String {
        if taste.basedOnTitle != nil { return "square.stack.3d.up" }
        if model.prompt != nil { return "text.cursor" }
        return SuggestedModel.lenses.first { $0.id == model.lens }?.icon ?? "heart"
    }

    /// What the list is (the line that was under the chips), in two short rows so a menu doesn't truncate it.
    private var explanation: (scope: String, ranked: String) {
        let scope = "Last 6 months · the best of each moment"
        if let b = taste.basedOnTitle { return (scope, "Ranked by how much each looks like \(b)") }
        return (scope, "Ranked by \(model.prompt == nil ? "the lens" : "your words")\(app.counts.hearts >= 5 ? " and by how your favorites stand out" : " and how well made each photo is")")
    }
}


/// "Your Words…" from the lens menu: the words take the place of the lens (the deck and See All both show it).
/// `active`: this screen is the one on top (the deck and See All can both be in the stack; only one asks).
struct YourWordsAlert: ViewModifier {
    var active = true
    @State private var model = SuggestedModel.shared

    func body(content: Content) -> some View {
        @Bindable var model = model
        content.alert("Describe What You Want", isPresented: Binding(get: { active && model.askingWords },
                                                                    set: { model.askingWords = $0 })) {
            TextField("A sunny day at the lake", text: $model.wordsDraft)
            Button("Suggest") { model.setPrompt(model.wordsDraft) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your own words take the place of the lens, like “golden light on the water” or “the kids laughing”.")
        }
    }
}
