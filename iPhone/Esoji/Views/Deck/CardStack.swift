import SwiftUI

/// A stack of cards decided one at a time (docs/iphone-design.md, "The swipe rule"): swipe right for "yes, do what
/// esoji suggests", left for "no". Three labelled buttons under the card do the same and carry the words (no, Undo,
/// yes), so nobody has to guess what a swipe does. Undo is always the middle button.
///
/// While dragging, the card follows the finger and tilts; the outcome's stamp fades in on the card and its big symbol
/// grows over the stack. Past a third of the width, or flung, the card flies off and the symbol completes with a bounce
/// and the outcome's haptic; otherwise it springs back. The buttons play the same animation. With Reduce Motion the card
/// cross-fades instead of flying, and nothing tilts or bounces. VoiceOver reads the top card as one element whose
/// custom actions are the two outcomes; a tap (or VoiceOver's activate) calls `tap`.
///
/// Adopting it (Suggested Favorites does, in SuggestedDeckScreen, and Duplicates and Similar Shots, in the Cleanup
/// screens; Suggested Albums and the Taste Machine are next). Each adopter brings its own words:
/// the two SwipeOutcomes set the buttons' labels and symbols, the stamps, the big symbol, the tint, and may change
/// with the top card ("Keep 1, mark 2"):
///
///     CardStack(items: model.cards,                       // top card first; only the first three are drawn
///               yes: .init(label: "Keep 1, mark 2", symbol: "checkmark", stamp: "KEEP 1", tint: .green),
///               no: .init(label: "Keep All", symbol: "square.on.square", stamp: "KEEP ALL", tint: .white),
///               canUndo: model.canUndo,
///               decide: { card, direction in model.decide(card, direction) },  // remove `card` from `items` here, now
///               undo: { model.undo() },                   // put the card back on top; return the side it left by
///               tap: { card in open(card) }) { card in
///         GroupCard(card)                                 // fills the card; the stack clips and shadows it
///     }
///
/// `decide` must take the card out of `items` synchronously (the stack flies a copy of it off-screen), and `undo` must
/// put it back on top synchronously and return the direction it was decided in (nil if there was nothing to undo), so
/// it slides back in from that side. What a decision does (and whether it can fail) stays with the adopter.
struct CardStack<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let yes: SwipeOutcome
    let no: SwipeOutcome
    var canUndo: Bool
    var undoLabel = "Undo"
    /// A line under the buttons: what just happened, or what the "no" side really does (shown the first few times).
    var footnote: Text?
    /// VoiceOver's label for the top card.
    var accessibilityLabel: (Item) -> String = { _ in "Card" }
    /// More VoiceOver actions on the top card (a control inside the card, which VoiceOver reads as one element).
    var accessibilityActions: (Item) -> [(name: String, run: () -> Void)] = { _ in [] }
    let decide: (Item, SwipeDirection) -> Void
    let undo: () -> SwipeDirection?
    var tap: ((Item) -> Void)?
    @ViewBuilder let card: (Item) -> Card

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var drag: CGSize = .zero
    @State private var departing: Departing?
    @State private var burst: Burst?
    @State private var returning: SwipeDirection?
    @State private var armed = false          // past the threshold while dragging (for a tick)
    @State private var yesFeedback = 0
    @State private var noFeedback = 0
    @State private var undoFeedback = 0
    @State private var size: CGSize = CGSize(width: 360, height: 520)

    private struct Departing {
        let item: Item
        let direction: SwipeDirection
        var offset: CGSize
        var rotation: Double
        var opacity: Double = 1
    }

    private struct Burst: Equatable {
        let id = UUID()
        let direction: SwipeDirection
    }

    var body: some View {
        Group {
            if verticalSize == .compact {
                // Landscape: the card on the left, the buttons in a column on the right.
                HStack(spacing: 20) {
                    stack
                    VStack(spacing: 14) { buttons(vertical: true); footnoteView }
                        .frame(maxWidth: 260)
                }
            } else {
                VStack(spacing: 14) {
                    stack
                    buttons(vertical: false)
                    footnoteView
                }
            }
        }
        .sensoryFeedback(.success, trigger: yesFeedback)
        .sensoryFeedback(.impact(weight: .light), trigger: noFeedback)
        .sensoryFeedback(.impact(weight: .light, intensity: 0.5), trigger: undoFeedback)
        .sensoryFeedback(.selection, trigger: armed) { _, now in now }
    }

    // MARK: The stack

    private var stack: some View {
        GeometryReader { geo in
            let visible = Array(items.prefix(3).enumerated())
            ZStack {
                ForEach(visible.reversed(), id: \.element.id) { depth, item in
                    cardFrame(item, depth: depth)
                        .zIndex(Double(10 - depth))
                        .transition(.asymmetric(insertion: insertion, removal: .identity))
                }
                if let d = departing {
                    framed(card(d.item))
                        .overlay { stamps(right: d.direction == .right ? 1 : 0, left: d.direction == .left ? 1 : 0) }
                        .clipShape(shape)
                        .offset(d.offset)
                        .rotationEffect(.degrees(d.rotation), anchor: .bottom)
                        .opacity(d.opacity)
                        .zIndex(20)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                bigSymbol.zIndex(30).allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { size = geo.size }
            .onChange(of: geo.size) { _, s in size = s }
        }
        // Room for the next card's edge below the top one.
        .padding(.bottom, 26)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.2), value: items.map(\.id))
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 28, style: .continuous) }

    private func framed(_ content: Card) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.secondarySystemBackground))
            .clipShape(shape)
            .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
    }

    @ViewBuilder private func cardFrame(_ item: Item, depth: Int) -> some View {
        let p = progress
        if depth == 0 {
            framed(card(item))
                .overlay { stamps(right: drag.width > 0 ? p : 0, left: drag.width < 0 ? p : 0) }
                .clipShape(shape)
                .offset(drag)
                .rotationEffect(.degrees(reduceMotion ? 0 : Double(drag.width / max(size.width, 1)) * 14), anchor: .bottom)
                .contentShape(shape)
                .onTapGesture { tap?(item) }
                // Over a control inside the card (the moment line), a drag still swipes; a tap still reaches it.
                .highPriorityGesture(dragGesture(item))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel(item))
                .accessibilityAddTraits(tap == nil ? [] : .isButton)
                .accessibilityHint(tap == nil ? "" : "Opens it full screen")
                .accessibilityAction { tap?(item) }
                .accessibilityAction(named: yes.label) { commit(.right) }
                .accessibilityAction(named: no.label) { commit(.left) }
                .accessibilityActions {
                    ForEach(Array(accessibilityActions(item).enumerated()), id: \.offset) { _, a in
                        Button(a.name, action: a.run)
                    }
                }
        } else {
            // The next card rises as the top one leaves; the third is drawn (so its image loads) but not shown.
            let lift = depth == 1 ? p : 0
            framed(card(item))
                // Dimmed until it's on top, so its caption doesn't compete with the top card's.
                .overlay(Color.black.opacity(0.45 * (1 - lift)).clipShape(shape))
                .scaleEffect(1 - 0.05 * (Double(depth) - lift))
                .offset(y: 26 * (Double(depth) - lift))
                .opacity(depth == 1 ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// How far the drag is towards a decision, 0…1.
    private var progress: Double { min(1, abs(drag.width) / threshold) }
    private var threshold: Double { max(size.width * 0.32, 90) }

    private var insertion: AnyTransition {
        guard let returning else { return .opacity }
        if reduceMotion { return .opacity }
        return .offset(x: returning.sign * size.width * 1.2, y: 30).combined(with: .opacity)
    }

    private func dragGesture(_ item: Item) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { v in
                if departing != nil { finishDeparture() }
                drag = CGSize(width: v.translation.width, height: v.translation.height * 0.4)
                let past = abs(v.translation.width) >= threshold
                if past != armed { armed = past }
            }
            .onEnded { v in
                armed = false
                let w = v.translation.width
                let flung = abs(v.velocity.width) > 700 && v.velocity.width.sign == w.sign && abs(w) > 30
                if abs(w) >= threshold || flung {
                    commit(w > 0 ? .right : .left, velocity: v.velocity)
                } else {
                    withAnimation(.spring(duration: 0.4, bounce: 0.35)) { drag = .zero }
                }
            }
    }

    // MARK: Deciding

    private func commit(_ direction: SwipeDirection, velocity: CGSize = .zero) {
        guard let item = items.first else { return }
        if departing != nil { finishDeparture() }
        let start = drag
        let startRotation = reduceMotion ? 0 : Double(start.width / max(size.width, 1)) * 14
        departing = Departing(item: item, direction: direction, offset: start, rotation: startRotation)
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { drag = .zero }
        returning = nil
        decide(item, direction)
        burst = Burst(direction: direction)
        if direction == .right { yesFeedback += 1 } else { noFeedback += 1 }
        // Next run loop, so the copy is on screen where the card was before it starts to move.
        DispatchQueue.main.async {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.25)) { departing?.opacity = 0 } completion: { departing = nil }
            } else {
                let w = max(size.width, 320)
                let dy = start.height + velocity.height * 0.12
                withAnimation(.easeIn(duration: 0.32)) {
                    departing?.offset = CGSize(width: direction.sign * w * 1.5, height: dy)
                    departing?.rotation = direction.sign * 24
                } completion: { departing = nil }
            }
        }
    }

    private func finishDeparture() {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { departing = nil }
    }

    private func undoTapped() {
        if departing != nil { finishDeparture() }
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.25)) {
            // The side the card left by: it slides back in from there (both changes land in one update).
            returning = undo()
        }
        undoFeedback += 1
    }

    // MARK: What a swipe means, on the card and over it

    /// The outcome's stamp, rotated like a rubber stamp: yes at the top left (the card is moving right), no at the top
    /// right.
    private func stamps(right: Double, left: Double) -> some View {
        ZStack {
            stamp(yes, angle: -12).opacity(right).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            stamp(no, angle: 12).opacity(left).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .padding(22)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func stamp(_ o: SwipeOutcome, angle: Double) -> some View {
        Text(o.stamp)
            .font(.system(size: 30, weight: .heavy, design: .rounded))
            .tracking(1.5)
            .foregroundStyle(o.tint)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(.black.opacity(0.28), in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(o.tint, lineWidth: 4))
            .rotationEffect(.degrees(angle))
            .dynamicTypeSize(.large)        // a stamp, not text to read: it keeps its size
    }

    /// The big symbol over the stack: grows in with the drag, then completes (bounces and fades) on a decision.
    @ViewBuilder private var bigSymbol: some View {
        if let burst {
            SymbolBurst(outcome: burst.direction == .right ? yes : no, reduceMotion: reduceMotion)
                .id(burst.id)
                .task(id: burst.id) {
                    try? await Task.sleep(for: .milliseconds(700))
                    if self.burst == burst { self.burst = nil }
                }
        } else if drag.width != 0 {
            let o = drag.width > 0 ? yes : no
            Image(systemName: o.symbol)
                .font(.system(size: 132, weight: .bold))
                .foregroundStyle(o.symbolStyle)
                .shadow(color: .black.opacity(0.35), radius: 12)
                .background { SymbolShade() }
                .scaleEffect(reduceMotion ? 1 : 0.45 + 0.55 * progress)
                .opacity(progress * 0.95)
                .accessibilityHidden(true)
        }
    }

    // MARK: Buttons

    @ScaledMetric(relativeTo: .title2) private var bigButton: CGFloat = 64
    @ScaledMetric(relativeTo: .title2) private var smallButton: CGFloat = 48
    @ScaledMetric(relativeTo: .footnote) private var labelWidth: CGFloat = 96

    @ViewBuilder private func buttons(vertical: Bool) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: typeSize.isAccessibilitySize ? 10 : 22))
        GlassEffectContainer(spacing: 20) {
            layout {
                decisionButton(no, direction: .left, prominent: false)
                labelled(undoLabel, symbol: "arrow.uturn.backward", side: min(smallButton, 64), prominent: false, tint: nil) {
                    undoTapped()
                }
                .disabled(!canUndo)
                decisionButton(yes, direction: .right, prominent: true)
            }
        }
    }

    private func decisionButton(_ o: SwipeOutcome, direction: SwipeDirection, prominent: Bool) -> some View {
        labelled(o.label, symbol: o.buttonSymbol, side: min(bigButton, 84), prominent: prominent, tint: prominent ? o.tint : nil) {
            commit(direction)
        }
        .disabled(items.isEmpty)
    }

    private func labelled(_ title: String, symbol: String, side: CGFloat, prominent: Bool, tint: Color?,
                          action: @escaping () -> Void) -> some View {
        // No caption under the button (the owner's call, 2026-11-18): the icon, the stamp and the swipe say it. The
        // title is still what VoiceOver reads.
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: side * 0.4, weight: .bold))
                .frame(width: side, height: side)
        }
        .buttonBorderShape(.circle)
        .modifier(GlassButton(prominent: prominent, tint: tint))
        .accessibilityLabel(title)
        // Every button sits in a row as tall as the big ones, and as wide as its old caption, so the spacing holds.
        .frame(width: min(labelWidth, 104), height: min(bigButton, 84))
    }

    @ViewBuilder private var footnoteView: some View {
        if let footnote {
            footnote
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .transition(.opacity)
        }
    }
}

enum SwipeDirection: Equatable {
    case left, right
    var sign: CGFloat { self == .right ? 1 : -1 }
}

/// One side of a CardStack: the button's label and symbol, the stamp on the card, the big symbol over it, a tint (the
/// prominent "yes" button and the stamp) and the haptic on a decision.
struct SwipeOutcome {
    var label: String
    var symbol: String
    var stamp: String
    var tint: Color
    /// The button's symbol, when it differs from the big one (an outline heart on the button, a filled one over the card).
    var buttonSymbol: String
    /// The big symbol's style (tint by default).
    var symbolStyle: AnyShapeStyle

    init(label: String, symbol: String, stamp: String, tint: Color, buttonSymbol: String? = nil, symbolStyle: AnyShapeStyle? = nil) {
        self.label = label
        self.symbol = symbol
        self.stamp = stamp
        self.tint = tint
        self.buttonSymbol = buttonSymbol ?? symbol
        self.symbolStyle = symbolStyle ?? AnyShapeStyle(tint)
    }
}

/// `.glassProminent` tinted for the primary button, plain `.glass` otherwise (neutral, never red).
private struct GlassButton: ViewModifier {
    let prominent: Bool
    let tint: Color?
    func body(content: Content) -> some View {
        if prominent {
            content.buttonStyle(.glassProminent).tint(tint)
        } else {
            content.buttonStyle(.glass)
        }
    }
}

/// The big symbol completing a decision: it pops (overshoots and settles) with a ring spreading from it, then fades.
private struct SymbolBurst: View {
    let outcome: SwipeOutcome
    let reduceMotion: Bool
    @State private var scale: CGFloat = 1
    @State private var opacity: Double = 0.95
    @State private var ring: CGFloat = 0.6
    @State private var ringOpacity: Double = 0.7
    @State private var bounce = 0

    var body: some View {
        ZStack {
            if !reduceMotion {
                Circle()
                    .strokeBorder(outcome.tint.opacity(0.9), lineWidth: 6)
                    .frame(width: 180, height: 180)
                    .scaleEffect(ring)
                    .opacity(ringOpacity)
            }
            Image(systemName: outcome.symbol)
                .font(.system(size: 132, weight: .bold))
                .foregroundStyle(outcome.symbolStyle)
                .shadow(color: .black.opacity(0.35), radius: 12)
                .symbolEffect(.bounce, value: bounce)
                .background { SymbolShade() }
                .scaleEffect(scale)
        }
        .opacity(opacity)
        .accessibilityHidden(true)
        .onAppear {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.5).delay(0.15)) { opacity = 0 }
                return
            }
            bounce += 1
            withAnimation(.spring(duration: 0.3, bounce: 0.55)) { scale = 1.28 }
            withAnimation(.easeOut(duration: 0.55)) { ring = 1.9; ringOpacity = 0 }
            withAnimation(.easeIn(duration: 0.28).delay(0.32)) { opacity = 0; scale = 1.05 }
        }
    }
}

/// A soft dark pool behind the big symbol, so a white X or a pink heart reads over a bright photo.
private struct SymbolShade: View {
    var body: some View {
        Circle()
            .fill(RadialGradient(colors: [.black.opacity(0.55), .clear], center: .center, startRadius: 10, endRadius: 130))
            .frame(width: 260, height: 260)
            .allowsHitTesting(false)
    }
}
