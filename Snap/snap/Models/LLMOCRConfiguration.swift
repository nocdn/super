//
//  LLMOCRConfiguration.swift
//  snap
//
//  OpenAI Responses OCR configuration, model catalog, and reasoning options.
//

import Foundation

nonisolated struct LLMOCRModel: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
}

nonisolated enum LLMOCRReasoningEffort: String, CaseIterable, Identifiable, Sendable {
    case none
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "None"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "XHigh"
        case .max: return "Max"
        }
    }
}

nonisolated struct LLMOCRConfiguration: Sendable {
    static let defaultModelID = "gpt-5.6-luna"
    static let defaultReasoningEffort = LLMOCRReasoningEffort.low
    static let extractionPrompt = """
        Extract every readable text element from this screenshot. Output only the extracted content as clean plain text, with no introduction, no explanation, and no code fence around the whole answer. Preserve the original reading order and structure intelligently: keep paragraphs separated by blank lines, keep list bullets or numbering, preserve headings, use plain text tables only when they improve readability, and preserve code indentation when the screenshot contains code. DO NOT EVER use Markdown formatting such as bold, italic, strikethrough, blockquotes, links, or decorative headings; tables are okay (THIS IS VERY IMPORTANT). If the screenshot contains an image with visible text inside it, transcribe that image text as [image: extracted text]. If the image text is unclear, unrealistic to transcribe accurately, or there is too much image text to extract reliably, write [image] instead. Do not describe images or UI elements unless their visible text is part of the content. If no text is readable, output an empty string.
        """

    let apiKey: String
    let modelID: String
    let reasoningEffort: LLMOCRReasoningEffort

    var includesReasoningEffort: Bool {
        LLMOCRModelCatalog.includesReasoningEffort(for: modelID)
    }
}

nonisolated enum LLMOCRConfigurationError: LocalizedError, Sendable {
    case missingAPIKey
    case keychain(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Add an OpenAI API key in Snap Settings."
        case .keychain(let message):
            return message
        }
    }
}

nonisolated enum LLMOCRModelCatalog {
    static let defaultModel = LLMOCRModel(
        id: LLMOCRConfiguration.defaultModelID,
        displayName: "GPT-5.6 Luna"
    )

    static func reasoningEfforts(for modelID: String) -> [LLMOCRReasoningEffort] {
        let value = modelID.lowercased()
        if value.contains("gpt-5.6") {
            return [.max, .xhigh, .high, .medium, .low, .none]
        }
        if isOpenAIReasoningModel(value) {
            return [.high, .medium, .low]
        }
        return [.none]
    }

    static func defaultReasoningEffort(for modelID: String) -> LLMOCRReasoningEffort {
        let supported = reasoningEfforts(for: modelID)
        let preferred = LLMOCRConfiguration.defaultReasoningEffort
        return supported.contains(preferred) ? preferred : supported[0]
    }

    static func validatedReasoningEffort(
        _ candidate: LLMOCRReasoningEffort?,
        for modelID: String
    ) -> LLMOCRReasoningEffort {
        let supported = reasoningEfforts(for: modelID)
        if let candidate, supported.contains(candidate) {
            return candidate
        }
        return defaultReasoningEffort(for: modelID)
    }

    static func includesReasoningEffort(for modelID: String) -> Bool {
        reasoningEfforts(for: modelID).contains { $0 != .none }
    }

    static func isSupportedImageModel(id: String) -> Bool {
        let value = id.lowercased()
        let baseID: String
        if value.hasPrefix("ft:") {
            guard let fineTuneBase = value.dropFirst(3).split(
                separator: ":",
                maxSplits: 1
            ).first else {
                return false
            }
            baseID = String(fineTuneBase)
        } else {
            baseID = value
        }
        let incompatibleMarkers = [
            "embed", "moderation", "dall-e", "image", "audio", "realtime",
            "transcrib", "whisper", "speech", "tts", "sora", "video",
            "search", "computer-use", "instruct", "deep-research", "-chat", "-pro",
        ]
        guard !incompatibleMarkers.contains(where: baseID.contains) else {
            return false
        }
        if baseID.hasPrefix("gpt-5")
            || baseID.hasPrefix("gpt-4o")
            || baseID.hasPrefix("gpt-4.1")
            || baseID.hasPrefix("gpt-4.5") {
            return true
        }
        if baseID.hasPrefix("o1-preview")
            || baseID.hasPrefix("o1-mini")
            || baseID.hasPrefix("o3-mini") {
            return false
        }
        return baseID == "o1" || baseID.hasPrefix("o1-")
            || baseID == "o3" || baseID.hasPrefix("o3-")
            || baseID == "o4-mini" || baseID.hasPrefix("o4-mini-")
    }

    static func fallbackModels(preserving selectedModelID: String) -> [LLMOCRModel] {
        models(discovered: [], selectedModelID: selectedModelID)
    }

    static func models(
        discovered: [LLMOCRModel],
        selectedModelID: String
    ) -> [LLMOCRModel] {
        var models = discovered.filter { isSupportedImageModel(id: $0.id) }
        models.append(defaultModel)
        let selectedModelID = selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selectedModelID.isEmpty,
           !models.contains(where: { $0.id == selectedModelID }) {
            models.append(
                LLMOCRModel(id: selectedModelID, displayName: selectedModelID)
            )
        }
        return uniqueSorted(models)
    }

    private static func namedModel(id: String) -> LLMOCRModel {
        id == defaultModel.id ? defaultModel : LLMOCRModel(id: id, displayName: id)
    }

    private static func uniqueSorted(_ models: [LLMOCRModel]) -> [LLMOCRModel] {
        var seen = Set<String>()
        return models
            .map { namedModel(id: $0.id) }
            .filter { seen.insert($0.id).inserted }
            .sorted {
                let comparison = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                return comparison == .orderedSame
                    ? $0.id < $1.id
                    : comparison == .orderedAscending
            }
    }

    private static func isOpenAIReasoningModel(_ modelID: String) -> Bool {
        let value = modelID.lowercased()
        guard !value.hasPrefix("ft:"), !value.contains("-chat") else {
            return false
        }
        if value.hasPrefix("gpt-5") { return true }
        guard value.first == "o",
              let series = value.dropFirst().first,
              series.isNumber else {
            return false
        }
        let suffix = value.dropFirst(2)
        return suffix.isEmpty || suffix.first == "-" || suffix.first == "."
    }
}
