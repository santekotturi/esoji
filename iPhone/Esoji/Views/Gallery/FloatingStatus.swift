import SwiftUI

/// A compact glass card that floats under the top bar, over the grid, for what a screen needs to say right now (search's
/// "Understood" line and place notice, Suggested Favorites' progress, a set's summary): Maps' status capsule, instead
/// of a header row. The grid gets the card's height as extra room at its top, so at rest nothing is covered; as you
/// scroll, photos pass under it.
struct FloatingStatus<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .font(.footnote)
            .padding(.horizontal, 14).padding(.vertical, 8)
            // One steady width (up to 560 pt), whatever it says, so it doesn't jump as the status changes.
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 20, style: .continuous))
            .frame(maxWidth: 560)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
    }
}

extension View {
    /// Shows `status` floating at the top and reports its height (plus margins) as the grid's top inset; 0 without one.
    func floatingStatus<S: View>(inset: @escaping (CGFloat) -> Void, @ViewBuilder _ status: () -> S) -> some View {
        overlay(alignment: .top) {
            // A ZStack so an empty status still reports its height (0).
            ZStack { status() }
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { h in inset(h > 1 ? h + 6 : 0) }
        }
    }
}
