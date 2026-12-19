import SwiftUI

/// Two near-identical shots side by side: pick the one you'd keep. Each pick teaches the keeper score your eye.
/// ← / → pick, Space skips, Esc closes.
struct ThisOrThatView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("This or That").font(.title2.weight(.semibold))
                    Text("Which photos would you keep? Your answers help esoji rank future suggestions. Nothing changes in Apple Photos.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 560, alignment: .leading)     // two lines, so Done has room
                    Text("Click a photo or use ← / → to prefer it. Press Space to skip.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 40)
                Text("\(state.pairAnswersThisSession) answered").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Button("Done") { state.endThisOrThat() }
                    .buttonStyle(.glassProminent)
                    .keyboardShortcut(.cancelAction)
            }
            if let p = state.pair, p.count == 2 {
                HStack(spacing: 14) {
                    PairImage(uuid: p[0], key: "←") { state.pick(0) }
                    PairImage(uuid: p[1], key: "→") { state.pick(1) }
                }
                .id(p.joined())
                .transition(.opacity)
                if let error = state.pairError {
                    Text(error).font(.callout).foregroundStyle(.secondary)
                }
                HStack(alignment: .top, spacing: 24) {
                    answer("Neither is good", icon: "hand.thumbsdown",
                           effect: "Leave both out of suggestions", action: state.rejectPair)
                    answer("Skip", icon: "forward",
                           effect: "Give no feedback", action: state.skipPair)
                    answer("Both are good", icon: "hand.thumbsup",
                           effect: "Use both as examples", action: state.approvePair)
                }
                .fixedSize(horizontal: true, vertical: false)
            } else if state.loadingPair {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = state.pairError {
                ContentUnavailableView {
                    Label(error, systemImage: "exclamationmark.circle")
                } actions: {
                    Button("Try Again") { state.skipPair() }
                }
            } else {
                ContentUnavailableView("No more pairs to compare", systemImage: "photo.on.rectangle")
            }
        }
        .padding(22)
        .frame(minWidth: 900, minHeight: 560)
        .animation(.smooth(duration: 0.2), value: state.pair)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { state.pick(0); return .handled }
        .onKeyPress(.rightArrow) { state.pick(1); return .handled }
        .onKeyPress(.space) {
            guard state.pair != nil else { return .ignored }
            state.skipPair()
            return .handled
        }
    }

    private func answer(_ title: String, icon: String, effect: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 6) {
            Button(title, systemImage: icon, action: action)
                .buttonStyle(.glass)
                .controlSize(.large)
                .accessibilityHint(effect)
            Text(effect)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minWidth: 170)
    }
}

private struct PairImage: View {
    let uuid: String
    let key: String
    let action: () -> Void
    @State private var image: NSImage?
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 14).fill(.quaternary)
                if let image { Image(nsImage: image).resizable().scaledToFit().clipShape(.rect(cornerRadius: 14)) }
                else { ProgressView() }
            }
            .overlay(alignment: .bottom) {
                Text(key).font(.title3.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 4)
                    .glassEffect(.regular, in: .capsule).padding(10)
            }
            .overlay { if hover { RoundedRectangle(cornerRadius: 14).strokeBorder(Color.accentColor, lineWidth: 3) } }
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .task(id: uuid) { image = await ThumbCache.shared.image(uuid, side: 760) }
    }
}
