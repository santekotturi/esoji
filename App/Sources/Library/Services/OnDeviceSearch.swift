import Foundation
import FoundationModels

/// Search understanding with Apple Intelligence's on-device model (FoundationModels): the planner "apple".
/// One query becomes a few short alternative ways to say what the photos look like (the worker searches each and
/// keeps every photo's best match) plus the filters the words ask for. Only SystemLanguageModel.default runs here,
/// the model on this Mac: never Private Cloud Compute, nothing leaves the Mac, so People names need no aliases.
/// FoundationModels is imported only here and in OnDeviceChat.swift, the on-device chat (scripts/check-safety.sh).
@MainActor
enum OnDeviceSearch {
    /// nil when the model can run; otherwise why not, in a sentence for the search settings.
    nonisolated static var unavailableReason: String? {
        switch SystemLanguageModel.default.availability {
        case .available: return nil
        case .unavailable(.deviceNotEligible): return "This Mac can't run Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled): return "Apple Intelligence is off (System Settings > Apple Intelligence & Siri)."
        case .unavailable(.modelNotReady): return "Apple Intelligence is still getting its model ready. Try again later."
        case .unavailable: return "Apple Intelligence isn't available right now."
        }
    }
    nonisolated static var available: Bool { unavailableReason == nil }

    /// The model's name on macOS 27 (e.g. which on-device variant), for the trace; nil before.
    static var modelName: String? {
        if #available(macOS 27.0, *) { return SystemLanguageModel.default.variant.displayName }
        return nil
    }

    @Generable
    struct Understanding {
        @Guide(description: "2 to 4 short different ways to describe what the matching photos show, each under 8 words. Only visual things: no names, no dates.", .maximumCount(4))
        var looks: [String]
        @Guide(description: "Names of people written in the request. Empty if none.", .maximumCount(4))
        var people: [String]
        @Guide(description: "Proper names of real places written in the request (a park, city, country). Not things like beach or mountain. Empty if none.", .maximumCount(3))
        var places: [String]
        @Guide(description: "First day YYYY-MM-DD, only if the request says when. Otherwise nil.")
        var from: String?
        @Guide(description: "Last day YYYY-MM-DD, only if the request says when; the same as the first day for a single day. Otherwise nil.")
        var to: String?
        @Guide(description: "What must not be in the photos, only if the request says no, not, without or except")
        var avoid: String?
        @Guide(description: "True only if the request asks for good, best or beautiful photos")
        var best: Bool
    }

    struct Outcome {
        var plan: [String: Any]?
        var error: String?
        var seconds = 0.0
    }

    /// A session made ahead (while you type), used by the next query and then dropped: each query gets a fresh one.
    private static var prepared: (session: LanguageModelSession, day: String)?

    /// Loads the model while you type, so Return doesn't wait for it.
    static func prewarm() {
        guard available, prepared?.day != today() else { return }
        let s = session()
        s.prewarm()
        prepared = (s, today())
    }

    /// Reads one search. Any failure (guardrails, refusal, context size, rate limit, assets, language) comes back as
    /// an error, and the search keeps its instant results.
    static func understand(_ query: String) async -> Outcome {
        let t0 = Date()
        guard available else { return Outcome(error: unavailableReason, seconds: 0) }
        let s: LanguageModelSession
        if let p = prepared, p.day == today() { s = p.session } else { s = session() }
        prepared = nil
        do {
            let r = try await s.respond(to: "Request: \(query)", generating: Understanding.self,
                                        options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 300))
            return Outcome(plan: plan(r.content, query: query), seconds: Date().timeIntervalSince(t0))
        } catch {
            return Outcome(error: "Apple Intelligence couldn't read this search (\(error.localizedDescription))",
                           seconds: Date().timeIntervalSince(t0))
        }
    }

    private static func session() -> LanguageModelSession {
        LanguageModelSession(model: .default, instructions: instructions())
    }

    static func instructions(now: Date = Date()) -> String {
        """
        You help search a personal photo library. For each request, write a few short descriptions of what the \
        matching photos look like, using different words (synonyms, the typical scene, setting, light). Fill the \
        other fields only from what the request says; leave them empty otherwise.
        \(dateFacts(now))
        Example: "my cat asleep in the sun" gives looks ["cat sleeping in sunlight", "cat napping on a sunny windowsill", "sleepy cat curled up in warm light"].
        """
    }

    /// The dates a small model gets wrong, spelled out ("last summer" in November is this year's summer).
    static func dateFacts(_ now: Date) -> String {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = .current
        let f = DateFormatter(); f.calendar = cal; f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        let wd = DateFormatter(); wd.locale = f.locale; wd.dateFormat = "EEEE"
        let y = cal.component(.year, from: now), m = cal.component(.month, from: now)
        let lastSummer = m > 8 ? y : y - 1
        let week = (1...7).compactMap { cal.date(byAdding: .day, value: -$0, to: now) }
            .map { "\(wd.string(from: $0)) \(f.string(from: $0))" }.joined(separator: ", ")
        return "Today is \(wd.string(from: now)) \(f.string(from: now)). Last summer = \(lastSummer)-06-01 to \(lastSummer)-08-31. "
            + "Last year = \(y - 1). The past week: \(week)."
    }

    /// The worker's plan (taste/src/taste/searcheval/engine.py): the typed words lead ("text"), the model's phrasings
    /// fan out ("queries"), and each filter is kept only when the request's own words back it, so the small model
    /// can't narrow a search to something nobody asked for.
    static func plan(_ u: Understanding, query: String) -> [String: Any] {
        let q = query.lowercased()
        func mentioned(_ s: String) -> Bool {
            s.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0.count >= 3 && q.contains($0) }
        }
        var seen: Set<String> = [q]
        var looks: [String] = []
        for l in u.looks {
            let t = l.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            if !t.isEmpty, seen.insert(t.lowercased()).inserted { looks.append(t) }
        }
        var plan: [String: Any] = ["text": query, "queries": Array(looks.prefix(4))]
        // places: proper names as typed ("Yosemite"); a lower-case one the library knows comes from the quick step
        let people = u.people.filter(mentioned), places = u.places.filter { capitalized($0, in: query) }
        if !people.isEmpty { plan["people"] = people }
        if !places.isEmpty { plan["places"] = places }
        if q.range(of: timeWords, options: .regularExpression) != nil {
            if let d = day(u.from) { plan["date_from"] = d }
            if let d = day(u.to) { plan["date_to"] = d }
        }
        if let a = plan["date_from"] as? String, let b = plan["date_to"] as? String, a > b { (plan["date_from"], plan["date_to"]) = (b, a) }
        let negated = q.range(of: #"\b(no|not|without|except|but no|minus)\b"#, options: .regularExpression) != nil
        if negated, let a = u.avoid?.trimmingCharacters(in: .whitespaces), !a.isEmpty { plan["avoid"] = a }
        if u.best, q.range(of: #"\b(good|best|beautiful|great|favou?rites?|nicest|top|stunning|frame)\b"#, options: .regularExpression) != nil {
            plan["quality"] = true
        }
        return plan
    }

    /// Words that say when; without one, the model's dates are a guess.
    private static let timeWords = #"\b(today|tonight|yesterday|last|this|past|ago|recent|recently|week|weekend|month|year|"#
        + #"spring|summer|fall|autumn|winter|christmas|easter|thanksgiving|halloween|new year|"#
        + #"mon|tue|wed|thu|fri|monday|tuesday|wednesday|thursday|friday|saturday|sunday|"#
        + #"jan|feb|apr|may|jun|jul|aug|sep|sept|oct|nov|dec|january|february|march|april|june|july|august|"#
        + #"september|october|november|december|(19|20)\d\d)\b"#

    /// Some word of `name` (3+ letters) appears in the query starting with a capital letter.
    private static func capitalized(_ name: String, in query: String) -> Bool {
        let typed = Set(query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { $0.first?.isUppercase == true }.map { $0.lowercased() })
        return name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0.count >= 3 && typed.contains($0.lowercased()) }
    }

    /// A real calendar day as YYYY-MM-DD, else nil.
    private static func day(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), s.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; f.isLenient = false
        return f.date(from: s) != nil ? s : nil
    }

    private static func today() -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date())
    }
}
