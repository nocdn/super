import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import QuartzCore

/// Super Cleanup: a Qwen3.5-2B full fine-tune on this user's dictations,
/// with its vocabulary trimmed from 248K to 53K tokens and 4-bit weights,
/// run in-process with MLX. Everything before the transcript (system prompt,
/// app, window title, dictionary, screen text, recent dictations, the field's
/// text) is the same for the whole dictation, so it is prefilled while the
/// user speaks; key-up pays only for the transcript and the reply.
/// MLX decodes this hybrid model about 1.6x faster than llama.cpp, and
/// prompt-lookup speculation halves the decode again (see
/// `DictateSuperCleanupModel.decodeSpeculative`).
actor DictateSuperCleanup {
    static let shared = DictateSuperCleanup()

    nonisolated static let modelFolderName = "super-cleanup-qwen3.5-2b"

    nonisolated struct Result: Sendable {
        let text: String
        let promptTokens: Int
        let prefilledTokens: Int
        let completionTokens: Int
        let modelPasses: Int
        let draftedTokens: Int
        let acceptedDraftTokens: Int
        let decodeMilliseconds: Double
    }

    nonisolated enum CleanupError: LocalizedError, Sendable {
        case modelMissing(String)
        case notLoaded
        case repeating
        case unfinished
        case addedNumber(String)

        var errorDescription: String? {
            switch self {
            case let .modelMissing(path): return "Super Cleanup model is not installed at \(path)"
            case .notLoaded: return "Super Cleanup model is not loaded"
            case .repeating: return "Super Cleanup started repeating itself"
            case .unfinished: return "Super Cleanup ran past the length of the transcript"
            case let .addedNumber(number): return "Super Cleanup added the number \(number), which the transcript never said"
            }
        }
    }

    private var context: ModelContext?
    private var stopTokenIDs: Set<Int> = []
    private var loadTask: Task<Void, Error>?
    /// The current dictation's prefilled prompt.
    private var prepared: DictateSuperCleanupModel.PrefilledPrompt?
    /// The prompt sections the loaded model was trained with.
    private var sections = DictateSuperCleanupModel.v5Sections

    nonisolated static func modelDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let bundleID = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent(modelFolderName, isDirectory: true)
    }

    /// Whether the model is in memory, so a rewrite starts right away.
    var isLoaded: Bool { context != nil }

    /// Idempotent: concurrent callers share one load.
    func ensureReady() async throws {
        if context != nil { return }
        if let loadTask {
            try await loadTask.value
            return
        }
        let task = Task { try await self.load() }
        loadTask = task
        defer { loadTask = nil }
        try await task.value
    }

    /// Runs the prompt up to the transcript through the model, so the
    /// rewrite at key-up starts from a warm cache. Safe to skip or race:
    /// the rewrite reuses it only when its prompt starts with these tokens.
    /// True once the prompt is prefilled.
    @discardableResult
    func prefill(_ promptContext: DictateSuperCleanupModel.PromptContext) async -> Bool {
        prepared = nil
        do {
            try await ensureReady()
            guard let context else { return false }
            let started = CACurrentMediaTime()
            let prompt = try DictateSuperCleanupModel.PrefilledPrompt(
                model: context.model, tokenizer: context.tokenizer, context: promptContext, sections: sections
            )
            prepared = prompt
            let tokens = prompt.tokens
            await SuperLog.info("Dictate Super Cleanup prefilled; tokens=\(tokens.count); milliseconds=\(Int((CACurrentMediaTime() - started) * 1000))")
            return true
        } catch {
            await SuperLog.warning("Dictate Super Cleanup prefill failed; error=\(error.localizedDescription)")
            return false
        }
    }

    /// Extends the prefilled prompt over the transcript so far, while the
    /// user is still speaking, so release leaves only the last block's
    /// tokens. Skipped unless it continues what is already prefilled.
    func extendPrefill(transcriptSoFar: String) async {
        guard let context, let prepared else { return }
        do {
            let started = CACurrentMediaTime()
            let added = try prepared.extend(model: context.model, tokenizer: context.tokenizer, transcriptSoFar: transcriptSoFar)
            guard added > 0 else { return }
            await SuperLog.info("Dictate Super Cleanup prefill extended; tokens=\(prepared.tokens.count); addedTokens=\(added); milliseconds=\(Int((CACurrentMediaTime() - started) * 1000))")
        } catch {
            await SuperLog.warning("Dictate Super Cleanup prefill extension failed; error=\(error.localizedDescription)")
        }
    }

    func rewrite(_ transcript: String, context promptContext: DictateSuperCleanupModel.PromptContext) async throws -> Result {
        try await ensureReady()
        guard let context else { throw CleanupError.notLoaded }
        let full = try DictateSuperCleanupModel.promptTokens(context.tokenizer, context: promptContext, sections: sections, transcript: transcript)
        var cache: [KVCache]
        var input = full
        var prefilledTokens = 0
        // Rewound after decoding, so a second rewrite of this dictation (the
        // release speculation, then the final text) reuses the prefill too.
        var rewind: DictateSuperCleanupModel.CacheSnapshot?
        if let prepared, let length = prepared.rewind(toPrefixOf: full) {
            cache = prepared.cache
            input = Array(full[length...])
            prefilledTokens = length
            if DictateSuperCleanupModel.canRewind(cache) {
                rewind = DictateSuperCleanupModel.CacheSnapshot(cache)
            } else {
                self.prepared = nil
            }
        } else {
            cache = try context.model.newCache(parameters: nil)
        }
        defer { rewind?.restore(cache) }
        let started = CACurrentMediaTime()
        // A cleanup is never much longer than what was said; one that runs
        // on has looped, and the raw transcript is the better text.
        let drafter = DictateSuperCleanupModel.TranscriptDrafter(transcript: transcript, tokenizer: context.tokenizer)
        let decoded = try decode(context, input: input, cache: cache, drafter: drafter, maxTokens: drafter.source.count * 3 / 2 + 32)
        switch decoded.stop {
        case .endOfText: break
        case .tokenLimit: throw CleanupError.unfinished
        case .loop: throw CleanupError.repeating
        }
        let text = context.tokenizer.decode(tokenIds: decoded.tokens, skipSpecialTokens: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A number the speaker never said was copied from the context (a
        // version on screen, a value in a recent dictation); the raw
        // transcript is the better text.
        if let number = DictateSuperCleanupNumbers.addedNumber(transcript: transcript, cleaned: text) {
            throw CleanupError.addedNumber(number)
        }
        return Result(
            text: text,
            promptTokens: full.count,
            prefilledTokens: prefilledTokens,
            completionTokens: decoded.tokens.count,
            modelPasses: decoded.passes,
            draftedTokens: decoded.draftedTokens,
            acceptedDraftTokens: decoded.acceptedDraftTokens,
            decodeMilliseconds: (CACurrentMediaTime() - started) * 1000
        )
    }

    private func load() async throws {
        let directory = Self.modelDirectory()
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path) else {
            await Self.publishStatus("Super Cleanup model is not installed.")
            throw CleanupError.modelMissing(directory.path)
        }
        await Self.publishStatus("Loading Super Cleanup into memory…")
        let started = CACurrentMediaTime()
        do {
            // Keep freed GPU buffers for reuse across dictations, but bounded.
            Memory.cacheLimit = 256 * 1024 * 1024
            let loaded = try await LLMModelFactory.shared.load(from: directory, using: DictateSuperCleanupTokenizerLoader())
            let fewRowLayers = DictateSuperCleanupKernels.install(in: loaded.model)
            var stops = loaded.configuration.eosTokenIds
            if let eos = loaded.tokenizer.eosTokenId { stops.insert(eos) }
            if let end = loaded.tokenizer.convertTokenToId("<|im_end|>") { stops.insert(end) }
            if let unknown = loaded.tokenizer.unknownTokenId { stops.insert(unknown) }
            stopTokenIDs = stops
            sections = DictateSuperCleanupModel.sections(in: directory)
            // Compiles the Metal kernels for single-token, multi-token and
            // full-length verify passes (two 16-row tiles) now rather than
            // on the first dictation.
            DictateSuperCleanupModel.process(model: loaded.model, tokens: Array(repeating: 0, count: DictateSuperCleanupModel.draftLength * 2 + 1), cache: try loaded.model.newCache(parameters: nil))
            let transcript = "Um, testing one two three, testing."
            let warmup = try DictateSuperCleanupModel.promptTokens(loaded.tokenizer, context: .init(app: "Notes"), sections: sections, transcript: transcript)
            _ = try decode(loaded, input: warmup, cache: loaded.model.newCache(parameters: nil), drafter: .init(transcript: transcript, tokenizer: loaded.tokenizer), maxTokens: 16)
            context = loaded
            let milliseconds = Int((CACurrentMediaTime() - started) * 1000)
            await SuperLog.info("Dictate Super Cleanup loaded; milliseconds=\(milliseconds); path=\(directory.path); fewRowLayers=\(fewRowLayers); sections=\(sections.map(\.rawValue).joined(separator: ","))")
            await Self.publishStatus("Super Cleanup is ready (Qwen3.5-2B fine-tune, MLX, on-device).")
        } catch {
            await SuperLog.error("Dictate Super Cleanup failed to load; error=\(error.localizedDescription)")
            await Self.publishStatus("Super Cleanup unavailable: \(error.localizedDescription)")
            throw error
        }
    }

    /// Speculative when every cache layer can be rewound, greedy otherwise.
    private func decode(_ context: ModelContext, input: [Int], cache: [KVCache], drafter: DictateSuperCleanupModel.TranscriptDrafter, maxTokens: Int) throws -> DictateSuperCleanupModel.Decoded {
        if DictateSuperCleanupModel.canRewind(cache) {
            return DictateSuperCleanupModel.decodeSpeculative(model: context.model, input: input, cache: cache, drafter: drafter, stopTokens: stopTokenIDs, maxTokens: maxTokens)
        }
        return try DictateSuperCleanupModel.decodeGreedy(model: context.model, input: input, cache: cache, stopTokens: stopTokenIDs, maxTokens: maxTokens)
    }

    private static func publishStatus(_ text: String) async {
        await MainActor.run { DictatePreferences.shared.setSuperCleanupStatusText(text) }
    }
}
