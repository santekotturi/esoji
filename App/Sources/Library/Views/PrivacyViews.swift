import SwiftUI

/// What turning the assistant on sends, in plain words, naming the provider. Shared by the consent sheet, the chat
/// panel and Settings.
struct CloudDisclosure: View {
    var provider: AssistantProvider

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("With \(provider.short) on, esoji sends text to \(provider.company) through \(provider.title) on this Mac:")
            bullet("what you type in search and chat")
            bullet("album titles, days, places and scene words (like “beach”) for the photos it's working on")
            bullet("people as stand-ins like PERSON_A, which change with every conversation; esoji shows you the real names. Their real names go only if you allow sharing names")
            Text("\(provider.short) never gets your photos or their permanent IDs: it works with temporary handles like “S3” for a set of photos, through esoji's own tools, which can't change Photos. Email addresses and phone numbers are taken out of anything sent. Search without \(provider.short), face matching, Remove a Person and duplicates all run on this Mac.")
                .padding(.top, 2)
            if let usage = provider.dataUsage {
                Text("What \(provider.company) keeps, and whether it's used for training, depends on your \(provider.account)'s settings, not on esoji. [\(usage.label)](\(usage.url.absoluteString))")
                    .padding(.top, 2)
                    .tint(.accentColor)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func bullet(_ s: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) { Text("•"); Text(s) }
    }
}

/// Picks Apple Intelligence, Claude Code, Codex or none.
struct AssistantPicker: View {
    @Environment(AppState.self) private var state
    var includeOff = true
    var cloudOnly = false          // the consent sheet: only the assistants that send text somewhere

    var body: some View {
        Picker("Assistant", selection: Binding(get: { state.assistant }, set: { state.setAssistant($0) })) {
            ForEach(AssistantProvider.allCases.filter { (includeOff || $0 != .off) && (!cloudOnly || $0.isCloud) }) { p in
                Text(label(p)).tag(p)
            }
        }
        .help("Which assistant esoji uses for the chat. Apple Intelligence runs on this Mac; Claude Code and Codex ask before anything is sent, and also refine searches and name albums.")
    }

    private func label(_ p: AssistantProvider) -> String {
        switch p {
        case .off: "None"
        case .apple: state.appleAvailable ? "Apple Intelligence (on this Mac)" : "Apple Intelligence (not available)"
        default: p.installed ? p.title : "\(p.title) (not installed)"
        }
    }
}

/// Asked before anything goes to the chosen assistant: from the search menu, the chat panel or Settings.
struct CloudConsentView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var names = false
    var inline = false          // inside the chat panel rather than a sheet

    var body: some View {
        let p = state.assistant.isCloud ? state.assistant : .claude
        VStack(alignment: .leading, spacing: 14) {
            Label("Use \(p.short) for search and chat?", systemImage: "sparkles").font(.headline)
            AssistantPicker(includeOff: false, cloudOnly: true).pickerStyle(.segmented).labelsHidden().fixedSize()
            CloudDisclosure(provider: p)
            Toggle("Share people's real names instead of stand-ins", isOn: $names)
                .help("Off: \(p.short) sees PERSON_A and esoji shows you the name. On: names from Photos People go to \(p.company) as they are.")
            HStack {
                if !inline {
                    Button("Not Now") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                Spacer()
                Button("Turn On \(p.short)") {
                    if !state.assistant.isCloud { state.setAssistant(p) }
                    state.setCloud(on: true, names: names)
                    if !inline { dismiss() }
                }
                .buttonStyle(.glassProminent)
                .disabled(!p.installed && !inline)
            }
        }
        .padding(inline ? 4 : 22)
        .frame(width: inline ? nil : 440)
    }
}

/// Settings > Assistant: Apple Intelligence, Claude Code, Codex or none, and what may go to it.
struct AssistantSettings: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Form {
            Section {
                AssistantPicker()
                Text("Searches use Apple Intelligence on this Mac whenever it's available, whichever you choose here. The assistant adds the chat; Claude Code and Codex can also refine searches further and name albums.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if state.assistant == .apple {
                    if let why = OnDeviceSearch.unavailableReason, !state.appleAvailable {
                        Text("\(why) Until then there's no chat; searches give instant results.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("The chat runs on Apple Intelligence's model on this Mac. Nothing leaves this Mac, so it works with Wi-Fi off, needs no account and asks nothing before it starts. It uses the same tools as Claude Code and Codex: they can only read esoji's index and propose changes, and nothing changes in Photos until you press Apply. Since nothing is sent anywhere, it sees people's real names. It's a small model: it handles short requests well, while Claude Code or Codex do better with long, many-step ones.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if state.assistant != .off {
                    let p = state.assistant
                    if !p.installed {
                        Text("\(p.title) isn't on this Mac yet. The chat panel shows how to install it.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Toggle("Use \(p.short) for search and chat", isOn: Binding(get: { state.cloudOn },
                                                                              set: { state.setCloud(on: $0, names: $0 && state.cloudNames) }))
                    Toggle("Share people's real names instead of stand-ins", isOn: Binding(get: { state.cloudNames },
                                                                     set: { state.setCloud(on: state.cloudOn, names: $0) }))
                        .disabled(!state.cloudOn)
                    CloudDisclosure(provider: p)
                } else {
                    Text("No assistant: no chat, and nothing goes to Anthropic or OpenAI. Search still reads your words with Apple Intelligence on this Mac when it's available; suggestions, albums and duplicates all run on this Mac.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if state.assistant == .claude || state.assistant == .codex {
                AssistantModelSettings(provider: state.assistant).id(state.assistant)
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings > Assistant: the model and effort the chat asks Claude Code or Codex for. Default passes what the person
/// set in that program, else nothing (AssistantModel).
struct AssistantModelSettings: View {
    let provider: AssistantProvider
    @AppStorage private var model: String
    @AppStorage private var effort: String
    @State private var codexModels: [String] = []

    init(provider: AssistantProvider) {
        self.provider = provider
        _model = AppStorage(wrappedValue: "", AssistantModel.modelKey(provider))
        _effort = AppStorage(wrappedValue: "", AssistantModel.effortKey(provider))
    }

    var body: some View {
        let own = AssistantModel.configured(provider)
        Section {
            Picker("Model", selection: $model) {
                Text(own.model.map { "Default (\(AssistantModel.pretty($0)))" } ?? "Default").tag("")
                ForEach(choices, id: \.id) { c in Text(c.label).tag(c.id) }
            }
            Picker("Effort", selection: $effort) {
                Text(own.effort.map { "Default (\($0))" } ?? "Default").tag("")
                ForEach(AssistantModel.efforts, id: \.self) { e in Text(e).tag(e) }
            }
            Text(provider == .claude
                 ? "Default is what you chose in Claude Code itself (/model and /effort), else Claude Code's own default for your account. More effort thinks longer: slower, and it uses more of your plan."
                 : "Default is the model and reasoning effort in your Codex settings, else Codex's own default. More effort thinks longer: slower, and it uses more of your plan.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } header: {
            Text("Chat Model")
        }
        .task {
            guard provider == .codex, let codex = CodexCLI.shared.path else { return }
            codexModels = await AssistantModel.codexModels(codex)
        }
    }

    /// Claude Code's models by alias; Codex's from Codex itself. A saved choice stays listed even if it's gone.
    private var choices: [(id: String, label: String)] {
        var c = provider == .claude ? AssistantModel.claudeModels : codexModels.map { ($0, $0) }
        if !model.isEmpty, !c.contains(where: { $0.id == model }) { c.append((model, AssistantModel.pretty(model))) }
        return c
    }
}

/// Settings > Updates: whether esoji checks GitHub for a newer version on its own.
struct UpdateSettings: View {
    @AppStorage(UpdateCheck.autoKey) private var checkUpdates = true

    var body: some View {
        Form {
            Section {
                Toggle("Check for updates automatically", isOn: $checkUpdates)
            } footer: {
                Text("Once a day at most, esoji asks GitHub for the public page of its latest release and tells you only when there's a newer version. The request says it comes from esoji \(UpdateCheck.current) and nothing else: nothing about you, this Mac or your photos. Off: esoji checks only when you choose esoji > Check for Updates.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Settings > Privacy: what esoji keeps on this Mac, and erasing it.
struct PrivacySettings: View {
    @Environment(AppState.self) private var state
    @State private var confirmErase = false
    @State private var confirmDeleteChats = false
    @State private var done: String?

    var body: some View {
        Form {
            Section("Stored on this Mac") {
                Text("esoji's index holds photo dates and places, face fingerprints (numbers, never face images), text read from photos and which photos you've favorited, in ~/Library/Application Support/Library, readable only by your account. When you hide or delete photos, everything esoji learned from them goes on the next update, along with suggestions and descriptions it wrote about them. Names and descriptions you wrote, and albums already made, stay until you erase. Your last 30 chat conversations are kept here too, word for word, until you delete them. esoji also keeps the People names it has seen, only to keep them out of what goes to the assistant, until you erase.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Clear Data from Photos' Database") {
                        Task {
                            do {
                                try await state.forgetPhotosDatabase()
                                done = "Cleared People names, places and scene words imported with Full Disk Access. Turn Full Disk Access off for esoji in System Settings, or they come back on the next update."
                            } catch {
                                done = "Couldn't clear them: \(error.localizedDescription)"
                            }
                        }
                    }
                    .help("People names, places, scene words and scores esoji read with Full Disk Access")
                    Button("Delete All Chats…") { confirmDeleteChats = true }
                    .confirmationDialog("Delete all chats?", isPresented: $confirmDeleteChats, titleVisibility: .visible) {
                        Button("Delete All Chats", role: .destructive) {
                            Task {
                                let left = await state.deleteAllChats()
                                done = left.isEmpty
                                    ? "Deleted esoji's chats, the photos they showed, and the transcripts Claude Code or Codex saved on this Mac. Your other Claude Code and Codex conversations weren't touched."
                                    : "Couldn't delete \(left.count) transcript file(s): \(left.joined(separator: ", "))"
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Every conversation in Recent Chats, the photos each one showed, and their transcripts on this Mac. Your photos aren't touched.")
                    }
                    .help("Every conversation in Recent Chats, the sets of photos they showed, and their transcripts")
                    Button("Forget Search History") {
                        state.forgetSearchHistory()
                        done = "Forgot how past searches were understood. The search box reads your words afresh next time."
                    }
                    .help("esoji remembers how each search was understood, so the same words give the same results")
                }
                Button("Erase All esoji Data…", role: .destructive) { confirmErase = true }
                if let done { Text(done).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Erase everything esoji stores on this Mac?", isPresented: $confirmErase) {
            Button("Erase and Quit", role: .destructive) {
                Task {
                    let left = await state.eraseEverything()
                    if left.isEmpty { NSApp.terminate(nil) }
                    else { done = "Erased, except: \(left.joined(separator: ", ")). Quit esoji and delete these yourself." }
                }
            }
        } message: {
            Text("The index, face fingerprints, text read from photos, settings, logs, caches and esoji's chat transcripts. esoji stops everything it's running first. Your photos and albums in Photos aren't touched. esoji starts fresh next time.")
        }
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("Assistant", systemImage: "sparkles") { AssistantSettings() }
            Tab("Morning esoji", systemImage: "sun.horizon") { DigestSettingsView() }
            Tab("Privacy", systemImage: "hand.raised") { PrivacySettings() }
            Tab("Updates", systemImage: "arrow.down.circle") { UpdateSettings() }
        }
        .frame(width: 560, height: 560)
    }
}
