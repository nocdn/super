import CoreGraphics
import Combine
import Foundation
import SQLite3
import Security
import SwiftUI

/// The one Dictate dictionary, shared by every provider that can bias
/// recognition toward custom terms: comma-separated input parsing,
/// validation, per-provider limits, and the one-time copy-over from the
nonisolated enum DictateDictionary {
    /// What a provider accepts. `nil` limits mean the provider has none.
    struct Limits: Equatable, Sendable {
        let maximumTerms: Int
        let maximumTotalCharacters: Int?
        /// Deepgram caps tokens, not characters; estimated conservatively.
        let maximumEstimatedTokens: Int?
    }

    /// Providers whose API takes a dictionary, with their documented caps.
    /// Smallest.ai only documents keyword boosting for Pulse (not Pulse Pro),
    /// OpenRouter only forwards it through provider-specific JSON options,
    /// and Parakeet and Cartesia's batch fallback have no such input.
    static func limits(for provider: DictateProvider, modelID: String? = nil) -> Limits? {
        switch provider {
            return Limits(maximumTerms: maximumPhraseCount, maximumTotalCharacters: nil, maximumEstimatedTokens: nil)
        case .cartesia:
            return Limits(maximumTerms: 100, maximumTotalCharacters: 1_200, maximumEstimatedTokens: nil)
        case .assemblyAI, .assemblyAISync, .assemblyAIRealtime:
            return Limits(maximumTerms: 100, maximumTotalCharacters: 8_000, maximumEstimatedTokens: nil)
        case .deepgram:
            return Limits(maximumTerms: 100, maximumTotalCharacters: nil, maximumEstimatedTokens: 500)
        case .fishAudio:
            // Fish caps `context.terms` at 100, each up to 32 characters;
            // longer entries are skipped when the config is built.
            return Limits(maximumTerms: 100, maximumTotalCharacters: nil, maximumEstimatedTokens: nil)
        case .mistral:
            // Context bias shares the model's window with the audio and has
            // no documented cap; Super keeps it to Deepgram-sized lists.
            return Limits(maximumTerms: 100, maximumTotalCharacters: nil, maximumEstimatedTokens: 1_000)
        case .localParakeet:
            guard modelID == DictateProviderCatalog.graniteLocal.id else { return nil }
            // IBM supports 2,000 keywords. Keep the live prompt short; the
            // worker also enforces an exact 256-token budget with its tokenizer.
            return Limits(maximumTerms: 2_000, maximumTotalCharacters: nil, maximumEstimatedTokens: 256)
        case .openRouter, .smallestAI, .microsoftMAI, .apple, .elevenLabs:
            // MAI's realtime socket has no phrase-list input, and Apple's
            // SpeechTranscriber ignores contextual strings. ElevenLabs'
            // keyterms cost extra and the cleanup already gets the words.
            return nil
        }
    }

    /// Deepgram's keyterm prompting is a Nova-3 feature.
    static func isSupported(provider: DictateProvider, modelID: String) -> Bool {
        guard limits(for: provider, modelID: modelID) != nil else { return false }
        if provider == .deepgram {
            return modelID == DictateProviderCatalog.nova3.id
        }
        return true
    }

    /// The leading terms that fit the provider's caps, in dictionary order,
    /// so an oversized dictionary degrades instead of failing the request.
    static func terms(_ words: [String], for provider: DictateProvider, modelID: String? = nil) -> [String] {
        guard let limits = limits(for: provider, modelID: modelID) else { return [] }
        var selected: [String] = []
        var characters = 0
        var tokens = 0
        for word in words {
            guard selected.count < limits.maximumTerms else { break }
            let nextCharacters = characters + word.count
            let nextTokens = tokens + estimatedTokens(word)
            if let cap = limits.maximumTotalCharacters, nextCharacters > cap { break }
            if let cap = limits.maximumEstimatedTokens, nextTokens > cap { break }
            selected.append(word)
            characters = nextCharacters
            tokens = nextTokens
        }
        return selected
    }

    /// Roughly one token per three characters, at least one per word.
    static func estimatedTokens(_ term: String) -> Int {
        let words = term.split(whereSeparator: \.isWhitespace).count
        return max(words, (term.count + 2) / 3)
    }

    static let maximumPhraseLength = 255
    static let maximumPhraseCount = 500

    struct Addition: Sendable, Equatable {
        let phrase: String
        let words: [String]
        let wasAdded: Bool
    }

    enum AdditionError: LocalizedError {
        case emptySelection, invalidSelection, tooLong, dictionaryFull, unfinishedEdit

        var errorDescription: String? {
            switch self {
            case .emptySelection: return "Select a word or phrase first."
            case .invalidSelection: return "Select one word or a short phrase on a single line, without commas."
            case .tooLong: return "Dictionary entries can contain at most 255 characters."
            case .dictionaryFull: return "Your Dictation Dictionary is full (500 entries)."
            case .unfinishedEdit: return "Finish editing your Dictionary in Super settings first."
            }
        }
    }

    /// A selection is one entry, never a comma-separated batch. Preserve the
    /// current editor draft on error and avoid duplicates across case or NFC.
    static func addingSelection(_ selection: String, to input: String) throws -> Addition {
        let phrase = selection.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !phrase.isEmpty else { throw AdditionError.emptySelection }
        guard phrase.count <= maximumPhraseLength else { throw AdditionError.tooLong }
        guard !phrase.contains(","), !phrase.contains(where: { $0.isNewline }),
              !phrase.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw AdditionError.invalidSelection
        }
        let existing = parse(input)
        guard existing.isValid else { throw AdditionError.unfinishedEdit }
        if let duplicate = existing.words.first(where: {
            $0.precomposedStringWithCanonicalMapping.compare(phrase, options: .caseInsensitive) == .orderedSame
        }) {
            return Addition(phrase: duplicate, words: existing.words, wasAdded: false)
        }
        guard existing.words.count < maximumPhraseCount else { throw AdditionError.dictionaryFull }
        return Addition(phrase: phrase, words: existing.words + [phrase], wasAdded: true)
    }

    /// Words from a comma-separated list: duplicates collapse, order is
    /// kept. Invalid while any segment is empty (stray, doubled, or
    /// trailing commas), a phrase spans lines, or a phrase exceeds the
    /// limit — so the editor can tint the field red while typing.
    static func parse(_ text: String) -> (words: [String], isValid: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ([], true) }
        var words: [String] = []
        var isValid = true
        for segment in trimmed.components(separatedBy: ",") {
            let phrase = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if phrase.isEmpty {
                isValid = false
                continue
            }
            if phrase.count > maximumPhraseLength
                || phrase.contains(where: { $0.isNewline }) {
                isValid = false
                continue
            }
            if !words.contains(phrase) {
                words.append(phrase)
            }
        }
        if words.count > maximumPhraseCount {
            isValid = false
        }
        return (words, isValid)
    }

    /// app's local database, read-only, for the first-run copy-over.
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [String] {
        let databasePath = home.appendingPathComponent(
        ).path
        guard FileManager.default.fileExists(atPath: databasePath) else {
            return []
        }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(
            databasePath,
            &handle,
            SQLITE_OPEN_READONLY,
            nil
        ) == SQLITE_OK, let handle else {
            if let handle {
                sqlite3_close(handle)
            }
            return []
        }
        defer { sqlite3_close(handle) }
        let query = """
        SELECT phrase FROM Dictionary
        WHERE isDeleted = 0 AND isSnippet = 0
          AND teamDictionaryId = '00000000-0000-0000-0000-000000000000'
        ORDER BY phrase COLLATE NOCASE
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil)
            == SQLITE_OK, let statement else {
            return []
        }
        defer { sqlite3_finalize(statement) }
        var phrases: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 0) else {
                continue
            }
            let phrase = String(cString: text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !phrase.isEmpty {
                phrases.append(phrase)
            }
        }
        return phrases
    }
}

nonisolated enum DictateProvider: String, CaseIterable, Identifiable, Sendable {
    case openRouter = "openrouter"
    case smallestAI = "smallest-ai"
    case deepgram
    case cartesia
    case microsoftMAI = "microsoft-mai"
    case mistral
    case fishAudio = "fish-audio"
    case elevenLabs = "elevenlabs"
    case assemblyAI = "assemblyai"
    case assemblyAISync = "assemblyai-sync"
    case assemblyAIRealtime = "assemblyai-realtime"
    case apple
    case localParakeet = "local-parakeet"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .smallestAI: return "Smallest.ai"
        case .deepgram: return "Deepgram"
        case .cartesia: return "Cartesia"
        case .microsoftMAI: return "Microsoft AI"
        case .mistral: return "Mistral"
        case .fishAudio: return "Fish Audio"
        case .elevenLabs: return "ElevenLabs"
        case .assemblyAI: return "AssemblyAI"
        case .assemblyAISync: return "AssemblyAI Sync"
        case .assemblyAIRealtime: return "AssemblyAI Realtime"
        case .apple: return "Apple (on-device)"
        case .localParakeet: return "Local (on-device)"
        }
    }

    var apiKeyLabel: String {
        switch self {
        case .assemblyAISync, .assemblyAIRealtime:
            // All AssemblyAI modes share one stored key.
            return "AssemblyAI API Key"
        default:
            return "\(displayName) API Key"
        }
    }

    var apiKeyTitle: String {
        apiKeyLabel
    }

    /// Keychain account backing this provider. Sync and Realtime share AssemblyAI's
    /// account so the existing key just works.
    var keychainAccount: DictateProvider {
        switch self {
        case .assemblyAISync, .assemblyAIRealtime: return .assemblyAI
        default: return self
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        default: return true
        }
    }

    /// Online vs forced-local split for the settings switch. Parakeet is
    /// intentionally not in the provider picker; the switch is its path.
    var isLocal: Bool {
        switch self {
        case .localParakeet: return true
        default: return false
        }
    }

    /// Providers shown in the picker. Parakeet has its own Online-models
    /// switch, and AssemblyAI Sync and Realtime live behind its mode
    /// dropdown — they stay real providers
    /// internally so stored selections keep working.
    nonisolated static var pickerProviders: [DictateProvider] {
        allCases.filter { !$0.isLocal && $0 != .assemblyAISync && $0 != .assemblyAIRealtime }
    }
}

/// Pure transition for the Online-models switch. The switch is derived
/// (on iff the provider is online); flipping it moves provider while
/// remembering the last online choice for the way back.
nonisolated enum DictateOnlineMode {
    static func toggled(
        current: DictateProvider,
        lastOnline: DictateProvider,
        on: Bool
    ) -> (provider: DictateProvider, lastOnline: DictateProvider) {
        let lastOnline = lastOnline.isLocal ? .assemblyAI : lastOnline
        if on {
            // Restoring online: back to the remembered choice (or stay).
            return current.isLocal ? (lastOnline, lastOnline) : (current, current)
        } else {
            // Forcing local: remember the online choice for the way back.
            return (.localParakeet, current.isLocal ? lastOnline : current)
        }
    }
}

/// Languages documented for MAI-Transcribe-2-Streaming. Automatic keeps
/// multilingual dictation available; a language can be pinned when needed.
nonisolated enum DictateMicrosoftMAILanguage: String, CaseIterable, Identifiable, Sendable {
    case automatic = ""
    case english = "en"
    case polish = "pl"
    case afrikaans = "af"
    case arabic = "ar"
    case assamese = "as"
    case azerbaijani = "az"
    case bulgarian = "bg"
    case bengali = "bn"
    case bosnian = "bs"
    case catalan = "ca"
    case czech = "cs"
    case danish = "da"
    case german = "de"
    case greek = "el"
    case spanish = "es"
    case estonian = "et"
    case persian = "fa"
    case finnish = "fi"
    case filipino = "fil"
    case french = "fr"
    case galician = "gl"
    case gujarati = "gu"
    case hebrew = "he"
    case hindi = "hi"
    case hungarian = "hu"
    case armenian = "hy"
    case indonesian = "id"
    case icelandic = "is"
    case italian = "it"
    case japanese = "ja"
    case kazakh = "kk"
    case kannada = "kn"
    case korean = "ko"
    case lithuanian = "lt"
    case latvian = "lv"
    case macedonian = "mk"
    case malayalam = "ml"
    case marathi = "mr"
    case malay = "ms"
    case norwegian = "nb"
    case nepali = "ne"
    case dutch = "nl"
    case odia = "or"
    case punjabi = "pa"
    case portuguese = "pt"
    case romanian = "ro"
    case russian = "ru"
    case slovak = "sk"
    case slovenian = "sl"
    case swedish = "sv"
    case swahili = "sw"
    case tamil = "ta"
    case telugu = "te"
    case thai = "th"
    case turkish = "tr"
    case ukrainian = "uk"
    case urdu = "ur"
    case vietnamese = "vi"
    case cantonese = "yue"
    case chinese = "zh"

    var id: String { rawValue }
    var code: String? { self == .automatic ? nil : rawValue }
    var displayName: String {
        self == .automatic ? "Automatic" : Locale(identifier: "en").localizedString(forLanguageCode: rawValue) ?? rawValue
    }
}

/// Spoken language for Mistral's Voxtral, sent as `language` on the
/// realtime socket and the batch fallback. Pinning it is more accurate than
/// automatic detection, which suits mixed-language speech.
nonisolated enum DictateMistralLanguage: String, CaseIterable, Identifiable, Sendable {
    case automatic = ""
    case english = "en"
    case polish = "pl"
    case german = "de"
    case french = "fr"
    case spanish = "es"
    case italian = "it"
    case portuguese = "pt"
    case dutch = "nl"

    var id: String { rawValue }
    /// Nil lets Voxtral detect the language.
    var code: String? { self == .automatic ? nil : rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .english: return "English"
        case .polish: return "Polish"
        case .german: return "German"
        case .french: return "French"
        case .spanish: return "Spanish"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .dutch: return "Dutch"
        }
    }
}

/// How far Voxtral Realtime trails the audio (`target_streaming_delay_ms`).
/// Longer hears more context before committing words, so it is more
/// accurate; at key-up the trailing stretch still has to be transcribed.
/// Mistral's FLEURS chart: 6.4% WER at 480 ms, 6.0% at 960, 5.7% at 2,400.
nonisolated enum DictateMistralDelay: Int, CaseIterable, Identifiable, Sendable {
    case fast = 480
    case balanced = 960
    case accurate = 2_400

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .fast: return "Fastest (480 ms)"
        case .balanced: return "Balanced (960 ms)"
        case .accurate: return "Most accurate (2.4 s)"
        }
    }
}

/// Spoken language for Cartesia Ink, sent as `language` on the realtime
/// socket and the batch fallback. Ink 2 and Ink Preview support these five.
nonisolated enum DictateCartesiaLanguage: String, CaseIterable, Identifiable, Sendable {
    case english = "en"
    case french = "fr"
    case hindi = "hi"
    case japanese = "ja"
    case spanish = "es"

    var id: String { rawValue }
    var code: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .french: return "French"
        case .hindi: return "Hindi"
        case .japanese: return "Japanese"
        case .spanish: return "Spanish"
        }
    }
}

/// AssemblyAI endpoint selection. Sync variants also set the cleanup flag;
/// Dictation and Realtime preserve their existing cleanup settings.
nonisolated enum DictateAssemblyAIMode: String, CaseIterable, Identifiable, Sendable {
    case dictation
    case sync
    case syncLocal
    case realtime

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dictation: return "Dictation API"
        case .sync: return "Sync"
        case .syncLocal: return "Sync + cleanup"
        case .realtime: return "Realtime 3.7"
        }
    }

    static func current(
        provider: DictateProvider,
        cleanupEnabled: Bool
    ) -> Self? {
        switch provider {
        case .assemblyAIRealtime:
            return .realtime
        case .assemblyAI:
            return .dictation
        case .assemblyAISync:
            return cleanupEnabled ? .syncLocal : .sync
        default:
            return nil
        }
    }

    /// Provider plus the cleanup flag to store. Dictation leaves the flag
    /// alone (nil) since cloud cleanup is inherent to it.
    func applied() -> (provider: DictateProvider, cleanupEnabled: Bool?) {
        switch self {
        case .realtime:
            return (.assemblyAIRealtime, nil)
        case .dictation:
            return (.assemblyAI, nil)
        case .sync:
            return (.assemblyAISync, false)
        case .syncLocal:
            return (.assemblyAISync, true)
        }
    }
}

/// Mutually exclusive visual feedback while recording and processing dictation.
nonisolated enum DictateIndicatorStyle: String, CaseIterable, Identifiable, Sendable {
    case bottom
    case followCursor = "follow-cursor"
    case windowGlow = "window-glow"

    static let defaultStyle: Self = .bottom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bottom: return "Bottom pill"
        case .followCursor: return "Cursor pill"
        case .windowGlow: return "Window glow"
        }
    }
}

/// How a model's transcript is cleaned up before pasting.
nonisolated enum DictateCleanupSupport: Sendable {
    /// The provider already returns cleaned-up text.
    case builtIn
    /// Verbatim text; the optional LLM cleanup can run over it.
    case optional
}

nonisolated struct DictateModel: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let cleanup: DictateCleanupSupport

    init(id: String, displayName: String, cleanup: DictateCleanupSupport = .optional) {
        self.id = id
        self.displayName = displayName
        self.cleanup = cleanup
    }
}

    let key: String
    let value: String

    var id: String { key }
}

    case ready
    case expired
    case missing
}

/// Every provider's models, each marked with how its transcript is
/// cleaned up. `.optional` models get the LLM cleanup switch.
nonisolated enum DictateProviderCatalog {
    static let maiTranscribe = DictateModel(
        id: "microsoft/mai-transcribe-2",
        displayName: "MAI Transcribe 2",
        cleanup: .optional
    )
    static let pulsePro = DictateModel(
        id: "pulse-pro",
        displayName: "Pulse Pro",
        cleanup: .optional
    )
    static let nova3 = DictateModel(
        id: "nova-3",
        displayName: "Nova-3",
        cleanup: .optional
    )
    static let nova2 = DictateModel(
        id: "nova-2",
        displayName: "Nova-2",
        cleanup: .optional
    )
    static let assemblyDictation = DictateModel(
        id: "dictation",
        displayName: "Dictation (Universal-3.5 Pro)",
        cleanup: .builtIn
    )
    static let assemblySyncLocal = DictateModel(
        id: "sync-s1mini",
        displayName: "Sync",
        cleanup: .optional
    )
        id: "dictation-formatted",
        displayName: "Dictation (formatted)",
        cleanup: .builtIn
    )
        id: "dictation-verbatim",
        displayName: "Dictation (verbatim)",
        cleanup: .optional
    )
    static let cartesiaInk2 = DictateModel(id: "ink-2", displayName: "Ink 2", cleanup: .optional)
    static let cartesiaInkPreview = DictateModel(id: "ink-preview", displayName: "Ink Preview", cleanup: .optional)
    static let maiTranscribe2Streaming = DictateModel(
        id: "MAI-Transcribe-2-Streaming",
        displayName: "MAI-Transcribe-2-Streaming",
        cleanup: .optional
    )
    static let voxtralRealtime3 = DictateModel(
        id: DictateMistral.realtimeModelID,
        displayName: "Voxtral Mini Transcribe Realtime 3",
        cleanup: .optional
    )
    static let fishTranscribeStream1 = DictateModel(
        id: DictateFishAudio.realtimeModelID,
        displayName: "Transcribe Stream 1 (Preview)",
        cleanup: .optional
    )
    static let assemblyRealtime = DictateModel(
        id: DictateAssemblyAIRealtime.modelID,
        displayName: "STT 3.7 Realtime",
        cleanup: .optional
    )
    static let assemblyRealtimeAgent = DictateModel(
        id: DictateAssemblyAIRealtime.agentModelID,
        displayName: "STT 3.7 Realtime-Agent",
        cleanup: .optional
    )
    static let scribeV3Live = DictateModel(
        id: DictateElevenLabs.realtimeModelID,
        displayName: "Scribe v3 Live",
        cleanup: .optional
    )
    static let appleSpeechTranscriber = DictateModel(
        id: "apple-speech-transcriber",
        displayName: "SpeechTranscriber",
        cleanup: .optional
    )
    static let parakeetLocal = DictateModel(
        id: "parakeet-tdt-0.6b-v3",
        displayName: "Parakeet TDT 0.6B v3 (on-device)",
        cleanup: .optional
    )

    // Phonon 2.5 since October 2026; the id stays so existing selections carry over.
    static let phononLocal = DictateModel(
        id: "phonon-2",
        displayName: "Phonon 2.5 (Neural Engine, English)",
        cleanup: .optional
    )

    static let barkProLocal = DictateModel(
        id: "bark-3.0-pro",
        displayName: "Bark 3.0 Pro (GPU, English)",
        cleanup: .optional
    )

    static let graniteLocal = DictateModel(
        id: "granite-speech-5.0-2b",
        displayName: "Granite Speech 5.0 2B (GPU)",
        cleanup: .optional
    )

    static let cohereNanoLocal = DictateModel(
        id: DictateCohereModel.nano.rawValue,
        displayName: "Cohere Transcribe 2 Nano",
        cleanup: .optional
    )
    static let cohereFullLocal = DictateModel(
        id: DictateCohereModel.full.rawValue,
        displayName: "Cohere Transcribe 2 2B",
        cleanup: .optional
    )

    static func models(for provider: DictateProvider) -> [DictateModel] {
        switch provider {
        case .openRouter: return [maiTranscribe]
        case .smallestAI: return [pulsePro]
        case .microsoftMAI: return [maiTranscribe2Streaming]
        case .mistral: return [voxtralRealtime3]
        case .fishAudio: return [fishTranscribeStream1]
        case .elevenLabs: return [scribeV3Live]
        case .deepgram: return [nova3, nova2]
        case .cartesia: return [cartesiaInk2, cartesiaInkPreview]
        case .assemblyAI: return [assemblyDictation]
        case .assemblyAISync: return [assemblySyncLocal]
        case .assemblyAIRealtime: return [assemblyRealtime, assemblyRealtimeAgent]
        case .apple: return [appleSpeechTranscriber]
        case .localParakeet: return [parakeetLocal, phononLocal, barkProLocal, graniteLocal, cohereNanoLocal, cohereFullLocal]
        }
    }

    static func defaultModelID(for provider: DictateProvider) -> String {
        models(for: provider)[0].id
    }

    /// OpenRouter models are discovered at runtime; all are verbatim
    /// transcription models.
    static func cleanup(provider: DictateProvider, modelID: String) -> DictateCleanupSupport {
        if let model = models(for: provider).first(where: { $0.id == modelID }) {
            return model.cleanup
        }
        return provider == .openRouter ? .optional : .builtIn
    }
}

nonisolated enum DictateOpenRouterModelMigration {
    private static let previousDefaultModelID = "microsoft/mai-transcribe-1.5"

    static func storedModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if modelID.isEmpty || modelID == previousDefaultModelID {
            return DictateProviderCatalog.maiTranscribe.id
        }
        return modelID
    }

    static func shouldPersistMigration(_ value: String?) -> Bool {
        value?.trimmingCharacters(in: .whitespacesAndNewlines)
            == previousDefaultModelID
    }
}

nonisolated struct DictateOpenRouterModelReconciliation: Equatable, Sendable {
    let models: [DictateModel]
    let selectedModelID: String
}

nonisolated enum DictateOpenRouterModelReconciler {
    static func fallbackModels(preserving selectedModelID: String) -> [DictateModel] {
        let selectedModelID = normalizedModelID(selectedModelID)
        var fallback: [DictateModel] = []
        if !selectedModelID.isEmpty,
           selectedModelID != DictateProviderCatalog.maiTranscribe.id {
            fallback.append(
                DictateModel(
                    id: selectedModelID,
                    displayName: selectedModelID
                )
            )
        }
        return mergedWithOfficialDefault(fallback)
    }

    static func reconcileSuccessfulDiscovery(
        _ discovered: [DictateModel],
        selectedModelID: String
    ) -> DictateOpenRouterModelReconciliation {
        let selectedModelID = normalizedModelID(selectedModelID)
        var candidates = discovered
        if !selectedModelID.isEmpty,
           !candidates.contains(where: { $0.id == selectedModelID }) {
            candidates.append(
                DictateModel(id: selectedModelID, displayName: selectedModelID)
            )
        }
        let models = mergedWithOfficialDefault(candidates)
        let reconciledModelID = selectedModelID.isEmpty
            ? DictateProviderCatalog.maiTranscribe.id
            : selectedModelID
        return DictateOpenRouterModelReconciliation(
            models: models,
            selectedModelID: reconciledModelID
        )
    }

    private static func mergedWithOfficialDefault(
        _ discovered: [DictateModel]
    ) -> [DictateModel] {
        var modelsByID: [String: DictateModel] = [:]
        for model in discovered where !model.id.isEmpty {
            modelsByID[model.id] = model
        }
        modelsByID[DictateProviderCatalog.maiTranscribe.id] =
            DictateProviderCatalog.maiTranscribe

        return modelsByID.values.sorted { lhs, rhs in
            let lhsIsDefault = lhs.id == DictateProviderCatalog.maiTranscribe.id
            let rhsIsDefault = rhs.id == DictateProviderCatalog.maiTranscribe.id
            if lhsIsDefault != rhsIsDefault { return lhsIsDefault }
            let comparison = lhs.displayName.localizedCaseInsensitiveCompare(
                rhs.displayName
            )
            return comparison == .orderedSame
                ? lhs.id < rhs.id
                : comparison == .orderedAscending
        }
    }

    private static func normalizedModelID(_ modelID: String) -> String {
        modelID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

nonisolated struct DictateProviderConfiguration: Sendable {
    let provider: DictateProvider
    let modelID: String
    let apiKey: String
    /// user opted into "Share window context" at key-release time.
    /// The shared dictionary, already trimmed to this provider's limits.
    var dictionary: [String] = []
    var recordingID: UUID?
    /// Foundry resource and deployment for Microsoft MAI.
    var microsoftMAITarget: DictateMicrosoftMAITarget?
    var microsoftMAILanguage: DictateMicrosoftMAILanguage = .automatic
    var cartesiaLanguage: DictateCartesiaLanguage = .english
    var mistralLanguage: DictateMistralLanguage = .english
    /// Apple speech locale; empty follows the system language.
    var appleLocaleIdentifier = ""

    init(provider: DictateProvider, modelID: String, apiKey: String) {
        self.provider = provider
        self.modelID = modelID
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class DictatePreferences: ObservableObject {
    static let shared = DictatePreferences()

    @Published var provider: DictateProvider {
        didSet {
            guard provider != oldValue else { return }
            defaults.set(provider.rawValue, forKey: PreferenceKey.provider)
            updateLocalModelSelection()
            if !provider.isLocal {
                lastOnlineProvider = provider
                defaults.set(provider.rawValue, forKey: PreferenceKey.lastOnlineProvider)
            }
            if provider == .openRouter {
                refreshOpenRouterModels()
            } else {
                cancelOpenRouterModelDiscovery()
            }
            prepareCleanup()
            if provider == .assemblyAISync {
                // Start the model fetch now so it isn't first paid for
                // mid-dictation: downloads in the background, rewrite
                // falls back to verbatim until ready.
                Task {
                    await DictateS1MiniServer.shared.ensureReady()
                }
            }
            }
        }
    }
    @Published var recordingSoundsEnabled: Bool {
        didSet {
            defaults.set(
                recordingSoundsEnabled,
                forKey: PreferenceKey.recordingSoundsEnabled
            )
        }
    }
    @Published private(set) var recordingSoundVolumePercent: Int
    /// Record in the SuperMicrophone helper with the Mac's microphone, so
    /// dictating doesn't take AirPods from the iPhone.
    @Published var keepsAirPodsOnOtherDevices: Bool {
        didSet {
            defaults.set(keepsAirPodsOnOtherDevices, forKey: PreferenceKey.keepsAirPodsOnOtherDevices)
        }
    }

    func setRecordingSoundVolumePercent(_ percent: Int) {
        guard (1...100).contains(percent), percent != recordingSoundVolumePercent else { return }
        recordingSoundVolumePercent = percent
        defaults.set(percent, forKey: PreferenceKey.recordingSoundVolumePercent)
    }

    @Published var copyTranscriptToClipboard: Bool {
        didSet {
            defaults.set(
                copyTranscriptToClipboard,
                forKey: PreferenceKey.copyTranscriptToClipboard
            )
        }
    }
    @Published var indicatorStyle: DictateIndicatorStyle {
        didSet {
            defaults.set(indicatorStyle.rawValue, forKey: PreferenceKey.indicatorStyle)
        }
    }
    /// Providers whose verbatim models get the LLM cleanup before pasting.
    /// Off by default for each. Also picks the AssemblyAI Sync mode.
    @Published private(set) var cleanupEnabledProviders: Set<DictateProvider>

    func isCleanupEnabled(for provider: DictateProvider) -> Bool {
        cleanupEnabledProviders.contains(provider)
    }

    func setCleanupEnabled(_ enabled: Bool, for provider: DictateProvider) {
        guard isCleanupEnabled(for: provider) != enabled else { return }
        if enabled {
            cleanupEnabledProviders.insert(provider)
        } else {
            cleanupEnabledProviders.remove(provider)
        }
        defaults.set(enabled, forKey: PreferenceKey.cleanupEnabled(for: provider))
        // Load S1-mini or open the Groq connection now, not mid-dictation.
        prepareCleanup()
    }

    /// Whether the current provider and model offer the LLM cleanup.
    var cleanupAvailable: Bool {
        DictateProviderCatalog.cleanup(provider: provider, modelID: currentModelID) == .optional
    }

    /// Whether the LLM cleanup runs on the next dictation.
    var cleanupActive: Bool {
        cleanupAvailable && isCleanupEnabled(for: provider)
    }

    /// Model used by the LLM cleanup, shared by every provider.
    @Published var cleanupModel: DictateCleanupModel {
        didSet {
            defaults.set(cleanupModel.rawValue, forKey: PreferenceKey.cleanupModel)
            prepareCleanup()
        }
    }
    /// Cleans up short dictations (`DictateCloudCleanup.onDeviceCharacterLimit`)
    /// with Super Cleanup on this Mac instead of the cloud service, when it
    /// is installed: they cost a full cloud prompt for a few words, and
    /// Super Cleanup takes about 70 ms for them against about 280 ms.
    @Published var shortCleanupOnDevice: Bool {
        didSet {
            defaults.set(shortCleanupOnDevice, forKey: PreferenceKey.shortCleanupOnDevice)
            prepareCleanup()
        }
    }

    /// Whether this dictation's cloud cleanup hands short transcripts to
    /// Super Cleanup on this Mac.
    var routesShortCleanupOnDevice: Bool {
        cleanupActive
            && cleanupModel.service != nil
            && shortCleanupOnDevice
            && DictateSuperCleanupDownload.modelIsInstalled()
    }
    /// Sends on-screen text (OCR at key-down) with cloud cleanups so they
    /// can fix misheard names and terms that are visible on screen.
    @Published var screenContextEnabled: Bool {
        didSet {
            defaults.set(screenContextEnabled, forKey: PreferenceKey.screenContextEnabled)
            // Same calls as DictateScreenContext; CoreGraphics keeps this
            // file free of the capture and OCR frameworks.
            if screenContextEnabled, !CGPreflightScreenCaptureAccess() {
                CGRequestScreenCaptureAccess()
            }
        }
    }
    /// Saves each dictation with its context, cleanup and later edits to
    /// super-cleanup-data/dictations.jsonl on this Mac, to train Super Cleanup.
    @Published var saveDictationsForTraining: Bool {
        didSet {
            defaults.set(saveDictationsForTraining, forKey: PreferenceKey.saveDictationsForTraining)
        }
    }
    /// Also saves the full native-rate Float32 mono WAV, exact recognizer
    /// WAV and a compact AAC copy under super-cleanup-data/audio.
    @Published var saveDictationAudio: Bool {
        didSet {
            defaults.set(saveDictationAudio, forKey: PreferenceKey.saveDictationAudio)
        }
    }
    /// The cloud cleanup's prompt template, shared by Groq and Cerebras.
    /// Stored only once edited, so an unedited prompt follows the built-in
    /// default as it improves.
    @Published var cloudCleanupPrompt: String {
        didSet {
            if cloudCleanupPrompt == DictateCloudCleanup.defaultPromptTemplate {
                defaults.removeObject(forKey: PreferenceKey.cloudCleanupPrompt)
            } else {
                defaults.set(cloudCleanupPrompt, forKey: PreferenceKey.cloudCleanupPrompt)
            }
        }
    }
    /// Each cleanup service's API key, by service id.
    @Published private(set) var cleanupAPIKeys: [String: String]
    @Published private(set) var cleanupAPIKeyStorageErrors: [String: String]

    func cleanupAPIKey(for service: DictateCloudCleanup.Service) -> String {
        cleanupAPIKeys[service.id] ?? ""
    }

    func setCleanupAPIKey(_ apiKey: String, for service: DictateCloudCleanup.Service) {
        setCleanupSecret(apiKey, id: service.id, account: service.keychainAccount)
    }

    /// The Modal proxy-auth token the Gemma cleanup worker requires, kept in
    /// Keychain like the cleanup API keys (`id` is its Keychain account).
    func modalProxyToken(_ part: DictateModalProxyToken.Part) -> String {
        cleanupAPIKeys[part.account] ?? ""
    }

    func setModalProxyToken(_ value: String, _ part: DictateModalProxyToken.Part) {
        setCleanupSecret(value, id: part.account, account: part.account)
    }

    private func setCleanupSecret(_ value: String, id: String, account: String) {
        guard value != (cleanupAPIKeys[id] ?? "")
            || cleanupAPIKeyStorageErrors[id] != nil else { return }
        cleanupAPIKeys[id] = value
        do {
            try keyStore.setAPIKey(value, account: account)
            cleanupAPIKeyStorageErrors[id] = nil
        } catch {
            cleanupAPIKeyStorageErrors[id] = error.localizedDescription
        }
    }

    /// The cloud service the next dictation is cleaned up on, if any.
    var activeCloudCleanupService: DictateCloudCleanup.Service? {
        cleanupActive ? cleanupModel.service : nil
    }

    /// Whether this dictation should read the screen, for the cleanup or
    /// for the saved training example.
    var shouldCaptureScreenContext: Bool {
        guard screenContextEnabled else { return false }
        return saveDictationsForTraining
            || (cleanupActive && (cleanupModel.service != nil || cleanupModel.usesDictationContext))
    }

    /// Dictionary words given to the cleanup, so models with no
    /// dictionary input of their own (Parakeet, Phonon, Bark) still get them.
    var cleanupDictionaryTerms: [String] {
        dictionaryEnabled ? DictateCloudCleanup.dictionaryTerms(dictionaryWords) : []
    }

    /// Gets the picked cleanup model ready ahead of the next dictation:
    /// loads S1-mini or Super Cleanup, or opens the cloud service's connection.
    func prepareCleanup() {
        guard cleanupActive else { return }
        guard let service = cleanupModel.service else {
            // The Modal worker is woken by each dictation's key-down instead.
            if cleanupModel == .modalGemma { return }
            if cleanupModel == .superCleanup {
                Task { try? await DictateSuperCleanup.shared.ensureReady() }
            } else {
                Task { await DictateS1MiniServer.shared.ensureReady() }
            }
            return
        }
        if routesShortCleanupOnDevice {
            Task { try? await DictateSuperCleanup.shared.ensureReady() }
        }
        let apiKey = cleanupAPIKey(for: service).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return }
        Task.detached(priority: .utility) {
            await DictateCloudCleanup.warmConnection(service: service, apiKey: apiKey)
        }
    }

    /// Off keeps the words but sends no dictionary to any provider.
    @Published var dictionaryEnabled: Bool {
        didSet {
            defaults.set(dictionaryEnabled, forKey: PreferenceKey.dictionaryEnabled)
        }
    }
    @Published var parakeetOfflineFallback: Bool {
        didSet {
            defaults.set(
                parakeetOfflineFallback,
                forKey: PreferenceKey.parakeetOfflineFallback
            )
        }
    }
    /// The on-device model the offline fallback transcribes with; any of the
    /// models offline mode offers.
    @Published var offlineFallbackModelID: String {
        didSet {
            let valid = Self.storedParakeetModelID(offlineFallbackModelID)
            guard valid == offlineFallbackModelID else {
                offlineFallbackModelID = valid
                return
            }
            defaults.set(offlineFallbackModelID, forKey: PreferenceKey.offlineFallbackModel)
        }
    }
    /// Local models transcribe the audio in blocks while recording, so
    /// release only finishes the tail. On by default.
    @Published var localChunkedTranscriptionEnabled: Bool {
        didSet {
            defaults.set(
                localChunkedTranscriptionEnabled,
                forKey: PreferenceKey.localChunkedTranscriptionEnabled
            )
        }
    }
    /// (the formatter's LLM context). Off by default; when off, only the
    /// frontmost app identity goes out and no window text ever leaves.
        didSet {
            defaults.set(
            )
        }
    }

    @Published var cartesiaLanguage: DictateCartesiaLanguage {
        didSet {
            defaults.set(cartesiaLanguage.rawValue, forKey: PreferenceKey.cartesiaLanguage)
        }
    }

    @Published var microsoftMAILanguage: DictateMicrosoftMAILanguage {
        didSet {
            defaults.set(microsoftMAILanguage.rawValue, forKey: PreferenceKey.microsoftMAILanguage)
        }
    }

    @Published var mistralLanguage: DictateMistralLanguage {
        didSet {
            defaults.set(mistralLanguage.rawValue, forKey: PreferenceKey.mistralLanguage)
        }
    }

    @Published var mistralDelay: DictateMistralDelay {
        didSet {
            defaults.set(mistralDelay.rawValue, forKey: PreferenceKey.mistralDelay)
        }
    }

    @Published var fishAudioTurnMode: DictateFishAudioTurnMode {
        didSet {
            defaults.set(fishAudioTurnMode.rawValue, forKey: PreferenceKey.fishAudioTurnMode)
        }
    }

    @Published private(set) var openRouterModels: [DictateModel]
    @Published private(set) var openRouterModelID: String
    @Published private(set) var smallestAIModelID: String
    @Published private(set) var deepgramModelID: String
    @Published private(set) var cartesiaModelID: String
    @Published private(set) var assemblyAIModelID: String
    @Published private(set) var assemblyAIRealtimeModelID: String
    @Published private(set) var assemblyAISyncModelID: String
    @Published private(set) var appleModelID: String
    /// Apple speech locale; empty follows the system language.
    @Published var appleLocaleIdentifier: String {
        didSet {
            defaults.set(appleLocaleIdentifier, forKey: PreferenceKey.appleLocale)
        }
    }
    @Published private(set) var dictionaryWords: [String]
    @Published var dictionaryInput: String {
        didSet {
            let parsed = DictateDictionary.parse(
                dictionaryInput
            )
            guard parsed.isValid,
                  parsed.words != dictionaryWords else {
                return
            }
            dictionaryWords = parsed.words
            defaults.set(parsed.words, forKey: PreferenceKey.dictionary)
        }
    }
    @Published private(set) var parakeetModelID: String
    @Published private(set) var openRouterAPIKey: String
    @Published private(set) var smallestAIAPIKey: String
    @Published private(set) var microsoftMAIAPIKey: String
    /// Foundry resource name or endpoint hosting the streaming deployment.
    @Published var microsoftMAIResource: String {
        didSet {
            defaults.set(microsoftMAIResource, forKey: PreferenceKey.microsoftMAIResource)
        }
    }
    /// Deployment name of MAI-Transcribe-2-Streaming in that resource.
    @Published var microsoftMAIDeployment: String {
        didSet {
            defaults.set(microsoftMAIDeployment, forKey: PreferenceKey.microsoftMAIDeployment)
        }
    }
    @Published private(set) var deepgramAPIKey: String
    @Published private(set) var cartesiaAPIKey: String
    @Published private(set) var mistralAPIKey: String
    @Published private(set) var fishAudioAPIKey: String
    @Published private(set) var elevenLabsAPIKey: String
    @Published private(set) var assemblyAIAPIKey: String
    @Published private(set) var s1MiniStatusText: String
    @Published private(set) var superCleanupStatusText: String
    @Published private(set) var parakeetStatusText: String
    private(set) var lastOnlineProvider: DictateProvider

    @Published private(set) var isLoadingOpenRouterModels = false
    @Published private(set) var openRouterModelsError: String?
    @Published private var apiKeyStorageErrors: [DictateProvider: String]
    @Published private(set) var runtimeError: String?

    private let defaults: UserDefaults
    private let keyStore: DictateAPIKeyStore
    private var openRouterModelsTask: Task<Void, Never>?
    private var openRouterModelsGeneration = 0

    private init() {
        let defaults = UserDefaults.standard
        let keyStore = DictateAPIKeyStore()
        let rawOpenRouterModelID = defaults.string(
            forKey: PreferenceKey.openRouterModel
        )
        let storedOpenRouterModelID = DictateOpenRouterModelMigration.storedModelID(
            rawOpenRouterModelID
        )
        let storedDeepgramModelID = Self.storedDeepgramModelID(
            defaults.string(forKey: PreferenceKey.deepgramModel)
        )
        let storedCartesiaModelID = Self.storedCartesiaModelID(
            defaults.string(forKey: PreferenceKey.cartesiaModel)
        )
        let storedAssemblyAIModelID = Self.storedAssemblyAIModelID(
            defaults.string(forKey: PreferenceKey.assemblyAIModel)
        )
        let storedAssemblyAISyncModelID = Self.storedAssemblyAISyncModelID(
            defaults.string(forKey: PreferenceKey.assemblyAISyncModel)
        )
        )
            .normalizedCodes(
            )
            forKey: PreferenceKey.dictionary
        let storedParakeetModelID = Self.storedParakeetModelID(
            defaults.string(forKey: PreferenceKey.parakeetModel)
        )

        var loadedOpenRouterAPIKey = ""
        var loadedSmallestAIAPIKey = ""
        var loadedDeepgramAPIKey = ""
        var loadedCartesiaAPIKey = ""
        var loadedAssemblyAIAPIKey = ""
        var keyStoreErrors: [DictateProvider: String] = [:]
        do {
            loadedOpenRouterAPIKey = try keyStore.apiKey(for: .openRouter)
        } catch {
            keyStoreErrors[.openRouter] = error.localizedDescription
        }
        do {
            loadedSmallestAIAPIKey = try keyStore.apiKey(for: .smallestAI)
        } catch {
            keyStoreErrors[.smallestAI] = error.localizedDescription
        }
        var loadedMicrosoftMAIAPIKey = ""
        do {
            loadedMicrosoftMAIAPIKey = try keyStore.apiKey(for: .microsoftMAI)
        } catch {
            keyStoreErrors[.microsoftMAI] = error.localizedDescription
        }
        do {
            loadedDeepgramAPIKey = try keyStore.apiKey(for: .deepgram)
        } catch {
            keyStoreErrors[.deepgram] = error.localizedDescription
        }
        do {
            loadedCartesiaAPIKey = try keyStore.apiKey(for: .cartesia)
        } catch {
            keyStoreErrors[.cartesia] = error.localizedDescription
        }
        var loadedMistralAPIKey = ""
        do {
            loadedMistralAPIKey = try keyStore.apiKey(for: .mistral)
        } catch {
            keyStoreErrors[.mistral] = error.localizedDescription
        }
        var loadedFishAudioAPIKey = ""
        do {
            loadedFishAudioAPIKey = try keyStore.apiKey(for: .fishAudio)
        } catch {
            keyStoreErrors[.fishAudio] = error.localizedDescription
        }
        var loadedElevenLabsAPIKey = ""
        do {
            loadedElevenLabsAPIKey = try keyStore.apiKey(for: .elevenLabs)
        } catch {
            keyStoreErrors[.elevenLabs] = error.localizedDescription
        }
        do {
            loadedAssemblyAIAPIKey = try keyStore.apiKey(for: .assemblyAI)
        } catch {
            keyStoreErrors[.assemblyAI] = error.localizedDescription
        }

        self.defaults = defaults
        self.keyStore = keyStore
        // Offline mode with Cohere Transcribe 2 2B unless another is chosen.
        provider = DictateProvider(
            rawValue: defaults.string(forKey: PreferenceKey.provider) ?? ""
        ) ?? .localParakeet
        recordingSoundsEnabled = defaults.object(
            forKey: PreferenceKey.recordingSoundsEnabled
        ) as? Bool ?? true
        let storedRecordingSoundVolume = defaults.integer(
            forKey: PreferenceKey.recordingSoundVolumePercent
        )
        recordingSoundVolumePercent = (1...100).contains(storedRecordingSoundVolume)
            ? storedRecordingSoundVolume : 100
        keepsAirPodsOnOtherDevices = defaults.object(
            forKey: PreferenceKey.keepsAirPodsOnOtherDevices
        ) as? Bool ?? true
        copyTranscriptToClipboard = defaults.bool(
            forKey: PreferenceKey.copyTranscriptToClipboard
        )
        indicatorStyle = DictateIndicatorStyle(
            rawValue: defaults.string(forKey: PreferenceKey.indicatorStyle) ?? ""
        ) ?? .defaultStyle
        dictionaryEnabled = defaults.object(
            forKey: PreferenceKey.dictionaryEnabled
        ) as? Bool ?? true
        cleanupModel = DictateCleanupModel(
            rawValue: defaults.string(forKey: PreferenceKey.cleanupModel) ?? ""
        ) ?? .s1Mini
        var loadedCleanupAPIKeys: [String: String] = [:]
        var loadedCleanupAPIKeyErrors: [String: String] = [:]
        for service in DictateCloudCleanup.Service.all {
            do {
                loadedCleanupAPIKeys[service.id] = try keyStore.apiKey(account: service.keychainAccount)
            } catch {
                loadedCleanupAPIKeyErrors[service.id] = error.localizedDescription
            }
        }
        for part in DictateModalProxyToken.Part.allCases {
            do {
                loadedCleanupAPIKeys[part.account] = try keyStore.apiKey(account: part.account)
            } catch {
                loadedCleanupAPIKeyErrors[part.account] = error.localizedDescription
            }
        }
        cleanupAPIKeys = loadedCleanupAPIKeys
        cleanupAPIKeyStorageErrors = loadedCleanupAPIKeyErrors
        cloudCleanupPrompt = defaults.string(forKey: PreferenceKey.cloudCleanupPrompt)
            ?? DictateCloudCleanup.defaultPromptTemplate
        screenContextEnabled = defaults.object(
            forKey: PreferenceKey.screenContextEnabled
        ) as? Bool ?? true
        shortCleanupOnDevice = defaults.object(
            forKey: PreferenceKey.shortCleanupOnDevice
        ) as? Bool ?? true
        saveDictationsForTraining = defaults.bool(
            forKey: PreferenceKey.saveDictationsForTraining
        )
        saveDictationAudio = defaults.bool(
            forKey: PreferenceKey.saveDictationAudio
        )
        Self.migrateLocalRewriteSwitch(defaults)
        cleanupEnabledProviders = Set(DictateProvider.allCases.filter {
            defaults.bool(forKey: PreferenceKey.cleanupEnabled(for: $0))
        })
        parakeetOfflineFallback = defaults.object(
            forKey: PreferenceKey.parakeetOfflineFallback
        ) as? Bool ?? true
        offlineFallbackModelID = Self.storedParakeetModelID(
            defaults.string(forKey: PreferenceKey.offlineFallbackModel)
        )
        localChunkedTranscriptionEnabled = defaults.object(
            forKey: PreferenceKey.localChunkedTranscriptionEnabled
        ) as? Bool ?? true
        ) as? Bool ?? false
        let storedLastOnline = DictateProvider(
            rawValue: defaults.string(forKey: PreferenceKey.lastOnlineProvider) ?? ""
        )
        lastOnlineProvider = if let storedLastOnline, !storedLastOnline.isLocal {
            storedLastOnline
        } else {
            .assemblyAI
        }
        openRouterModelID = storedOpenRouterModelID
        smallestAIModelID = DictateProviderCatalog.pulsePro.id
        deepgramModelID = storedDeepgramModelID
        cartesiaModelID = storedCartesiaModelID
        cartesiaLanguage = DictateCartesiaLanguage(
            rawValue: defaults.string(forKey: PreferenceKey.cartesiaLanguage) ?? ""
        ) ?? .english
        microsoftMAILanguage = DictateMicrosoftMAILanguage(
            rawValue: defaults.string(forKey: PreferenceKey.microsoftMAILanguage) ?? ""
        ) ?? .automatic
        mistralLanguage = DictateMistralLanguage(
            rawValue: defaults.string(forKey: PreferenceKey.mistralLanguage) ?? DictateMistralLanguage.english.rawValue
        ) ?? .english
        mistralDelay = DictateMistralDelay(
            rawValue: defaults.integer(forKey: PreferenceKey.mistralDelay)
        ) ?? .balanced
        fishAudioTurnMode = DictateFishAudioTurnMode(
            rawValue: defaults.string(forKey: PreferenceKey.fishAudioTurnMode) ?? ""
        ) ?? .smart
        let realtimeModel = defaults.string(forKey: PreferenceKey.assemblyAIRealtimeModel) ?? ""
        assemblyAIRealtimeModelID = DictateProviderCatalog.models(for: .assemblyAIRealtime)
            .first(where: { $0.id == realtimeModel })?.id ?? DictateAssemblyAIRealtime.modelID
        assemblyAIModelID = storedAssemblyAIModelID
        assemblyAISyncModelID = storedAssemblyAISyncModelID
        appleModelID = Self.storedAppleModelID(defaults.string(forKey: PreferenceKey.appleModel))
        appleLocaleIdentifier = defaults.string(forKey: PreferenceKey.appleLocale) ?? ""
            .joined(separator: ", ")
        parakeetModelID = storedParakeetModelID
        openRouterModels = DictateOpenRouterModelReconciler.fallbackModels(
            preserving: storedOpenRouterModelID
        )
        openRouterAPIKey = loadedOpenRouterAPIKey
        smallestAIAPIKey = loadedSmallestAIAPIKey
        microsoftMAIAPIKey = loadedMicrosoftMAIAPIKey
        microsoftMAIResource = defaults.string(forKey: PreferenceKey.microsoftMAIResource) ?? ""
        microsoftMAIDeployment = defaults.string(forKey: PreferenceKey.microsoftMAIDeployment)
            ?? DictateMicrosoftMAI.defaultDeployment
        deepgramAPIKey = loadedDeepgramAPIKey
        cartesiaAPIKey = loadedCartesiaAPIKey
        mistralAPIKey = loadedMistralAPIKey
        fishAudioAPIKey = loadedFishAudioAPIKey
        elevenLabsAPIKey = loadedElevenLabsAPIKey
        assemblyAIAPIKey = loadedAssemblyAIAPIKey
        apiKeyStorageErrors = keyStoreErrors
        s1MiniStatusText = "Local rewrite is not running."
        superCleanupStatusText = "Super Cleanup is not loaded."
        parakeetStatusText = "On-device transcription is not running."

        if defaults.string(forKey: PreferenceKey.smallestAIModel)
            != DictateProviderCatalog.pulsePro.id {
            defaults.set(
                DictateProviderCatalog.pulsePro.id,
                forKey: PreferenceKey.smallestAIModel
            )
        }
        if DictateOpenRouterModelMigration.shouldPersistMigration(
            rawOpenRouterModelID
        ) {
            defaults.set(
                DictateProviderCatalog.maiTranscribe.id,
                forKey: PreferenceKey.openRouterModel
            )
        }
        if defaults.string(forKey: PreferenceKey.deepgramModel)
            != storedDeepgramModelID {
            defaults.set(
                storedDeepgramModelID,
                forKey: PreferenceKey.deepgramModel
            )
        }
        if defaults.string(forKey: PreferenceKey.cartesiaModel)
            != storedCartesiaModelID {
            defaults.set(
                storedCartesiaModelID,
                forKey: PreferenceKey.cartesiaModel
            )
        }
        if defaults.string(forKey: PreferenceKey.assemblyAIModel)
            != storedAssemblyAIModelID {
            defaults.set(
                storedAssemblyAIModelID,
                forKey: PreferenceKey.assemblyAIModel
            )
        }
        if defaults.string(forKey: PreferenceKey.assemblyAISyncModel)
            != storedAssemblyAISyncModelID {
            defaults.set(
                storedAssemblyAISyncModelID,
                forKey: PreferenceKey.assemblyAISyncModel
            )
        }
            defaults.set(
            )
        }
            defaults.set(
            )
        }
        if defaults.stringArray(forKey: PreferenceKey.dictionary)
            == nil {
            defaults.set(
                forKey: PreferenceKey.dictionary
            )
        }
        if defaults.string(forKey: PreferenceKey.parakeetModel)
            != storedParakeetModelID {
            defaults.set(
                storedParakeetModelID,
                forKey: PreferenceKey.parakeetModel
            )
        }
        if provider == .openRouter {
            refreshOpenRouterModels()
        }
        }
    }

    var modelsForCurrentProvider: [DictateModel] {
        models(for: provider)
    }

    var currentModels: [DictateModel] {
        modelsForCurrentProvider
    }

    var currentModelID: String {
        modelID(for: provider)
    }

    var currentModel: DictateModel {
        modelsForCurrentProvider.first(where: { $0.id == currentModelID })
            ?? modelsForCurrentProvider[0]
    }

    var currentAPIKey: String {
        apiKey(for: provider)
    }

    var apiKeyStorageError: String? {
        apiKeyStorageErrors[provider.keychainAccount]
    }

    var isLoadingModels: Bool {
        provider == .openRouter && isLoadingOpenRouterModels
    }

    var modelsError: String? {
        provider == .openRouter ? openRouterModelsError : nil
    }

    var modelStatusText: String {
        modelStatusText(for: provider)
    }

    var openRouterModelsStatusText: String {
        modelStatusText(for: .openRouter)
    }

    func models(for provider: DictateProvider) -> [DictateModel] {
        switch provider {
        case .openRouter: return openRouterModels
        case .smallestAI: return [DictateProviderCatalog.pulsePro]
        case .microsoftMAI: return [DictateProviderCatalog.maiTranscribe2Streaming]
        case .mistral: return [DictateProviderCatalog.voxtralRealtime3]
        case .fishAudio: return [DictateProviderCatalog.fishTranscribeStream1]
        case .elevenLabs: return [DictateProviderCatalog.scribeV3Live]
        case .deepgram: return DictateProviderCatalog.models(for: .deepgram)
        case .cartesia: return DictateProviderCatalog.models(for: .cartesia)
        case .assemblyAI: return [DictateProviderCatalog.assemblyDictation]
        case .assemblyAISync: return [DictateProviderCatalog.assemblySyncLocal]
        case .assemblyAIRealtime: return DictateProviderCatalog.models(for: .assemblyAIRealtime)
        case .apple: return DictateProviderCatalog.models(for: .apple)
        case .localParakeet: return DictateProviderCatalog.models(for: .localParakeet)
        }
    }

    func modelID(for provider: DictateProvider) -> String {
        switch provider {
        case .openRouter: return openRouterModelID
        case .smallestAI: return smallestAIModelID
        case .microsoftMAI: return DictateProviderCatalog.maiTranscribe2Streaming.id
        case .mistral: return DictateProviderCatalog.voxtralRealtime3.id
        case .fishAudio: return DictateProviderCatalog.fishTranscribeStream1.id
        case .elevenLabs: return DictateProviderCatalog.scribeV3Live.id
        case .deepgram: return deepgramModelID
        case .cartesia: return cartesiaModelID
        case .assemblyAI: return assemblyAIModelID
        case .assemblyAISync: return assemblyAISyncModelID
        case .assemblyAIRealtime: return assemblyAIRealtimeModelID
        case .apple: return appleModelID
        case .localParakeet: return parakeetModelID
        }
    }

    func setModelID(_ modelID: String, for provider: DictateProvider) {
        let modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard models(for: provider).contains(where: { $0.id == modelID }) else {
            return
        }

        switch provider {
        case .openRouter:
            guard openRouterModelID != modelID else { return }
            openRouterModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.openRouterModel)
        case .smallestAI:
            guard smallestAIModelID != modelID else { return }
            smallestAIModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.smallestAIModel)
        case .microsoftMAI:
            break // One model; the deployment name is set separately.
        case .mistral, .fishAudio, .elevenLabs:
            break // One model.
        case .deepgram:
            guard deepgramModelID != modelID else { return }
            deepgramModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.deepgramModel)
        case .cartesia:
            guard cartesiaModelID != modelID else { return }
            cartesiaModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.cartesiaModel)
        case .assemblyAI:
            guard assemblyAIModelID != modelID else { return }
            assemblyAIModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.assemblyAIModel)
        case .assemblyAIRealtime:
            guard DictateProviderCatalog.models(for: .assemblyAIRealtime).contains(where: { $0.id == modelID }),
                  assemblyAIRealtimeModelID != modelID else { return }
            assemblyAIRealtimeModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.assemblyAIRealtimeModel)
        case .assemblyAISync:
            guard assemblyAISyncModelID != modelID else { return }
            assemblyAISyncModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.assemblyAISyncModel)
        case .apple:
            guard appleModelID != modelID else { return }
            appleModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.appleModel)
        case .localParakeet:
            guard parakeetModelID != modelID else { return }
            parakeetModelID = modelID
            defaults.set(modelID, forKey: PreferenceKey.parakeetModel)
            updateLocalModelSelection()
        }
    }

    /// Offline mode's configuration with the fallback's model, or nil when
    /// the fallback is off. Snapshotted at key-up like the provider's own.
    func offlineFallbackConfiguration() -> DictateProviderConfiguration? {
        guard provider != .localParakeet, offlineFallbackActive else { return nil }
        let local = configuration(for: .localParakeet)
        var configuration = DictateProviderConfiguration(
            provider: .localParakeet,
            modelID: offlineFallbackModelID,
            apiKey: ""
        )
        configuration.dictionary = local.dictionary
        return configuration
    }

    /// Only offline mode's model stays resident. The offline fallback's model
    /// is never selected: it loads when the cloud looks unlikely to answer and
    /// is released as soon as that dictation is done.
    private func updateLocalModelSelection() {
        let selected = provider == .localParakeet ? parakeetModelID : nil
        DictateBark.shared.setSelected(selected == DictateProviderCatalog.barkProLocal.id)
        DictatePhonon.shared.setSelected(selected == DictateProviderCatalog.phononLocal.id)
        DictateGranite.shared.setSelected(selected == DictateProviderCatalog.graniteLocal.id)
        for model in DictateCohereModel.allCases {
            DictateCohere.backend(model).setSelected(selected == model.rawValue)
        }
        DictateParakeetServer.shared.setSelected(selected == DictateProviderCatalog.parakeetLocal.id)
    }

    /// The AssemblyAI key is shared: all modes read and write the same stored
    /// key as Dictation so the existing key just works. Local providers
    /// hold no key at all.
    func apiKey(for provider: DictateProvider) -> String {
        switch provider {
        case .openRouter: return openRouterAPIKey
        case .smallestAI: return smallestAIAPIKey
        case .microsoftMAI: return microsoftMAIAPIKey
        case .mistral: return mistralAPIKey
        case .fishAudio: return fishAudioAPIKey
        case .elevenLabs: return elevenLabsAPIKey
        case .deepgram: return deepgramAPIKey
        case .cartesia: return cartesiaAPIKey
        case .assemblyAI, .assemblyAISync, .assemblyAIRealtime: return assemblyAIAPIKey
        }
    }

    func setAPIKey(_ apiKey: String, for provider: DictateProvider) {
        guard provider.requiresAPIKey else {
            apiKeyStorageErrors.removeValue(forKey: provider.keychainAccount)
            return
        }
        let valueChanged = self.apiKey(for: provider) != apiKey
        guard valueChanged || apiKeyStorageErrors[provider.keychainAccount] != nil else { return }

        if valueChanged {
            switch provider {
            case .openRouter:
                openRouterAPIKey = apiKey
                cancelOpenRouterModelDiscovery()
            case .smallestAI:
                smallestAIAPIKey = apiKey
            case .microsoftMAI:
                microsoftMAIAPIKey = apiKey
            case .mistral:
                mistralAPIKey = apiKey
            case .fishAudio:
                fishAudioAPIKey = apiKey
            case .elevenLabs:
                elevenLabsAPIKey = apiKey
            case .deepgram:
                deepgramAPIKey = apiKey
            case .cartesia:
                cartesiaAPIKey = apiKey
            case .assemblyAI, .assemblyAISync, .assemblyAIRealtime:
                assemblyAIAPIKey = apiKey
                break // Unreachable: guarded above, kept for exhaustiveness.
            }
        }

        persistAPIKey(apiKey, for: provider)
    }

    func retryAPIKeyStorage(for provider: DictateProvider) {
        persistAPIKey(apiKey(for: provider), for: provider)
    }

    private func persistAPIKey(_ apiKey: String, for provider: DictateProvider) {
        do {
            try keyStore.setAPIKey(apiKey, for: provider)
            apiKeyStorageErrors.removeValue(forKey: provider.keychainAccount)
        } catch {
            apiKeyStorageErrors[provider.keychainAccount] = error.localizedDescription
        }
    }

    func currentModelBinding() -> Binding<String> {
        Binding(
            get: { self.currentModelID },
            set: { self.setModelID($0, for: self.provider) }
        )
    }

    func modelBinding(for provider: DictateProvider) -> Binding<String> {
        Binding(
            get: { self.modelID(for: provider) },
            set: { self.setModelID($0, for: provider) }
        )
    }

    func currentAPIKeyBinding() -> Binding<String> {
        Binding(
            get: { self.currentAPIKey },
            set: { self.setAPIKey($0, for: self.provider) }
        )
    }

    func apiKeyBinding(for provider: DictateProvider) -> Binding<String> {
        Binding(
            get: { self.apiKey(for: provider) },
            set: { self.setAPIKey($0, for: provider) }
        )
    }

    var useOnlineModels: Bool {
        !provider.isLocal
    }

    /// Parakeet and AssemblyAI Sync had their own S1-mini-only cleanup
    /// switch; carry it over to their entries in the shared one.
    private static func migrateLocalRewriteSwitch(_ defaults: UserDefaults) {
        guard let enabled = defaults.object(forKey: PreferenceKey.legacyLocalRewriteEnabled) as? Bool else {
            return
        }
        for provider in [DictateProvider.localParakeet, .assemblyAISync]
        where defaults.object(forKey: PreferenceKey.cleanupEnabled(for: provider)) == nil {
            defaults.set(enabled, forKey: PreferenceKey.cleanupEnabled(for: provider))
        }
        defaults.removeObject(forKey: PreferenceKey.legacyLocalRewriteEnabled)
    }

    /// The offline fallback covers unreachable clouds; Apple's on-device
    /// provider never needs it.
    var offlineFallbackActive: Bool {
        parakeetOfflineFallback && provider != .apple
    }

    /// Key-down snapshot for an Apple dictation.
    var appleSpeechSettings: DictateAppleSpeechSettings {
        DictateAppleSpeechSettings(
            modelID: appleModelID,
            localeIdentifier: appleLocaleIdentifier
        )
    }

    func setUseOnlineModels(_ enabled: Bool) {
        let transition = DictateOnlineMode.toggled(
            current: provider,
            lastOnline: lastOnlineProvider,
            on: enabled
        )
        lastOnlineProvider = transition.lastOnline
        defaults.set(
            transition.lastOnline.rawValue,
            forKey: PreferenceKey.lastOnlineProvider
        )
        provider = transition.provider
    }

    func configuration() -> DictateProviderConfiguration {
        configuration(for: provider)
    }

    func configuration(for provider: DictateProvider) -> DictateProviderConfiguration {
        var configuration = DictateProviderConfiguration(
            provider: provider,
            modelID: modelID(for: provider),
            apiKey: apiKey(for: provider)
        )
        configuration.cartesiaLanguage = cartesiaLanguage
        configuration.mistralLanguage = mistralLanguage
        configuration.appleLocaleIdentifier = appleLocaleIdentifier
        configuration.dictionary = dictionaryTerms(for: provider)
        configuration.microsoftMAITarget = microsoftMAITarget
        configuration.microsoftMAILanguage = microsoftMAILanguage
        return configuration
    }

    /// The configured Foundry resource and deployment, or nil until both
    /// are filled in validly.
    var microsoftMAITarget: DictateMicrosoftMAITarget? {
        DictateMicrosoftMAITarget(resource: microsoftMAIResource, deployment: microsoftMAIDeployment)
    }

    func modelStatusText(for provider: DictateProvider) -> String {
        switch provider {
        case .smallestAI:
            return "Pulse Pro is the only Smallest.ai transcription model."
        case .microsoftMAI:
            return "MAI-Transcribe-2-Streaming transcribes while you speak and finishes the last words when you let go."
        case .mistral:
            return "Voxtral Mini Transcribe Realtime 3 streams while you speak, so the text is ready when you let go."
        case .fishAudio:
            return "Transcribe Stream 1 streams while you speak and commits each finished turn, so the text is ready when you let go."
        case .elevenLabs:
            return "Scribe v3 Live streams while you speak and commits the rest when you let go."
        case .deepgram:
            return "Nova-3 and Nova-2 batch transcription models are available."
        case .cartesia:
            return "Ink 2 and Ink Preview stream audio while you speak, so the transcript is ready the moment you let go."
        case .assemblyAI:
            return "Dictation API on Universal-3.5 Pro. Returns cleaned dictation ready to send."
        case .assemblyAISync:
            return "Sync transcription with on-device rewrite (S1-mini by Superwhisper). Fast and private."
        case .assemblyAIRealtime:
            return "STT 3.7 Realtime streams while you speak and finishes when you release. Uses Sync if the stream fails."
        case .apple:
            return "Apple's on-device speech models. Transcribes while you speak; no internet or API key needed."
        case .localParakeet:
            return "Parakeet, Phonon, Bark or Granite runs on this Mac. Works without internet after setup."
        case .openRouter:
            let count = openRouterModels.count
            let noun = count == 1 ? "model" : "models"
            if isLoadingOpenRouterModels {
                return "Loading OpenRouter transcription models… \(count) \(noun) available."
            }
            if let openRouterModelsError {
                return "\(openRouterModelsError) \(count) fallback \(noun) available."
            }
            return "\(count) transcription \(noun) available."
        }
    }

    func setRuntimeError(_ error: Error) {
        setRuntimeErrorMessage(error.localizedDescription)
    }

    func setRuntimeErrorMessage(_ message: String?) {
        runtimeError = message.flatMap(Self.boundedMessage)
    }

    func clearRuntimeError() {
        runtimeError = nil
    }

    func refreshOpenRouterModels() {
        openRouterModelsGeneration &+= 1
        let generation = openRouterModelsGeneration
        let apiKey = openRouterAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        openRouterModelsTask?.cancel()
        isLoadingOpenRouterModels = true
        openRouterModelsError = nil

        openRouterModelsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let discovered = try await DictateOpenRouterModelDiscoveryClient.models(
                    apiKey: apiKey
                )
                try Task.checkCancellation()
                guard generation == openRouterModelsGeneration,
                      provider == .openRouter,
                      self.openRouterAPIKey.trimmingCharacters(
                          in: .whitespacesAndNewlines
                      ) == apiKey else {
                    throw CancellationError()
                }
                let reconciliation = DictateOpenRouterModelReconciler
                    .reconcileSuccessfulDiscovery(
                        discovered,
                        selectedModelID: openRouterModelID
                    )
                openRouterModels = reconciliation.models
                openRouterModelID = reconciliation.selectedModelID
                defaults.set(
                    reconciliation.selectedModelID,
                    forKey: PreferenceKey.openRouterModel
                )
            } catch is CancellationError {
                return
            } catch {
                guard generation == openRouterModelsGeneration,
                      !Task.isCancelled,
                      provider == .openRouter else {
                    return
                }
                openRouterModels = DictateOpenRouterModelReconciler.fallbackModels(
                    preserving: openRouterModelID
                )
                openRouterModelsError = Self.boundedMessage(error.localizedDescription)
            }

            guard generation == openRouterModelsGeneration else { return }
            isLoadingOpenRouterModels = false
            openRouterModelsTask = nil
        }
    }

    private func cancelOpenRouterModelDiscovery() {
        openRouterModelsGeneration &+= 1
        openRouterModelsTask?.cancel()
        openRouterModelsTask = nil
        isLoadingOpenRouterModels = false
        openRouterModelsError = nil
    }

    private static func storedDeepgramModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DictateProviderCatalog.models(for: .deepgram).contains(where: {
            $0.id == modelID
        }) ? modelID : DictateProviderCatalog.nova3.id
    }

    private static func storedCartesiaModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DictateProviderCatalog.models(for: .cartesia).contains(where: {
            $0.id == modelID
        }) ? modelID : DictateProviderCatalog.cartesiaInk2.id
    }

    private static func storedAssemblyAIModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DictateProviderCatalog.models(for: .assemblyAI).contains(where: {
            $0.id == modelID
        }) ? modelID : DictateProviderCatalog.assemblyDictation.id
    }

    private static func storedAssemblyAISyncModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DictateProviderCatalog.models(for: .assemblyAISync).contains(where: {
            $0.id == modelID
        }) ? modelID : DictateProviderCatalog.assemblySyncLocal.id
    }

        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            $0.id == modelID
    }

    private static func storedAppleModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DictateProviderCatalog.models(for: .apple).contains(where: {
            $0.id == modelID
        }) ? modelID : DictateProviderCatalog.appleSpeechTranscriber.id
    }

    private static func storedParakeetModelID(_ value: String?) -> String {
        let modelID = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DictateProviderCatalog.models(for: .localParakeet).contains(where: {
            $0.id == modelID
        }) ? modelID : DictateProviderCatalog.cohereFullLocal.id
    }

    func setS1MiniStatusText(_ text: String) {
        s1MiniStatusText = text
    }

    func setSuperCleanupStatusText(_ text: String) {
        superCleanupStatusText = text
    }

    /// Selection is stored verbatim (possibly empty); an empty picker
    /// behaves as English at request time, exactly like the app's list.
    }

        if let index = codes.firstIndex(of: code) {
            codes.remove(at: index)
        } else {
            codes.append(code)
        }
    }

        if selected {
            if !codes.contains(code) {
                codes.append(code)
            }
        } else {
            codes.removeAll { $0 == code }
        }
    }

    /// Toggle-menu binding: checkmark state per language, idempotent on
    /// redundant sets.
        Binding(
            get: { [weak self] in
            },
            set: { [weak self] isSelected in
            }
        )
    }

    }

    }

    }

    /// Dictionary terms to send to a provider; empty when the dictionary is
    /// switched off, the provider has no dictionary input, or (for
    /// Deepgram) the model is not Nova-3.
    func dictionaryTerms(for provider: DictateProvider) -> [String] {
        guard dictionaryEnabled, DictateDictionary.isSupported(
            provider: provider,
            modelID: modelID(for: provider)
        ) else { return [] }
        return DictateDictionary.terms(dictionaryWords, for: provider, modelID: modelID(for: provider))
    }

    var dictionaryIsValid: Bool {
        DictateDictionary.parse(dictionaryInput).isValid
    }

    @discardableResult
    func addDictionarySelection(_ selection: String) throws -> DictateDictionary.Addition {
        let addition = try DictateDictionary.addingSelection(selection, to: dictionaryInput)
        if addition.wasAdded {
            dictionaryInput = addition.words.joined(separator: ", ")
        }
        return addition
    }

    func setParakeetStatusText(_ text: String) {
        parakeetStatusText = text
    }

    /// snapshot: the row's state plus the detail rows behind the help
    /// popover. Synchronous by design — a sub-millisecond file read — so
    /// selecting the provider paints the correct state in the same render
    /// pass, with no loading flash. Never refreshes or writes anything.
                ),
                    key: "fix",
                ),
            ]
            return
        }
        let remaining = session.secondsRemaining()
        let expiresText: String
        if session.expiresAt <= 0 {
            expiresText = "unknown — refreshes on the next dictation"
        } else if remaining > 0 {
        } else {
        }
                key: "account",
                value: session.email ?? "unknown"
            ),
                key: "user id",
                value: session.userID ?? "unknown"
            ),
                key: "session file",
                    .currentSessionSourceDisplayPath() ?? "not found"
            ),
                key: "storage format",
                value: session.authTokenStorageKey == nil
                    ? "plain"
                    : "wrapped (app session.json)"
            ),
            ),
            ),
                key: "languages",
            ),
                key: "dictionary",
                value: dictionaryWords.isEmpty
                    ? "empty"
                    : "\(dictionaryWords.count) words"
            ),
                key: "fallback",
                value: "HTTP POST /llm/dictation"
            ),
        ]
    }

            ? "backed off (dictations use the HTTP fallback)"
            : "ready"
    }

    private static func boundedMessage(_ message: String) -> String? {
        let collapsed = message
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(500))
    }

    private enum PreferenceKey {
        static let provider = "super.dictate.provider"
        static let openRouterModel = "super.dictate.openrouter.model"
        static let smallestAIModel = "super.dictate.smallest-ai.model"
        static let microsoftMAIResource = "super.dictate.microsoft-mai.resource"
        static let microsoftMAIDeployment = "super.dictate.microsoft-mai.deployment"
        static let microsoftMAILanguage = "super.dictate.microsoft-mai.language"
        static let deepgramModel = "super.dictate.deepgram.model"
        static let cartesiaModel = "super.dictate.cartesia.model"
        static let cartesiaLanguage = "super.dictate.cartesia.language"
        static let mistralLanguage = "super.dictate.mistral.language"
        static let mistralDelay = "super.dictate.mistral.delay"
        static let fishAudioTurnMode = "super.dictate.fish-audio.turn-mode"
        static let assemblyAIModel = "super.dictate.assemblyai.model"
        static let assemblyAIRealtimeModel = "super.dictate.assemblyai-realtime.model"
        static let assemblyAISyncModel = "super.dictate.assemblyai-sync.model"
        static let appleModel = "super.dictate.apple.model"
        static let appleLocale = "super.dictate.apple.locale"
        /// Shared by every provider; the key predates that, so words saved
        /// The old S1-mini-only switch, read once by the migration.
        static let legacyLocalRewriteEnabled = "super.dictate.local-rewrite.enabled"
        /// Cleanup was Cartesia-only first; its keys carry over unchanged.
        static let cleanupModel = "super.dictate.cartesia.cleanup-model"
        static func cleanupEnabled(for provider: DictateProvider) -> String {
            provider == .cartesia
                ? "super.dictate.cartesia.local-rewrite.enabled"
                : "super.dictate.\(provider.rawValue).cleanup.enabled"
        }
        /// Both were Groq-only first; their keys carry over unchanged.
        static let screenContextEnabled = "super.dictate.groq.screen-context.enabled"
        static let saveDictationsForTraining = "super.dictate.save-dictations-for-training"
        static let saveDictationAudio = "super.dictate.save-dictation-audio"
        static let cloudCleanupPrompt = "super.dictate.groq.cleanup-prompt"
        static let shortCleanupOnDevice = "super.dictate.cloud-cleanup.short-on-device"
        static let dictionaryEnabled = "super.dictate.dictionary.enabled"
        static let lastOnlineProvider = "super.dictate.last-online-provider"
        static let parakeetModel = "super.dictate.parakeet.model"
        static let parakeetOfflineFallback = "super.dictate.parakeet.offline-fallback"
        static let offlineFallbackModel = "super.dictate.offline-fallback.model"
        static let localChunkedTranscriptionEnabled = "super.dictate.local.chunked-transcription.enabled"
        // Keep the original key so saved start-sound choices apply to both cues.
        static let recordingSoundsEnabled = "super.dictate.recording-start-sound.enabled"
        static let recordingSoundVolumePercent = "super.dictate.recording-sounds.volume-percent"
        static let keepsAirPodsOnOtherDevices = "super.dictate.microphone.keep-airpods-on-other-devices"
        static let copyTranscriptToClipboard = "super.dictate.copy-to-clipboard"
        // Preserve existing pill choices as indicator styles.
        static let indicatorStyle = "super.dictate.pill-position"
    }
}

private final class DictateAPIKeyStore {
    private let service = "bartoszbak.org.Super.dictate"

    func apiKey(for provider: DictateProvider) throws -> String {
        try apiKey(account: provider.keychainAccount.rawValue)
    }

    func setAPIKey(_ apiKey: String, for provider: DictateProvider) throws {
        try setAPIKey(apiKey, account: provider.keychainAccount.rawValue)
    }

    /// Non-provider keys (e.g. the Groq cleanup key) use their own account.
    func apiKey(account: String) throws -> String {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return ""
        }
        guard status == errSecSuccess else {
            throw StoreError(operation: "read", status: status)
        }
        guard let data = result as? Data,
              let apiKey = String(data: data, encoding: .utf8) else {
            throw StoreError(operation: "decode", status: errSecDecode)
        }
        return apiKey
    }

    func setAPIKey(_ apiKey: String, account: String) throws {
        let query = baseQuery(account: account)
        guard !apiKey.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw StoreError(operation: "delete", status: status)
            }
            return
        }

        let data = Data(apiKey.utf8)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            values as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw StoreError(operation: "update", status: updateStatus)
        }

        var addQuery = query
        for (key, value) in values {
            addQuery[key] = value
        }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw StoreError(operation: "save", status: addStatus)
        }
    }

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private struct StoreError: LocalizedError {
        let operation: String
        let status: OSStatus

        var errorDescription: String? {
            "Could not \(operation) the Dictate API key in Keychain (\(status))."
        }
    }
}

private nonisolated enum DictateOpenRouterModelDiscoveryClient {
    private static let endpoint = URL(
        string: "https://openrouter.ai/api/v1/models?output_modalities=transcription"
    )!
    private static let maximumResponseBytes = 2_000_000
    private static let maximumModels = 2_000
    private static let session = DictateURLSessionFactory.makeSession()

    struct DiscoveryError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    static func models(apiKey: String) async throws -> [DictateModel] {
        try Task.checkCancellation()
        var request = URLRequest(
            url: endpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 45
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch let error as URLError
            where error.code == .cancelled || Task.isCancelled {
            throw CancellationError()
        } catch {
            throw DiscoveryError(message: "Could not load OpenRouter models.")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw DiscoveryError(message: "OpenRouter returned an invalid model response.")
        }

        if let contentLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init),
           contentLength > maximumResponseBytes {
            throw DiscoveryError(message: "OpenRouter returned too much model data.")
        }

        var data = Data()
        let expectedLength = response.expectedContentLength
        if expectedLength > 0, expectedLength <= Int64(maximumResponseBytes) {
            data.reserveCapacity(Int(expectedLength))
        }
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumResponseBytes else {
                throw DiscoveryError(message: "OpenRouter returned too much model data.")
            }
            data.append(byte)
        }

        guard (200...299).contains(http.statusCode) else {
            switch http.statusCode {
            case 401, 403:
                throw DiscoveryError(message: "OpenRouter rejected model discovery credentials.")
            case 429:
                throw DiscoveryError(message: "OpenRouter's model discovery rate limit was reached.")
            case 500...599:
                throw DiscoveryError(
                    message: "OpenRouter model discovery is temporarily unavailable."
                )
            default:
                throw DiscoveryError(
                    message: "OpenRouter could not load models (HTTP \(http.statusCode))."
                )
            }
        }

        let modelList: ModelList
        do {
            modelList = try JSONDecoder().decode(ModelList.self, from: data)
        } catch {
            throw DiscoveryError(message: "OpenRouter returned malformed model data.")
        }
        guard modelList.data.count <= maximumModels else {
            throw DiscoveryError(message: "OpenRouter returned too many models.")
        }

        var seen = Set<String>()
        return modelList.data.compactMap { remoteModel in
            let id = boundedField(remoteModel.id, maximumCharacters: 512)
            guard let id, seen.insert(id).inserted else { return nil }
            let name = remoteModel.name.flatMap {
                boundedField($0, maximumCharacters: 300)
            }
            return DictateModel(
                id: id,
                displayName: name ?? id
            )
        }
    }

    private static func boundedField(
        _ value: String,
        maximumCharacters: Int
    ) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= maximumCharacters else { return nil }
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else {
            return nil
        }
        return value
    }

    private struct ModelList: Decodable {
        let data: [RemoteModel]
    }

    private struct RemoteModel: Decodable {
        let id: String
        let name: String?
    }
}
