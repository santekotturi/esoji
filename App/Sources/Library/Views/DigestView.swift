import SwiftUI

/// The Morning esoji page: today's digest and this week's, each section ready to review with the actions esoji
/// already has (a hearts plan, an album plan, the Duplicates review), and earlier digests below. Nothing on this page
/// changes Photos by itself.
struct DigestView: View {
    @Environment(AppState.self) private var state
    @AppStorage(DigestSettings.dailyOnKey) private var dailyOn = false
    @AppStorage(DigestSettings.weeklyOnKey) private var weeklyOn = false

    var body: some View {
        let shown = state.digests.filter { !$0.isEmpty }
        // today's (or the latest) morning digest and this week's, then the history
        let latest = [shown.first { $0.kind == "daily" && $0.date > Date().addingTimeInterval(-2 * 86_400) },
                      shown.first { $0.kind == "weekly" && $0.date > Date().addingTimeInterval(-7 * 86_400) }]
            .compactMap { $0 }.sorted { $0.period > $1.period }
        let earlier = shown.filter { d in !latest.contains { $0.id == d.id } }
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScreenIntro(icon: "sun.horizon", title: "Morning esoji",
                            detail: "Every night esoji looks at your new photos on this Mac. In the morning: the best ones to favorite, an album when a trip is clearly over, and new duplicates. On Sundays, your week. Nothing changes in Photos until you review it.")
                if !dailyOn && !weeklyOn {
                    HStack {
                        Text("Morning esoji and Weekly esoji are off.").foregroundStyle(.secondary)
                        Spacer()
                        SettingsLink { Text("Turn On in Settings…") }.buttonStyle(.glass)
                    }
                    .padding(.horizontal, 20)
                }
                ForEach(latest) { d in DigestCard(digest: d).padding(.horizontal, 20) }
                if !earlier.isEmpty {
                    Text("Earlier").font(.headline).padding(.horizontal, 20).padding(.top, 8)
                    ForEach(earlier) { d in
                        DisclosureGroup {
                            DigestCard(digest: d, compact: true)
                        } label: {
                            Text("\(d.title) · \(d.date.formatted(.dateTime.weekday(.wide).month().day()))")
                        }
                        .padding(.horizontal, 20)
                    }
                }
                Color.clear.frame(height: 60)
            }
            .padding(.vertical, 16)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay {
            if shown.isEmpty && (dailyOn || weeklyOn) {
                ContentUnavailableView("Nothing new yet", systemImage: "sun.horizon",
                                       description: Text("Your next digest comes \(nextText). Days without anything worth your time stay quiet."))
            }
        }
        .overlay(alignment: .bottom) {
            if let t = state.toast { ToastBar(toast: t).frame(maxWidth: 760).padding(.bottom, 18) }
        }
    }

    private var nextText: String {
        guard let n = DigestSettings.nextDelivery(after: Date()) else { return "when you turn it on" }
        return n.formatted(.relative(presentation: .named))
    }
}

struct DigestCard: View {
    @Environment(AppState.self) private var state
    let digest: Digest
    var compact = false

    var body: some View {
        let d = digest
        VStack(alignment: .leading, spacing: 14) {
            if !compact {
                VStack(alignment: .leading, spacing: 2) {
                    Text(d.kind == "daily" ? "Morning esoji" : "Your week").font(.title2.weight(.semibold))
                    Text(d.date.formatted(.dateTime.weekday(.wide).month().day()) + " · new since " +
                         d.since.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if !d.hearts.isEmpty {
                section(icon: "heart", title: d.kind == "daily" ? "\(d.hearts.count) to favorite" : "Best of the week: \(d.hearts.count) favorites",
                        detail: "The best new photos you haven't favorited, one or two per moment.",
                        uuids: d.hearts, plan: state.digestPlan(d, "hearts"), action: "Review Favorites") {
                    state.reviewDigestHearts(d)
                }
            }
            ForEach(d.albums, id: \.key) { a in
                section(icon: "airplane", title: a.title, detail: "A trip that's over, \(a.total ?? a.uuids.count) photos. Its \(a.uuids.count) best, as an album.",
                        uuids: a.uuids, plan: state.digestPlan(d, a.key), action: "Review Album") {
                    state.reviewDigestAlbum(d, a, memory: false)
                }
            }
            ForEach(d.memories, id: \.key) { m in
                section(icon: "clock.arrow.circlepath", title: m.title, detail: "A memory: \(m.uuids.count) of your best shots of that day.",
                        uuids: m.uuids, plan: state.digestPlan(d, m.key), action: "Review Album") {
                    state.reviewDigestAlbum(d, m, memory: true)
                }
            }
            if !d.duplicates.isEmpty {
                let extra = d.duplicates.reduce(0) { $0 + $1.uuids.count - 1 }
                section(icon: "square.on.square", title: "\(d.duplicates.count) new \(d.duplicates.count == 1 ? "set" : "sets") of duplicates",
                        detail: "Copies and bursts among your new photos: \(extra) could go. You choose what to keep, and confirm with a click.",
                        uuids: d.duplicates.map(\.keep), plan: nil, action: "Review Duplicates") {
                    state.reviewDigestDuplicates(d)
                }
            }
        }
        .padding(compact ? 8 : 18)
        .background(compact ? AnyShapeStyle(.clear) : AnyShapeStyle(.background.secondary), in: .rect(cornerRadius: 16))
    }

    private func section(icon: String, title: String, detail: String, uuids: [String], plan: Plan?, action: String,
                         run: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label(title, systemImage: icon).font(.headline).lineLimit(1)
                Spacer()
                if let plan {
                    StatusBadge(status: plan.status)
                    Button(plan.status == .proposed ? "Continue Review" : "Open") { state.select(.plan(plan.id)) }
                        .buttonStyle(.glass)
                } else {
                    Button(action, action: run).buttonStyle(.glassProminent)
                }
            }
            .controlSize(.small)
            Text(detail).font(.caption).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(uuids.prefix(12), id: \.self) { u in
                        DigestThumb(uuid: u).frame(width: 84, height: 84).clipShape(.rect(cornerRadius: 6))
                    }
                }
            }
        }
    }
}

private struct DigestThumb: View {
    let uuid: String
    @State private var image: NSImage?
    var body: some View {
        Color.clear
            .background(.quaternary)
            .overlay { if let image { Image(nsImage: image).resizable().scaledToFill() } }
            .clipped()
            .task(id: uuid) { image = await ThumbCache.shared.image(uuid, side: 200) }
    }
}

/// Settings > Morning esoji. Notifications are asked for only when a digest is turned on.
struct DigestSettingsView: View {
    @AppStorage(DigestSettings.dailyOnKey) private var dailyOn = false
    @AppStorage(DigestSettings.dailyMinutesKey) private var dailyMinutes = 8 * 60
    @AppStorage(DigestSettings.weeklyOnKey) private var weeklyOn = false
    @AppStorage(DigestSettings.weeklyDayKey) private var weeklyDay = 1
    @AppStorage(DigestSettings.weeklyMinutesKey) private var weeklyMinutes = 18 * 60
    @State private var atLogin = DigestScheduler.opensAtLogin
    @State private var denied = false
    @State private var loginError: String?

    var body: some View {
        Form {
            Section {
                Toggle("Morning esoji", isOn: binding($dailyOn))
                DatePicker("Time", selection: time($dailyMinutes), displayedComponents: .hourAndMinute).disabled(!dailyOn)
            } footer: {
                Text("Each morning: new photos worth a favorite, an album when a trip is clearly over, and new duplicates. Quiet on days with nothing. Turning a digest on asks to send notifications: a short note with counts only, never photos, names or places.")
            }
            Section {
                Toggle("Weekly esoji", isOn: binding($weeklyOn))
                Picker("Day", selection: $weeklyDay) {
                    ForEach(1...7, id: \.self) { Text(Calendar.current.weekdaySymbols[$0 - 1]).tag($0) }
                }
                .disabled(!weeklyOn)
                DatePicker("Time", selection: time($weeklyMinutes), displayedComponents: .hourAndMinute).disabled(!weeklyOn)
            } footer: {
                Text("Your week: the best of it, its trips, and memories from this week in earlier years.")
            }
            Section {
                Toggle("Open esoji at login", isOn: Binding(get: { atLogin }, set: { on in
                    do { try DigestScheduler.setOpensAtLogin(on); loginError = nil } catch { loginError = error.localizedDescription }
                    atLogin = DigestScheduler.opensAtLogin
                }))
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.orange) }
            } footer: {
                Text("esoji prepares digests while it's running: at night, when your Mac is idle and plugged in, without waking it or keeping it awake. With a digest on, closing the window keeps esoji running in the menu bar; choose Quit esoji there to stop it. If esoji wasn't running, the digest is made the next time it opens. Everything stays on this Mac.")
            }
            if denied {
                Section {
                    Text("Notifications for esoji are off in System Settings. The digest still appears on the Morning esoji page.")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Open Notification Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: dailyMinutes) { DigestScheduler.shared.settingsChanged() }
        .onChange(of: weeklyMinutes) { DigestScheduler.shared.settingsChanged() }
        .onChange(of: weeklyDay) { DigestScheduler.shared.settingsChanged() }
        .task { denied = (dailyOn || weeklyOn) ? await DigestScheduler.permissionDenied() : false }
    }

    /// Turning a digest on asks for notifications, with the reason (a short note with counts, never photos or places).
    private func binding(_ value: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue }, set: { on in
            value.wrappedValue = on
            DigestScheduler.shared.settingsChanged()
            guard on else { return }
            Task {
                denied = !(await DigestScheduler.askPermission())
                DigestScheduler.shared.deliveryTime()      // today's digest, if it's due already
            }
        })
    }

    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            minutes.wrappedValue = (c.hour ?? 8) * 60 + (c.minute ?? 0)
        })
    }
}
