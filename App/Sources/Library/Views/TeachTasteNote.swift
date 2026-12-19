import SwiftUI

/// A small note under the Suggested Hearts title while esoji knows little of your eye: fewer than 50 hearts, or hearts
/// mostly of people (then the keeper score learns "people" more than "a good shot", and suggestions lean that way).
/// This or That teaches it faster: each pick is two takes of the same moment, so only the shot itself differs.
/// The × hides it for good.
struct TeachTasteNote: View {
    @Environment(AppState.self) private var state
    @AppStorage("TeachTasteNoteDismissed") private var dismissed = false
    @State private var mix: (hearts: Int, peopleShare: Double)?

    static let fewHearts = 50
    static let mostlyPeople = 0.6

    var body: some View {
        Group {
            if !dismissed, let mix, let text = Self.text(hearts: mix.hearts, peopleShare: mix.peopleShare) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "rectangle.on.rectangle.angled").foregroundStyle(.pink)
                    Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Play This or That") { state.startThisOrThat() }
                        .buttonStyle(.glass).controlSize(.small)
                    Button { dismissed = true } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary)
                        .help("Don't show this again")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
                .padding(.horizontal, 20)
            }
        }
        .task(id: state.stats.hearts) { mix = state.heartsMix() }
    }

    /// What the note says, or nil when it isn't needed.
    static func text(hearts: Int, peopleShare: Double) -> String? {
        if hearts == 0 {
            return "No favorites yet, so these go by how well made each photo is. A few rounds of This or That teach esoji your eye."
        }
        if hearts < fewHearts {
            return "esoji has \(hearts) \(hearts == 1 ? "favorite" : "favorites") to learn your eye from. A few rounds of This or That teach it faster."
        }
        if peopleShare > mostlyPeople {
            return "Most of your favorites have people in them, so suggestions lean that way. This or That teaches esoji what makes a good shot."
        }
        return nil
    }
}
