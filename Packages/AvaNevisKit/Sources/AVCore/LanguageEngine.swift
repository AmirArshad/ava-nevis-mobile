import Foundation

// People choose languages. This file, and no other, says which engine takes each.

public extension EngineID {
    /// A recording whose language no engine takes now, or for which none was chosen. It keeps
    /// the language and waits: the queue never runs it.
    static let unassigned = EngineID(rawValue: "unassigned")
}

/// The language of one recording: a language, or finding it out.
public enum LanguagePick: Hashable, Codable, Sendable {
    case automatic
    case language(String)

    public var language: String? { if case .language(let code) = self { code } else { nil } }
}

public extension TranscriptionRequest {
    /// The language asked for, as it is shown and chosen.
    var pick: LanguagePick? {
        language.map(LanguagePick.language) ?? (engine == .parakeetV3 ? .automatic : nil)
    }

    /// What this request needs on the device. `nil` when no engine takes it.
    var asset: SpeechAsset? {
        switch engine {
        case .parakeetV3: .parakeet
        case .tinyASR: TinyASRLanguage.entry(for: language).map { .tinyASR($0.model) }
        case .appleSpeech: language.map(SpeechAsset.appleSpeech)
        default: nil
        }
    }
}

/// What has to be on the device before a language can be transcribed.
public enum SpeechAsset: Hashable, Sendable {
    case parakeet
    case tinyASR(ModelID)
    /// Apple's pack for this language.
    case appleSpeech(String)
}

public struct EngineTable: Hashable, Sendable {
    /// What the system offers Apple Speech on this device, as BCP 47 codes. `nil`: it has not
    /// said yet. Whatever depends on that has no engine until it has.
    public var apple: [String]?
    /// What the person chose for a language instead of the standard one. It counts only while
    /// the engine knows the language.
    public var chosen: [String: EngineID]
    public var tiny: [TinyASRLanguage]

    public init(apple: [String]?, chosen: [String: EngineID] = [:], tiny: [TinyASRLanguage] = TinyASRLanguage.offered) {
        self.apple = apple
        self.chosen = chosen
        self.tiny = tiny
    }

    /// The desktop's list (`PARAKEET_SUPPORTED_LANGUAGES`).
    public static let parakeetLanguages: Set<String> = [
        "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu",
        "it", "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
    ]
    private static let appleFirst: Set<String> = ["ja", "ko", "zh", "yue"]
    /// Parakeet and Apple Speech are equally good.
    fileprivate static let either: Set<String> = ["en", "de", "fr", "it", "es", "pt"]
    /// What Parakeet does well by itself: only these can be found out.
    private static let detectable = either.union(["ru", "uk", "pl", "nl", "sv", "da", "hu", "hr", "ro", "mt"])

    /// `en` for `en-GB`.
    public static func base(_ code: String) -> String {
        Locale.Language(identifier: code.replacing("_", with: "-")).languageCode?.identifier ?? code
    }

    public func offersApple(_ language: String) -> Bool {
        let base = Self.base(language)
        return apple?.contains { Self.base($0) == base } ?? false
    }

    /// Whether `engine` can write this language. Apple Speech: as far as the system has said.
    public func knows(_ engine: EngineID, _ language: String) -> Bool {
        switch engine {
        case .parakeetV3: Self.parakeetLanguages.contains(Self.base(language))
        case .tinyASR: TinyASRLanguage.entry(for: language, in: tiny) != nil
        case .appleSpeech: offersApple(language)
        default: false
        }
    }

    /// Who takes it: the one chosen for it, else the standard one. `nil`: nobody takes it here.
    public func engine(for language: String) -> EngineID? {
        guard let choice = chosen[language] else { return standard(for: language) }
        // Chosen, and the system has not said yet whether it has the language: nobody else
        // takes it meanwhile.
        if choice == .appleSpeech, apple == nil { return nil }
        return knows(choice, language) ? choice : standard(for: language)
    }

    /// The one the app takes by itself.
    public func standard(for language: String) -> EngineID? {
        let base = Self.base(language)
        let system = offersApple(language)
        if Self.appleFirst.contains(base), system || apple == nil { return system ? .appleSpeech : nil }
        if knows(.tinyASR, language) { return .tinyASR }
        if knows(.parakeetV3, language) { return .parakeetV3 }
        return system ? .appleSpeech : nil
    }

    /// Everyone who knows the language, the standard one first.
    public func engines(for language: String) -> [EngineID] {
        let standard = standard(for: language)
        let others = [EngineID.parakeetV3, .appleSpeech, .tinyASR].filter { $0 != standard && knows($0, language) }
        return (standard.map { [$0] } ?? []) + others
    }

    /// For certain: not while the system has not said what it offers.
    public func isUnsupported(_ language: String) -> Bool { apple != nil && engine(for: language) == nil }

    public func request(for language: String) -> TranscriptionRequest {
        TranscriptionRequest(engine: engine(for: language) ?? .unassigned, language: language)
    }

    public func allowsAutomatic(_ languages: [String]) -> Bool {
        !languages.isEmpty && languages.allSatisfy { Self.detectable.contains(Self.base($0)) && engine(for: $0) == .parakeetV3 }
    }

    /// What a new recording starts on. `nil` without a chosen language.
    public func start(_ languages: [String], usual: String?) -> LanguagePick? {
        if allowsAutomatic(languages) { return .automatic }
        return (usual ?? languages.first).map(LanguagePick.language)
    }

    public func asset(for language: String) -> SpeechAsset? { engine(for: language).flatMap { asset($0, for: language) } }

    /// What `engine` needs for this language. `nil` when it does not know it.
    public func asset(_ engine: EngineID, for language: String) -> SpeechAsset? {
        guard knows(engine, language) else { return nil }
        return switch engine {
        case .parakeetV3: .parakeet
        case .tinyASR: TinyASRLanguage.entry(for: language, in: tiny).map { .tinyASR($0.model) }
        case .appleSpeech: .appleSpeech(language)
        default: nil
        }
    }

    /// Each asset once, in the order of the languages that need it.
    public func downloads(for languages: [String]) -> [(asset: SpeechAsset, languages: [String])] {
        var found: [(asset: SpeechAsset, languages: [String])] = []
        for language in languages {
            guard let asset = asset(for: language) else { continue }
            if let index = found.firstIndex(where: { $0.asset == asset }) {
                found[index].languages.append(language)
            } else {
                found.append((asset, [language]))
            }
        }
        return found
    }

    public func isWeak(_ language: String) -> Bool {
        engine(for: language) == .tinyASR && TinyASRLanguage.entry(for: language, in: tiny)?.isWeak == true
    }
}

/// The person's languages, as stored.
public struct LanguageSettings: Hashable, Codable, Sendable {
    /// An engine and a language chosen before the languages could be. It goes on as it was
    /// until the languages are edited.
    public struct Kept: Hashable, Codable, Sendable {
        /// `nil`: the person wanted no engine.
        public var engine: EngineID?
        public var language: String?

        public init(engine: EngineID?, language: String?) {
            self.engine = engine
            self.language = language
        }
    }

    public private(set) var languages: [String] = []
    public private(set) var usual: String?
    /// The engine for a language where it is not the standard one.
    public private(set) var chosen: [String: EngineID] = [:]
    public private(set) var kept: Kept?

    public init() {}

    private enum CodingKeys: String, CodingKey { case languages, usual, chosen, kept }
    /// Until build 5: one engine for every language that Parakeet and Apple Speech do equally well.
    private enum EarlierKeys: String, CodingKey { case preferred }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        languages = try values.decode([String].self, forKey: .languages)
        usual = try values.decodeIfPresent(String.self, forKey: .usual)
        kept = try values.decodeIfPresent(Kept.self, forKey: .kept)
        if let stored = try values.decodeIfPresent([String: EngineID].self, forKey: .chosen) {
            chosen = stored
        } else if try decoder.container(keyedBy: EarlierKeys.self).decodeIfPresent(EngineID.self, forKey: .preferred) == .appleSpeech {
            keepAppleSpeech()
        }
    }

    private mutating func keepAppleSpeech() {
        for language in languages where EngineTable.either.contains(EngineTable.base(language)) { chosen[language] = .appleSpeech }
    }

    /// From what earlier versions stored.
    public static func reading(engine: EngineID?, language: String?, firstLaunchDone: Bool) -> LanguageSettings {
        var settings = LanguageSettings()
        // Somebody who skipped first launch and somebody who took the engine away look alike,
        // and both keep "no engine".
        guard engine != nil || language != nil || firstLaunchDone else { return settings }
        settings.kept = Kept(engine: engine, language: language)
        settings.languages = language.map { [$0] } ?? []
        settings.usual = language
        if engine == .appleSpeech { settings.keepAppleSpeech() }
        return settings
    }

    public mutating func add(_ language: String) {
        kept = nil
        if !languages.contains(language) { languages.append(language) }
        if usual == nil { usual = languages.first }
    }

    /// After the usual one the next in the list takes over. The language's own choice goes too.
    public mutating func remove(_ language: String) {
        guard let index = languages.firstIndex(of: language) else { return }
        kept = nil
        languages.remove(at: index)
        chosen[language] = nil
        if usual == language { usual = index < languages.count ? languages[index] : languages.first }
    }

    public mutating func setUsual(_ language: String) {
        guard languages.contains(language) else { return }
        kept = nil
        usual = language
    }

    /// Another engine for one language. The standard one is no choice of its own: the language
    /// follows the app again. One that does not know the language changes nothing.
    public mutating func choose(_ engine: EngineID, for language: String, table: EngineTable) {
        guard languages.contains(language), table.knows(engine, language) else { return }
        kept = nil
        chosen[language] = engine == table.standard(for: language) ? nil : engine
    }

    /// Each download once: what the languages need, or what an earlier choice goes on with.
    public func downloads(_ table: EngineTable) -> [(asset: SpeechAsset, languages: [String])] {
        guard let kept else { return own(table).downloads(for: languages) }
        guard let engine = kept.engine, let asset = TranscriptionRequest(engine: engine, language: kept.language).asset else { return [] }
        return [(asset, kept.language.map { [$0] } ?? [])]
    }

    /// What `language` needs and no other language would after it is gone. The packs of two
    /// languages from Apple can be the same one: only the system knows that.
    public func freed(byRemoving language: String, table: EngineTable) -> SpeechAsset? {
        guard languages.contains(language),
              let asset = downloads(table).first(where: { $0.languages.contains(language) })?.asset else { return nil }
        var after = self
        after.remove(language)
        return after.downloads(table).contains { $0.asset == asset } ? nil : asset
    }

    /// The caller's table with the choices kept here, so that no caller has to put them in.
    private func own(_ table: EngineTable) -> EngineTable {
        var own = table
        own.chosen = chosen
        return own
    }

    /// What a new recording starts on. `nil`: nothing is chosen.
    public func start(_ table: EngineTable) -> LanguagePick? {
        guard let kept else { return own(table).start(languages, usual: usual) }
        if let language = kept.language { return .language(language) }
        return kept.engine == .parakeetV3 ? .automatic : nil
    }

    public func offersAutomatic(_ table: EngineTable) -> Bool {
        start(table) == .automatic || own(table).allowsAutomatic(languages)
    }

    /// The choice for a new recording: the start choice where nothing was chosen, or where
    /// Automatic was and the languages have changed since.
    public func valid(_ pick: LanguagePick?, _ table: EngineTable) -> LanguagePick? {
        guard let pick, pick != .automatic || offersAutomatic(table) else { return start(table) }
        return pick
    }

    /// What to ask of the queue for a recording.
    /// - Parameter pick: chosen for this recording; `nil`: the start choice.
    public func request(for pick: LanguagePick?, table: EngineTable) -> TranscriptionRequest? {
        let pick = valid(pick, table)
        if let kept, pick == start(table) {
            if let engine = kept.engine { return TranscriptionRequest(engine: engine, language: kept.language) }
            return kept.language.map { TranscriptionRequest(engine: .unassigned, language: $0) }
        }
        guard let pick else { return nil }
        // Somebody who wanted no engine gets none before they edit their languages.
        if let kept, kept.engine == nil { return TranscriptionRequest(engine: .unassigned, language: pick.language) }
        return switch pick {
        case .automatic: TranscriptionRequest(engine: .parakeetV3)
        case .language(let language): own(table).request(for: language)
        }
    }
}
