import Foundation

/// Which assistant powers the chat: Apple Intelligence on this Mac (OnDeviceChat: the on-device model, nothing leaves
/// the Mac), Claude Code (Anthropic) or Codex (OpenAI), each a command-line tool on this Mac signed in with the
/// person's own account, or none ("off"). Claude Code and Codex also do the smarter search refinement, album names and
/// chat titles; with Apple Intelligence, search understanding is the "apple" planner and titles are made on this Mac.
/// Whichever it is, it uses only esoji's sandboxed tools, which read the index and write proposals. Claude Code and
/// Codex get text only, with consent for that provider (CloudPolicy), and handles and aliases instead of photo ids and
/// names; Apple Intelligence needs no consent and sees real names, since nothing it gets leaves the Mac.
enum AssistantProvider: String, CaseIterable, Identifiable {
    case apple, claude, codex, off

    var id: String { rawValue }

    /// "Apple Intelligence", "Claude Code", "Codex", "None": the assistant, as Settings lists it.
    var title: String {
        switch self {
        case .apple: "Apple Intelligence"
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .off: "None"
        }
    }

    /// In sentences: "Ask Claude", "Turn On Codex".
    var short: String {
        switch self {
        case .apple: "Apple Intelligence"
        case .claude: "Claude"
        case .codex: "Codex"
        case .off: "the assistant"
        }
    }

    /// Who receives the text (nobody, for Apple Intelligence on this Mac).
    var company: String {
        switch self {
        case .claude: "Anthropic"
        case .codex: "OpenAI"
        case .apple, .off: ""
        }
    }

    /// Sends text to a company (and so needs the person's consent first).
    var isCloud: Bool { self == .claude || self == .codex }

    /// The provider's own page on what it keeps and whether it trains on it (Settings > Assistant, the consent sheet).
    var dataUsage: (label: String, url: URL)? {
        switch self {
        case .claude: ("How Claude Code uses data", URL(string: "https://code.claude.com/docs/en/data-usage")!)
        case .codex: ("How OpenAI uses data", URL(string: "https://help.openai.com/en/articles/5722486-how-your-data-is-used-to-improve-model-performance")!)
        case .apple, .off: nil
        }
    }

    /// The account the person signs in with.
    var account: String {
        switch self {
        case .claude: "Claude account"
        case .codex: "ChatGPT account"
        case .apple, .off: ""
        }
    }

    /// Is its command on this Mac (for Apple Intelligence: is the model on, ready and allowed to run)?
    @MainActor var installed: Bool {
        switch self {
        case .apple: OnDeviceSearch.available
        case .claude: ClaudeCode.shared.installed
        case .codex: CodexCLI.shared.installed
        case .off: false
        }
    }
}
