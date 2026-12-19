import SwiftUI

// Liquid Glass layout for every screen: photos sit flat and edge to edge; controls float above them in glass.
//   FloatingStrip  under the toolbar: switches and filters (Duplicates / Similar Shots, lens chips)
//   FloatingBar    at the bottom: what's on screen and its main action (Merge All, Review as Hearts, ...)
// Overlays don't take part in the window's sizing, so changing text in them can't start an AppKit layout loop.

/// Bottom action bar: a status capsule and the screen's actions, in one glass container so they morph together.
struct FloatingBar<Actions: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var actions: Actions

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline.monospacedDigit()).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .padding(.horizontal, 16).padding(.vertical, 9)
                .glassEffect(.regular, in: .capsule)
                actions
            }
        }
        .controlSize(.large)
        .padding(.bottom, 18)
        .padding(.horizontal, 20)
    }
}

/// Top strip: switches and filters floating over the content, in one glass capsule.
struct FloatingStrip<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) { content }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
        }
        .padding(.top, 10)
        .padding(.horizontal, 20)
    }
}

/// An opaque footer outside the photo scroll view.
struct GridActionBar<Actions: View>: View {
    let title: String
    var subtitle: String? = nil
    var detailIsError = false
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    status
                    Spacer(minLength: 0)
                    actionRow.fixedSize(horizontal: true, vertical: false)
                }
                VStack(alignment: .leading, spacing: 8) {
                    status
                    actionRow
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var actionRow: some View { HStack(spacing: 8) { actions } }

    private var status: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.callout.weight(.semibold)).monospacedDigit()
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle).font(.caption)
                    .foregroundStyle(detailIsError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            }
        }
    }
}

/// A plain screen heading inside the content (no card): what this is, in one or two lines.
struct ScreenIntro: View {
    let icon: String
    let title: String
    var detail: String? = nil
    var tint: Color = .accentColor

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold))
                if let detail { Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
    }
}
