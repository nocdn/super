import Foundation
import Metal
import QuartzCore
import Tokenizers

/// On-device Super Cleanup v11 powered by our fine-tuned Nanbeige4.3-3B RPO
/// model (`nb3b-v11-soup-v10full-rpo`) running directly on Apple Silicon GPU
/// via custom Metal 4 NAX kernels (`NanbeigeMetalAssets/Kernels.metallib`).
///
/// Mirrors `DictateSuperCleanup` (Qwen3.5-2B MLX) so key-down context prefill,
/// streaming chunk extension, cursor-aware transcript speculation (100%
/// bit-exact greedy decode), loop detection, and hallucinated-number guards
/// all work seamlessly on the same dictation pipeline.
actor DictateSuperCleanupNanbeige {
    static let shared = DictateSuperCleanupNanbeige()

    nonisolated static let modelFolderName = "super-cleanup-nanbeige-3b"

    private static let bosTokenID: Int32 = 166_100 // <|im_start|>
    private static let eosTokenID: Int32 = 166_101 // <|im_end|>
    private static let endOfTextTokenID: Int32 = 166_102 // <|endoftext|>
    private static let stopTokenIDs: Set<Int32> = [eosTokenID, endOfTextTokenID]
    /// Fixed trailing tokens for `<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n`.
    private static let assistantSuffixTokens: [Int32] = [
        166_101, 13, 166_100, 66_354, 13, 166_103, 13, 13, 166_104, 13, 13,
    ]
    /// Exact 16-row NAX tile (1 anchor + 15 draft tokens): same hardware pass
    /// cost as block=10 on our 16-row decode kernels, ~1.5x fewer verify passes!
    private static let transcriptSpecBlockSize = 16

    /// Dedicated serial queue for synchronous Metal GPU command buffers so we
    /// never block Swift's cooperative thread pool.
    private let gpuQueue = DispatchQueue(label: "bartoszbak.org.Super.nanbeige-metal", qos: .userInitiated)

    private let customDirectory: URL?
    private let customMetallibURL: URL?

    init(directory: URL? = nil, metallibURL: URL? = nil) {
        self.customDirectory = directory
        self.customMetallibURL = metallibURL
    }

    private var engine: NanbeigeMetalEngine?
    private var tokenizerBox: SendableTokenizerBox?
    private var sections: [DictateSuperCleanupModel.Section] = DictateSuperCleanupModel.Section.allCases
    private var loadTask: Task<Void, Error>?
    private var activeContext: DictateSuperCleanupModel.PromptContext?
    private var activePrefixTokens: [Int32] = []

    nonisolated static func modelDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let bundleID = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return base
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent(modelFolderName, isDirectory: true)
    }

    nonisolated static func isInstalled(in directory: URL = modelDirectory()) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: directory.appendingPathComponent("model_q4.bin").path)
            && fm.fileExists(atPath: directory.appendingPathComponent("model_q4.json").path)
            && fm.fileExists(atPath: directory.appendingPathComponent("tokenizer.json").path)
    }

    var isLoaded: Bool { engine != nil && tokenizerBox != nil }

    /// Idempotent: concurrent callers share one load.
    func ensureReady() async throws {
        if engine != nil && tokenizerBox != nil { return }
        if let loadTask {
            try await loadTask.value
            return
        }
        let task = Task { try await self.load() }
        loadTask = task
        defer { loadTask = nil }
        try await task.value
    }

    /// Prefills the dictation context up to `Transcript:\n` at key-down so
    /// key-up only processes the transcript tokens and generates the reply.
    @discardableResult
    func prefill(_ promptContext: DictateSuperCleanupModel.PromptContext) async -> Bool {
        activeContext = promptContext
        activePrefixTokens = []
        do {
            try await ensureReady()
            guard let engine, let tokenizerBox else { return false }
            let started = CACurrentMediaTime()
            let tokens = Self.contextPrefixTokens(
                tokenizer: tokenizerBox.tokenizer,
                context: promptContext,
                sections: sections
            )
            let reused = try await runOnGPU {
                try engine.prefillPrefix(tokens: tokens)
            }
            activePrefixTokens = tokens
            let milliseconds = Int((CACurrentMediaTime() - started) * 1000)
            await SuperLog.info(
                "Dictate Super Cleanup v11 prefilled; tokens=\(tokens.count); reusedTokens=\(reused); milliseconds=\(milliseconds)"
            )
            return true
        } catch {
            await SuperLog.warning("Dictate Super Cleanup v11 prefill failed; error=\(error.localizedDescription)")
            return false
        }
    }

    /// Extends the cached KV prefix over the transcript spoken so far while
    /// chunked local transcription runs in the background. Because Nanbeige is
    /// pure GQA attention, rewinding to any matching prefix is O(1).
    func extendPrefill(transcriptSoFar: String) async {
        guard !activePrefixTokens.isEmpty, let engine, let tokenizerBox else { return }
        let trimmed = transcriptSoFar.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let started = CACurrentMediaTime()
            // Drop the last token of `trimmed` in case the final word continues
            // into a longer BPE token when more speech arrives.
            let partialTr = Self.encodeContinuation(tokenizerBox.tokenizer, text: trimmed)
            guard partialTr.count > 1 else { return }
            let tokens = activePrefixTokens + partialTr.dropLast()
            let reused = try await runOnGPU {
                try engine.prefillPrefix(tokens: tokens)
            }
            let added = max(0, tokens.count - reused)
            guard added > 0 else { return }
            let milliseconds = Int((CACurrentMediaTime() - started) * 1000)
            await SuperLog.info(
                "Dictate Super Cleanup v11 prefill extended; tokens=\(tokens.count); addedTokens=\(added); milliseconds=\(milliseconds)"
            )
        } catch {
            await SuperLog.warning("Dictate Super Cleanup v11 prefill extension failed; error=\(error.localizedDescription)")
        }
    }

    func rewrite(
        _ transcript: String,
        context promptContext: DictateSuperCleanupModel.PromptContext
    ) async throws -> DictateSuperCleanup.Result {
        try await ensureReady()
        guard let engine, let tokenizerBox else { throw DictateSuperCleanup.CleanupError.notLoaded }

        let started = CACurrentMediaTime()
        let prefixTokens: [Int32]
        if activeContext == promptContext && !activePrefixTokens.isEmpty {
            prefixTokens = activePrefixTokens
        } else {
            prefixTokens = Self.contextPrefixTokens(
                tokenizer: tokenizerBox.tokenizer,
                context: promptContext,
                sections: sections
            )
        }
        let sanitizedTranscript = Self.sanitizeContent(transcript)
        let transcriptTokens = Self.encodeContinuation(tokenizerBox.tokenizer, text: sanitizedTranscript)
        var builtTokens: [Int32] = []
        builtTokens.reserveCapacity(prefixTokens.count + transcriptTokens.count + Self.assistantSuffixTokens.count)
        builtTokens.append(contentsOf: prefixTokens)
        builtTokens.append(contentsOf: transcriptTokens)
        builtTokens.append(contentsOf: Self.assistantSuffixTokens)
        let fullTokens = builtTokens

        let maxTokens = max(1, transcriptTokens.count) * 3 / 2 + 32
        let decoded = try await runOnGPU {
            let drafter = NanbeigeTranscriptDrafter(
                transcript: sanitizedTranscript,
                transcriptTokens: transcriptTokens,
                tokenizer: tokenizerBox.tokenizer,
                eosTokenID: Self.eosTokenID,
                maxDraft: Self.transcriptSpecBlockSize - 1
            )
            return try engine.generateTranscriptSpec(
                prompt: fullTokens,
                drafter: drafter,
                maxTokens: maxTokens,
                stopTokens: Self.stopTokenIDs
            )
        }

        switch decoded.stop {
        case .endOfText: break
        case .tokenLimit: throw DictateSuperCleanup.CleanupError.unfinished
        case .loop: throw DictateSuperCleanup.CleanupError.repeating
        }

        let rawDecoded = tokenizerBox.tokenizer.decode(tokens: decoded.tokens.map(Int.init), skipSpecialTokens: true)
        let text = Self.cleanedOutput(rawDecoded)
        if let number = DictateSuperCleanupNumbers.addedNumber(transcript: transcript, cleaned: text) {
            throw DictateSuperCleanup.CleanupError.addedNumber(number)
        }

        return DictateSuperCleanup.Result(
            text: text,
            promptTokens: fullTokens.count,
            prefilledTokens: decoded.reusedTokens,
            completionTokens: decoded.tokens.count,
            modelPasses: decoded.passes,
            draftedTokens: decoded.draftedTokens,
            acceptedDraftTokens: decoded.acceptedDraftTokens,
            decodeMilliseconds: (CACurrentMediaTime() - started) * 1000
        )
    }

    private func load() async throws {
        let directory = customDirectory ?? Self.modelDirectory()
        guard Self.isInstalled(in: directory) else {
            await Self.publishStatus("Super Cleanup v11 model is not installed.")
            throw DictateSuperCleanup.CleanupError.modelMissing(directory.path)
        }
        guard let metallibURL = customMetallibURL ?? Bundle.main.url(
            forResource: "Kernels",
            withExtension: "metallib",
            subdirectory: "NanbeigeMetalAssets"
        ) else {
            let error = NanbeigeEngineError.missingMetalLibrary
            await Self.publishStatus("Super Cleanup v11 unavailable: \(error.localizedDescription)")
            throw error
        }

        await Self.publishStatus("Loading Super Cleanup v11 into memory…")
        let started = CACurrentMediaTime()
        do {
            let loadedSections = DictateSuperCleanupModel.sections(in: directory)
            let loadedTokenizer = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
            let loadedBox = SendableTokenizerBox(loadedTokenizer)
            let targetBase = directory.appendingPathComponent("model_q4").path
            let warmupTranscript = "Um, testing one two three, testing."
            let warmupPrefix = Self.contextPrefixTokens(
                tokenizer: loadedTokenizer,
                context: .init(app: "Notes"),
                sections: loadedSections
            )
            let warmupTrTokens = Self.encodeContinuation(loadedTokenizer, text: warmupTranscript)
            let warmupFull = warmupPrefix + warmupTrTokens + Self.assistantSuffixTokens

            let (loadedEngine, warmupDecoded) = try await runOnGPU {
                let eng = try NanbeigeMetalEngine(
                    targetBasePath: targetBase,
                    metallibURL: metallibURL,
                    initialMaxSeq: 4096
                )
                // Warm up both prefill (>16 rows) and speculative verify (<=16 rows)
                // Metal pipelines AND verify the Metal 4 NAX ABI self-check!
                let drafter = NanbeigeTranscriptDrafter(
                    transcript: warmupTranscript,
                    transcriptTokens: warmupTrTokens,
                    tokenizer: loadedBox.tokenizer,
                    eosTokenID: Self.eosTokenID,
                    maxDraft: Self.transcriptSpecBlockSize - 1
                )
                let res = try eng.generateTranscriptSpec(
                    prompt: warmupFull,
                    drafter: drafter,
                    maxTokens: 24,
                    stopTokens: Self.stopTokenIDs
                )
                eng.clearCachedPrefix()
                return (eng, res)
            }
            let warmupText = Self.cleanedOutput(
                loadedTokenizer.decode(tokens: warmupDecoded.tokens.map(Int.init), skipSpecialTokens: true)
            )
            guard warmupDecoded.stop == .endOfText,
                  warmupText.lowercased().contains("testing") else {
                throw NanbeigeEngineError.selfCheckFailed(
                    "warmup produced unexpected output (stop=\(warmupDecoded.stop), text=\(String(reflecting: warmupText)))"
                )
            }

            self.sections = loadedSections
            self.tokenizerBox = loadedBox
            self.engine = loadedEngine
            let milliseconds = Int((CACurrentMediaTime() - started) * 1000)
            let version = DictateSuperCleanupModel.version(in: directory) ?? "v11"
            await SuperLog.info(
                "Dictate Super Cleanup v11 loaded; version=\(version); milliseconds=\(milliseconds); warmupText=\(String(reflecting: warmupText)); path=\(directory.path); sections=\(loadedSections.map(\.rawValue).joined(separator: ","))"
            )
            await Self.publishStatus("Super Cleanup v11 is ready (Nanbeige 3B RPO, Metal 4, on-device).")
        } catch {
            await SuperLog.error("Dictate Super Cleanup v11 failed to load; error=\(error.localizedDescription)")
            await Self.publishStatus("Super Cleanup v11 unavailable: \(error.localizedDescription)")
            throw error
        }
    }

    private func runOnGPU<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            gpuQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func publishStatus(_ text: String) async {
        await MainActor.run { DictatePreferences.shared.setSuperCleanupV11StatusText(text) }
    }

    // MARK: - Exact Nanbeige Chat Template Tokenization

    /// Neutralizes any literal chat control tags that might appear in OCR text
    /// so untrusted screen text can never inject a chat turn.
    nonisolated private static func sanitizeContent(_ text: String) -> String {
        text
            .replacingOccurrences(of: "<|im_start|>", with: "")
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .replacingOccurrences(of: "<|endoftext|>", with: "")
    }

    /// Exact Nanbeige4.3-3B `enable_thinking=False` chat template, verified
    /// 100% token-for-token identical to Hugging Face `transformers`.
    /// (Bypasses `swift-jinja`, which preserves two leading newlines in
    /// Nanbeige's Jinja template before `<|im_start|>`.)
    nonisolated static func chatPromptString(
        context: DictateSuperCleanupModel.PromptContext,
        sections: [DictateSuperCleanupModel.Section],
        transcript: String
    ) -> String {
        let user = sanitizeContent(
            DictateSuperCleanupModel.userPrompt(context, sections: sections, transcript: transcript)
        )
        return "<|im_start|>system\n\(DictateSuperCleanupModel.systemPrompt)<|im_end|>\n<|im_start|>user\n\(user)<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
    }

    /// Encodes the exact prompt prefix ending at `Transcript:\n` (100%
    /// bit-exact with full-prompt tokenization, verified across 300/300 items).
    nonisolated static func contextPrefixTokens(
        tokenizer: any Tokenizers.Tokenizer,
        context: DictateSuperCleanupModel.PromptContext,
        sections: [DictateSuperCleanupModel.Section]
    ) -> [Int32] {
        let userPrefix = sanitizeContent(
            DictateSuperCleanupModel.userPrompt(context, sections: sections, transcript: "")
        )
        let prefix = "<|im_start|>system\n\(DictateSuperCleanupModel.systemPrompt)<|im_end|>\n<|im_start|>user\n\(userPrefix)"
        return tokenizer.encode(text: prefix, addSpecialTokens: false).map(Int32.init)
    }

    /// Encodes continuation text inside Nanbeige's Metaspace (`prepend_scheme:
    /// first`) BPE tokenizer WITHOUT injecting a spurious leading `▁`.
    nonisolated static func encodeContinuation(
        _ tokenizer: any Tokenizers.Tokenizer,
        text: String
    ) -> [Int32] {
        guard !text.isEmpty else { return [] }
        let encoded = tokenizer.encode(text: "<|im_start|>" + text, addSpecialTokens: false)
        if encoded.first == Int(bosTokenID) {
            return encoded.dropFirst().map(Int32.init)
        }
        return encoded.map(Int32.init)
    }

    nonisolated static func cleanedOutput(_ text: String) -> String {
        var s = text
        if let end = s.range(of: "</think>") {
            s = String(s[end.upperBound...])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Target-Only Nanbeige4.3-3B Metal 4 NAX Engine

nonisolated enum NanbeigeEngineError: LocalizedError, Sendable {
    case noMetalDevice
    case missingMetalLibrary
    case missingKernel(String)
    case bundleLoadFailed(String)
    case missingTensor(String)
    case bufferAllocationFailed(String)
    case promptTooLong(Int, Int)
    case selfCheckFailed(String)

    var errorDescription: String? {
        switch self {
        case .noMetalDevice: return "No Apple Silicon Metal GPU device available"
        case .missingMetalLibrary: return "Nanbeige Metal 4 kernel library is missing from the app bundle"
        case let .missingKernel(name): return "Nanbeige Metal kernel '\(name)' not found"
        case let .bundleLoadFailed(detail): return "Failed to load Nanbeige weights: \(detail)"
        case let .missingTensor(name): return "Nanbeige bundle is missing tensor '\(name)'"
        case let .bufferAllocationFailed(name): return "Failed to allocate Metal buffer '\(name)'"
        case let .promptTooLong(got, limit): return "Dictation prompt (\(got) tokens) exceeds Nanbeige max sequence (\(limit))"
        case let .selfCheckFailed(detail): return "Nanbeige Metal 4 self-check failed: \(detail)"
        }
    }
}

/// Wraps a `Tokenizers.Tokenizer` for transfer onto the dedicated serial GPU
/// queue. All encode/decode calls are serialized by the actor + `gpuQueue`.
private nonisolated final class SendableTokenizerBox: @unchecked Sendable {
    let tokenizer: any Tokenizers.Tokenizer

    init(_ tokenizer: any Tokenizers.Tokenizer) {
        self.tokenizer = tokenizer
    }
}

/// Word-aligned, case- and punctuation-insensitive speculative drafter for
/// Nanbeige4.3-3B (`Metaspace` tokenizer). Pre-strips obvious disfluencies
/// (`um`, `uh`, immediate stutters) in a shadow draft copy and uses O(1)
/// `convertIdToToken` decoding + `tokenStarts` slicing so CPU overhead is
/// ~0.01 ms/pass. 100% mathematically bit-exact greedy because
/// `NanbeigeMetalEngine` verifies every drafted token against exact target argmax.
private nonisolated struct NanbeigeTranscriptDrafter {
    let transcript: String
    let shadowTranscript: String
    let sourceWithEOS: [Int32]
    let shadowTokensWithEOS: [Int32]
    let tokenizer: any Tokenizers.Tokenizer
    let eosTokenID: Int32
    let maxDraft: Int

    private let shadowWords: [(key: String, range: Range<String.Index>)]
    private let origWords: [(key: String, range: Range<String.Index>)]
    private let shadowTokenStarts: [String.Index: Int]
    private let origTokenStarts: [String.Index: Int]
    private var wordCursor: Int = 0
    private var tokenCursor: Int = 0

    // Precompiled regexes for shadow disfluency pre-cleaning (compiled once).
    private static let reSentStartFiller = try! NSRegularExpression(
        pattern: #"(^|[.?!]\s+)(?:[Uu]mm?|[Uu]hh?|[Ee]rm)(?:,\s*|\s+)([a-zA-Z])"#
    )
    private static let reMidFiller = try! NSRegularExpression(
        pattern: #",?\s+\b(?:[Uu]mm?|[Uu]hh?|[Ee]rm)\b,?(?=\s)"#
    )
    private static let reStutter = try! NSRegularExpression(
        pattern: #"\b([A-Za-z'\u2019]+)(?:,\s*|\s+)\1\b"#,
        options: .caseInsensitive
    )
    private static let reTrailingFiller = try! NSRegularExpression(
        pattern: #",?\s+\b(?:you know|umm?|uhh?|erm)\b[.?!]?\s*$"#,
        options: .caseInsensitive
    )

    init(
        transcript: String,
        transcriptTokens: [Int32],
        tokenizer: any Tokenizers.Tokenizer,
        eosTokenID: Int32,
        maxDraft: Int
    ) {
        self.transcript = transcript
        let shadow = Self.cleanDraftTranscript(transcript)
        self.shadowTranscript = shadow
        var src = transcriptTokens
        src.append(eosTokenID)
        self.sourceWithEOS = src

        let shadowRawTokens: [Int32]
        if shadow == transcript {
            shadowRawTokens = transcriptTokens
        } else {
            shadowRawTokens = DictateSuperCleanupNanbeige.encodeContinuation(tokenizer, text: shadow)
        }
        var shadowSrc = shadowRawTokens
        shadowSrc.append(eosTokenID)
        self.shadowTokensWithEOS = shadowSrc

        self.tokenizer = tokenizer
        self.eosTokenID = eosTokenID
        self.maxDraft = max(1, maxDraft)
        self.shadowWords = Self.words(in: shadow).map { (shadow[$0].lowercased(), $0) }
        self.origWords = (shadow == transcript)
            ? self.shadowWords
            : Self.words(in: transcript).map { (transcript[$0].lowercased(), $0) }
        self.shadowTokenStarts = Self.buildTokenStarts(text: shadow, tokens: shadowRawTokens, tokenizer: tokenizer)
        self.origTokenStarts = (shadow == transcript)
            ? self.shadowTokenStarts
            : Self.buildTokenStarts(text: transcript, tokens: transcriptTokens, tokenizer: tokenizer)
    }

    mutating func propose(after context: [Int32], limit: Int) -> [Int32] {
        let cap = min(maxDraft, limit)
        guard cap > 0 else { return [] }

        if let draft = wordAlignedDraft(after: context, limit: cap) {
            return draft
        }
        if let draft = ngramDraft(after: context, limit: cap) {
            return draft
        }
        if context.count <= 2, tokenCursor < shadowTokensWithEOS.count {
            let start = min(tokenCursor + 1, shadowTokensWithEOS.count)
            let end = min(shadowTokensWithEOS.count, start + cap)
            if start < end {
                return Array(shadowTokensWithEOS[start..<end])
            }
        }
        return []
    }

    private mutating func wordAlignedDraft(after context: [Int32], limit: Int) -> [Int32]? {
        guard !shadowWords.isEmpty, !context.isEmpty else { return nil }
        let window = 16
        let tailTokens = context.suffix(window)
        let text = fastDecodeTail(tailTokens)
        var tail = Self.words(in: text).map { text[$0].lowercased() }
        if context.count > window, !tail.isEmpty { tail.removeFirst() }
        guard let last = tail.last else { return nil }

        let partial = text.last.map(Self.isWordCharacter) ?? false
        let endedWithPunct = !partial && (text.last.map(Self.isPunctuation) ?? false)
        let endedWithSpace = text.last?.isWhitespace ?? false

        if let draft = alignInSource(
            srcText: shadowTranscript,
            srcWords: shadowWords,
            srcTokensWithEOS: shadowTokensWithEOS,
            tokenStarts: shadowTokenStarts,
            isShadow: true,
            tail: tail,
            last: last,
            partial: partial,
            endedWithPunct: endedWithPunct,
            endedWithSpace: endedWithSpace,
            limit: limit
        ) {
            return draft
        }
        if shadowTranscript != transcript {
            return alignInSource(
                srcText: transcript,
                srcWords: origWords,
                srcTokensWithEOS: sourceWithEOS,
                tokenStarts: origTokenStarts,
                isShadow: false,
                tail: tail,
                last: last,
                partial: partial,
                endedWithPunct: endedWithPunct,
                endedWithSpace: endedWithSpace,
                limit: limit
            )
        }
        return nil
    }

    private mutating func alignInSource(
        srcText: String,
        srcWords: [(key: String, range: Range<String.Index>)],
        srcTokensWithEOS: [Int32],
        tokenStarts: [String.Index: Int],
        isShadow: Bool,
        tail: [String],
        last: String,
        partial: Bool,
        endedWithPunct: Bool,
        endedWithSpace: Bool,
        limit: Int
    ) -> [Int32]? {
        guard !srcWords.isEmpty else { return nil }
        var best: (rankForward: Int, distance: Int, index: Int)?
        for n in stride(from: min(3, tail.count), through: 1, by: -1) where srcWords.count >= n {
            let want = tail.suffix(n)
            for start in 0...(srcWords.count - n) {
                let index = start + n - 1
                let key = srcWords[index].key
                guard partial ? key.hasPrefix(last) : key == last,
                      zip(srcWords[start..<index], want.dropLast()).allSatisfy({ $0.key == $1 }) else { continue }
                let distance = abs(index - wordCursor)
                let forward = index >= wordCursor
                // For single-word matches within a local window, strongly prefer
                // forward progress so repeated common words ("if", "the") don't jump back.
                let rankForward = (n == 1 && distance < 25) ? (forward ? 0 : 1) : 0
                if let cur = best {
                    let better: Bool
                    if rankForward != cur.rankForward {
                        better = rankForward < cur.rankForward
                    } else if distance != cur.distance {
                        better = distance < cur.distance
                    } else {
                        better = forward && !(cur.index >= wordCursor)
                    }
                    if better { best = (rankForward, distance, index) }
                } else {
                    best = (rankForward, distance, index)
                }
            }
            if best != nil { break }
        }
        guard let index = best?.index else { return nil }

        var cut: String.Index
        let nextIdx = index + 1
        if partial && srcWords[index].key != last {
            cut = srcText.index(
                srcWords[index].range.lowerBound,
                offsetBy: last.count,
                limitedBy: srcWords[index].range.upperBound
            ) ?? srcWords[index].range.upperBound
        } else {
            cut = srcWords[index].range.upperBound
            if endedWithPunct {
                while cut < srcText.endIndex && Self.isPunctuation(srcText[cut]) {
                    cut = srcText.index(after: cut)
                }
            }
            if endedWithSpace {
                while cut < srcText.endIndex && srcText[cut] == " " {
                    cut = srcText.index(after: cut)
                }
            }
        }
        if isShadow { wordCursor = nextIdx }

        if cut >= srcText.endIndex {
            return [eosTokenID]
        }

        // Fast path (O(1)): slice directly from pre-tokenized source when `cut`
        // aligns on a token boundary (handles ~95% of verify passes in <0.001 ms!).
        if let tokStart = tokenStarts[cut] {
            let tokEnd = min(srcTokensWithEOS.count, tokStart + limit)
            if tokStart < tokEnd {
                return Array(srcTokensWithEOS[tokStart..<tokEnd])
            }
        }

        let stop = nextIdx + 2 * limit + 4
        let end = stop < srcWords.count ? srcWords[stop].range.lowerBound : srcText.endIndex
        let rest = srcText[cut..<end]
        if rest.isEmpty {
            return end == srcText.endIndex ? [eosTokenID] : nil
        }

        var draft = DictateSuperCleanupNanbeige.encodeContinuation(tokenizer, text: String(rest))
        if draft.count > limit {
            draft = Array(draft.prefix(limit))
        } else if end == srcText.endIndex && draft.count < limit {
            draft.append(eosTokenID)
        }
        return draft.isEmpty ? nil : draft
    }

    private func fastDecodeTail(_ tokens: ArraySlice<Int32>) -> String {
        var result = ""
        result.reserveCapacity(tokens.count * 6)
        for tid in tokens {
            guard let raw = tokenizer.convertIdToToken(Int(tid)) else {
                return tokenizer.decode(tokens: tokens.map(Int.init), skipSpecialTokens: true)
            }
            if raw == "<0x0A>" {
                result.append("\n")
            } else if raw.hasPrefix("<0x") || raw.hasPrefix("<|") {
                return tokenizer.decode(tokens: tokens.map(Int.init), skipSpecialTokens: true)
            } else {
                result.append(raw.replacingOccurrences(of: "\u{2581}", with: " "))
            }
        }
        return result
    }

    private static func buildTokenStarts(
        text: String,
        tokens: [Int32],
        tokenizer: any Tokenizers.Tokenizer
    ) -> [String.Index: Int] {
        var starts: [String.Index: Int] = [:]
        starts.reserveCapacity(tokens.count)
        var pos = text.startIndex
        for (idx, tid) in tokens.enumerated() {
            guard let raw = tokenizer.convertIdToToken(Int(tid)) else { return [:] }
            let piece: String
            if raw == "<0x0A>" {
                piece = "\n"
            } else if raw.hasPrefix("<0x") || raw.hasPrefix("<|") {
                return [:]
            } else {
                piece = raw.replacingOccurrences(of: "\u{2581}", with: " ")
            }
            guard text[pos...].hasPrefix(piece) else { return [:] }
            starts[pos] = idx
            pos = text.index(pos, offsetBy: piece.count)
        }
        return starts
    }

    /// Pre-strips high-confidence disfluencies (`um`, `uh`, immediate word
    /// stutters, trailing `, you know`) in a shadow copy used ONLY for drafting.
    /// Verification always checks exact target argmax, so output stays 100% bit-exact.
    private static func cleanDraftTranscript(_ transcript: String) -> String {
        var s = transcript
        // 1. Sentence-start fillers ("Um, right now" -> "Right now", ". Uh, if" -> ". If")
        let fullRange1 = NSRange(s.startIndex..<s.endIndex, in: s)
        let matches1 = reSentStartFiller.matches(in: s, range: fullRange1)
        for m in matches1.reversed() {
            guard let whole = Range(m.range, in: s),
                  let g1 = Range(m.range(at: 1), in: s),
                  let g2 = Range(m.range(at: 2), in: s) else { continue }
            s.replaceSubrange(whole, with: String(s[g1]) + s[g2].uppercased())
        }
        // 2. Mid-sentence fillers (", um, " -> " ", ", uh, um, " -> " ")
        for _ in 0..<4 {
            let r = NSRange(s.startIndex..<s.endIndex, in: s)
            let next = reMidFiller.stringByReplacingMatches(in: s, range: r, withTemplate: "")
            if next == s { break }
            s = next
        }
        // 3. Immediate word stutters ("If, if" -> "If", "the, the" -> "the")
        for _ in 0..<3 {
            let r = NSRange(s.startIndex..<s.endIndex, in: s)
            let next = reStutter.stringByReplacingMatches(in: s, range: r, withTemplate: "$1")
            if next == s { break }
            s = next
        }
        // 4. Trailing filler (", you know" / ", um" at very end -> ".")
        let r4 = NSRange(s.startIndex..<s.endIndex, in: s)
        s = reTrailingFiller.stringByReplacingMatches(in: s, range: r4, withTemplate: ".")
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        s = s.replacingOccurrences(of: " ,", with: ",")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private mutating func ngramDraft(after context: [Int32], limit: Int) -> [Int32]? {
        let tLen = sourceWithEOS.count
        let n = context.count
        guard tLen > 2 && n >= 2 else { return nil }

        for ng in [4, 3, 2] {
            if n < ng || tLen <= ng { continue }
            let tailStart = n - ng
            var nearest: Int?
            var latest: Int?
            for pos in 0..<(tLen - ng) {
                var ok = true
                for j in 0..<ng {
                    if sourceWithEOS[pos + j] != context[tailStart + j] { ok = false; break }
                }
                if ok {
                    latest = pos
                    if nearest == nil, pos + ng >= tokenCursor - 4 { nearest = pos }
                }
            }
            guard let match = nearest ?? latest else { continue }
            let start = match + ng
            let avail = min(limit, tLen - start)
            guard avail >= 1 else { continue }
            tokenCursor = start + avail
            return Array(sourceWithEOS[start..<(start + avail)])
        }
        return nil
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "'" || ch == "\u{2019}"
    }

    private static func isPunctuation(_ ch: Character) -> Bool {
        ch == "," || ch == "." || ch == ";" || ch == ":" || ch == "?" || ch == "!"
    }

    private static func isSoftGap(_ gap: Substring) -> Bool {
        !gap.contains(where: { $0 == "." || $0 == "?" || $0 == "!" || $0 == "\n" })
    }

    private static func words(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start: String.Index?
        for idx in text.indices {
            if isWordCharacter(text[idx]) {
                if start == nil { start = idx }
            } else if let begin = start {
                ranges.append(begin..<idx)
                start = nil
            }
        }
        if let begin = start { ranges.append(begin..<text.endIndex) }
        return ranges
    }
}

private nonisolated final class NanbeigeMappedBundle {
    struct TensorMeta: Decodable {
        let offset: Int
        let bytes: Int
        let bits: Int?
        let n: Int?
    }

    let buffer: MTLBuffer
    let tensors: [String: TensorMeta]

    init(device: MTLDevice, basePath: String) throws {
        let jsonURL = URL(fileURLWithPath: basePath + ".json")
        let jsonData = try Data(contentsOf: jsonURL)
        self.tensors = try JSONDecoder().decode([String: TensorMeta].self, from: jsonData)

        let binPath = basePath + ".bin"
        let fd = open(binPath, O_RDONLY)
        guard fd >= 0 else {
            throw NanbeigeEngineError.bundleLoadFailed("could not open \(binPath)")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw NanbeigeEngineError.bundleLoadFailed("fstat failed on \(binPath)")
        }
        let fileSize = Int(st.st_size)
        let pageSize = max(4096, Int(sysconf(_SC_PAGESIZE)))
        let aligned = ((fileSize + pageSize - 1) / pageSize) * pageSize

        let mapped = mmap(nil, aligned, PROT_READ, MAP_PRIVATE, fd, 0)
        guard mapped != MAP_FAILED, let ptr = mapped else {
            throw NanbeigeEngineError.bundleLoadFailed("mmap failed for \(binPath)")
        }
        madvise(ptr, aligned, MADV_WILLNEED)

        guard let buf = device.makeBuffer(
            bytesNoCopy: ptr,
            length: aligned,
            options: .storageModeShared,
            deallocator: { p, len in munmap(p, len) }
        ) else {
            munmap(ptr, aligned)
            throw NanbeigeEngineError.bundleLoadFailed("makeBuffer(bytesNoCopy:) failed")
        }
        self.buffer = buf
    }

    func off(_ name: String) throws -> Int {
        guard let t = tensors[name] else { throw NanbeigeEngineError.missingTensor(name) }
        return t.offset
    }

    func bits(_ name: String) -> Int { tensors[name]?.bits ?? 4 }
}

/// Pure target-only Nanbeige4.3-3B Metal 4 engine (zero draft buffers).
/// All methods MUST be called serially (enforced by `DictateSuperCleanupNanbeige.gpuQueue`).
private nonisolated final class NanbeigeMetalEngine: @unchecked Sendable {
    private struct AttnParams {
        var M: Int32
        var offset: Int32
        var maxSeq: Int32
        var causal: Int32
        var ropeTheta: Float
        var eps: Float
    }

    private struct FlashNaxParams {
        var M: Int32
        var offset: Int32
        var maxSeq: Int32
        var causal: Int32
        var nSplits: Int32
        var _pad0: Int32 = 0
        var treeMask: (UInt16, UInt16, UInt16, UInt16, UInt16, UInt16, UInt16, UInt16,
                       UInt16, UInt16, UInt16, UInt16, UInt16, UInt16, UInt16, UInt16) =
            (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    }

    private struct LayerOffsets {
        let anorm: Int, mnorm: Int
        let qkvQ: Int, qkvS: Int, attnQ8: Bool
        let oQ: Int, oS: Int
        let gQ: Int, gS: Int
        let uQ: Int, uS: Int
        let dQ: Int, dS: Int
    }

    struct DecodeResult: Sendable {
        let tokens: [Int32]
        let stop: DictateSuperCleanupModel.Stop
        let reusedTokens: Int
        let passes: Int
        let draftedTokens: Int
        let acceptedDraftTokens: Int
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let target: NanbeigeMappedBundle

    private let D = 3072
    private let I = 10752
    private let H = 48
    private let KVH = 8
    private let HD = 128
    private let nPhysLayers = 22
    private let numLoops = 2
    private let nLogLayers = 44
    private let vocabFull = 166_144
    private let ropeTheta: Float = 120_000_000.0
    private let eps: Float = 1e-5
    private let maxChunk = 256
    private let maxSplits = 8
    private let hardMaxSeq = 8192

    // Metal 4 NAX Pipelines (target-only)
    private let pEmbed: MTLComputePipelineState
    private let pRmsNorm: MTLComputePipelineState
    private let pQ4_3072_t1: MTLComputePipelineState
    private let pQ4_6144_r_t1: MTLComputePipelineState
    private let pQ4_10752_r_t1: MTLComputePipelineState
    private let pQ4_gu_t1: MTLComputePipelineState
    private let pQ8_3072_t1: MTLComputePipelineState
    private let pQ8_6144_r_t1: MTLComputePipelineState
    private let pPfQ4_3072: MTLComputePipelineState
    private let pPfQ4_6144_r: MTLComputePipelineState
    private let pPfQ4_10752_r: MTLComputePipelineState
    private let pPfQ4_gu: MTLComputePipelineState
    private let pPfQ8_3072: MTLComputePipelineState
    private let pPfQ8_6144_r: MTLComputePipelineState
    private let pHeadArgmaxQ4: MTLComputePipelineState
    private let pHeadArgmaxQ8: MTLComputePipelineState
    private let pArgmaxFinal: MTLComputePipelineState
    private let pTargetRopeKV: MTLComputePipelineState
    private let pGqa6FlashNax: MTLComputePipelineState
    private let pFlashSplitReduce: MTLComputePipelineState

    // Weight offsets
    private let tEmbedQ: Int, tEmbedS: Int, tNormW: Int
    private let tHeadQ: Int, tHeadS: Int, tHeadQ8: Bool
    private let tLayers: [LayerOffsets]

    // Scratch & KV Cache Buffers
    private let tokBuf: MTLBuffer
    private let xBuf: MTLBuffer
    private let normBuf: MTLBuffer
    private let qkvBuf: MTLBuffer
    private let attnOutBuf: MTLBuffer
    private let mlpBuf: MTLBuffer
    private let splitOBuf: MTLBuffer
    private let splitMBuf: MTLBuffer
    private let splitLBuf: MTLBuffer
    private let partValBuf: MTLBuffer
    private let partIdxBuf: MTLBuffer
    private let argmaxOutBuf: MTLBuffer

    private var maxSeq: Int
    private var kvLayerBytes: Int
    private var tKCache: MTLBuffer
    private var tVCache: MTLBuffer

    /// Exact tokens currently populated in `tKCache[0..<cachedPrefixTokens.count]`.
    private var cachedPrefixTokens: [Int32] = []
    private var tPos: Int = 0

    init(targetBasePath: String, metallibURL: URL, initialMaxSeq: Int = 4096) throws {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else {
            throw NanbeigeEngineError.noMetalDevice
        }
        self.device = dev
        self.queue = q

        let lib = try dev.makeLibrary(URL: metallibURL)
        func pipe(_ name: String) throws -> MTLComputePipelineState {
            guard let fn = lib.makeFunction(name: name) else {
                throw NanbeigeEngineError.missingKernel(name)
            }
            return try dev.makeComputePipelineState(function: fn)
        }

        pEmbed = try pipe("embed_lookup_i8")
        pRmsNorm = try pipe("rmsnorm_3072")
        pQ4_3072_t1 = try pipe("q4_3072_t1")
        pQ4_6144_r_t1 = try pipe("q4_6144_r_t1")
        pQ4_10752_r_t1 = try pipe("q4_10752_r_t1")
        pQ4_gu_t1 = try pipe("q4_gu_3072_t1")
        pQ8_3072_t1 = try pipe("q8_3072_t1")
        pQ8_6144_r_t1 = try pipe("q8_6144_r_t1")
        pPfQ4_3072 = try pipe("pf2x2_q4_3072")
        pPfQ4_6144_r = try pipe("pf2x2_q4_6144_r")
        pPfQ4_10752_r = try pipe("pf2x2_q4_10752_r")
        pPfQ4_gu = try pipe("pf2x2_q4_gu_3072")
        pPfQ8_3072 = try pipe("pf2x2_q8_3072")
        pPfQ8_6144_r = try pipe("pf2x2_q8_6144_r")
        pHeadArgmaxQ4 = try pipe("head_argmax_q4")
        pHeadArgmaxQ8 = try pipe("head_argmax_q8")
        pArgmaxFinal = try pipe("argmax_final")
        pTargetRopeKV = try pipe("target_rope_kv")
        pGqa6FlashNax = try pipe("gqa6_flash_nax")
        pFlashSplitReduce = try pipe("flash_split_reduce")

        let bundle = try NanbeigeMappedBundle(device: dev, basePath: targetBasePath)
        self.target = bundle
        self.tEmbedQ = try bundle.off("embed.q")
        self.tEmbedS = try bundle.off("embed.s")
        self.tNormW = try bundle.off("norm.w")
        self.tHeadQ = try bundle.off("head.q")
        self.tHeadS = try bundle.off("head.s")
        self.tHeadQ8 = (bundle.bits("head.q") == 8)

        var layers: [LayerOffsets] = []
        layers.reserveCapacity(nPhysLayers)
        for i in 0..<nPhysLayers {
            let p = "l.\(i)."
            layers.append(LayerOffsets(
                anorm: try bundle.off(p + "anorm"),
                mnorm: try bundle.off(p + "mnorm"),
                qkvQ: try bundle.off(p + "qkv.q"),
                qkvS: try bundle.off(p + "qkv.s"),
                attnQ8: bundle.bits(p + "qkv.q") == 8,
                oQ: try bundle.off(p + "o.q"),
                oS: try bundle.off(p + "o.s"),
                gQ: try bundle.off(p + "g.q"),
                gS: try bundle.off(p + "g.s"),
                uQ: try bundle.off(p + "u.q"),
                uS: try bundle.off(p + "u.s"),
                dQ: try bundle.off(p + "d.q"),
                dS: try bundle.off(p + "d.s")
            ))
        }
        self.tLayers = layers

        func alloc(_ bytes: Int, _ label: String) throws -> MTLBuffer {
            guard let b = dev.makeBuffer(length: max(64, bytes), options: .storageModeShared) else {
                throw NanbeigeEngineError.bufferAllocationFailed(label)
            }
            return b
        }

        self.tokBuf = try alloc(maxChunk * 4, "tokBuf")
        self.xBuf = try alloc(maxChunk * D * 2, "xBuf")
        self.normBuf = try alloc(maxChunk * D * 2, "normBuf")
        self.qkvBuf = try alloc(maxChunk * 8192 * 2, "qkvBuf")
        self.attnOutBuf = try alloc(maxChunk * 6144 * 2, "attnOutBuf")
        self.mlpBuf = try alloc(maxChunk * I * 2, "mlpBuf")
        self.splitOBuf = try alloc(maxSplits * 16 * 6144 * 4, "splitOBuf")
        self.splitMBuf = try alloc(maxSplits * 48 * 16 * 4, "splitMBuf")
        self.splitLBuf = try alloc(maxSplits * 48 * 16 * 4, "splitLBuf")

        let nParts = (vocabFull + 63) / 64
        self.partValBuf = try alloc(16 * nParts * 4, "partValBuf")
        self.partIdxBuf = try alloc(16 * nParts * 4, "partIdxBuf")
        self.argmaxOutBuf = try alloc(16 * 4, "argmaxOutBuf")

        self.maxSeq = initialMaxSeq
        self.kvLayerBytes = KVH * initialMaxSeq * HD * 2
        self.tKCache = try alloc(nLogLayers * kvLayerBytes, "tKCache")
        self.tVCache = try alloc(nLogLayers * kvLayerBytes, "tVCache")
    }

    func clearCachedPrefix() {
        cachedPrefixTokens = []
        tPos = 0
    }

    private func ensureCapacity(for neededSeq: Int) throws {
        guard neededSeq > maxSeq else { return }
        guard neededSeq <= hardMaxSeq else {
            throw NanbeigeEngineError.promptTooLong(neededSeq, hardMaxSeq)
        }
        let nextSeq = min(hardMaxSeq, max(maxSeq * 2, ((neededSeq + 1023) / 1024) * 1024))
        let nextLayerBytes = KVH * nextSeq * HD * 2
        guard let k = device.makeBuffer(length: nLogLayers * nextLayerBytes, options: .storageModeShared),
              let v = device.makeBuffer(length: nLogLayers * nextLayerBytes, options: .storageModeShared) else {
            throw NanbeigeEngineError.bufferAllocationFailed("tKCache/tVCache resize \(nextSeq)")
        }
        self.maxSeq = nextSeq
        self.kvLayerBytes = nextLayerBytes
        self.tKCache = k
        self.tVCache = v
        self.cachedPrefixTokens = []
        self.tPos = 0
    }

    /// Populates the KV cache with `tokens`, reusing any matching prefix
    /// already present in `cachedPrefixTokens`. Returns the reused token count.
    @discardableResult
    func prefillPrefix(tokens: [Int32]) throws -> Int {
        guard !tokens.isEmpty else { return 0 }
        try ensureCapacity(for: tokens.count + 64)

        let lcp = longestCommonPrefix(tokens, cachedPrefixTokens)
        if lcp == tokens.count {
            return lcp
        }
        // Trim cachedPrefixTokens to `lcp` before writing at offset `lcp` so a
        // mid-prefill failure never leaves stale tokens marked as valid.
        cachedPrefixTokens = Array(cachedPrefixTokens.prefix(lcp))
        var pos = lcp
        while pos < tokens.count {
            let chunk = min(maxChunk, tokens.count - pos)
            let tokPtr = tokBuf.contents().assumingMemoryBound(to: Int32.self)
            for i in 0..<chunk { tokPtr[i] = tokens[pos + i] }

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw NanbeigeEngineError.bufferAllocationFailed("commandBuffer")
            }
            encodeTargetForward(enc, M: chunk, offset: pos, argmaxRows: 0)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pos += chunk
        }
        cachedPrefixTokens = tokens
        tPos = tokens.count
        return lcp
    }

    /// Runs prompt prefill (reusing any cached prefix) and decodes with
    /// word-aligned transcript speculation (100% bit-exact greedy).
    func generateTranscriptSpec(
        prompt: [Int32],
        drafter initialDrafter: NanbeigeTranscriptDrafter,
        maxTokens: Int,
        stopTokens: Set<Int32>
    ) throws -> DecodeResult {
        guard !prompt.isEmpty else {
            return DecodeResult(tokens: [], stop: .endOfText, reusedTokens: 0, passes: 0, draftedTokens: 0, acceptedDraftTokens: 0)
        }
        try ensureCapacity(for: prompt.count + maxTokens + 32)

        // Reuse up to `prompt.count - 1` tokens so the final prompt token runs
        // through `lm_head_argmax` to yield the first generated token.
        let lcp = min(longestCommonPrefix(prompt, cachedPrefixTokens), max(0, prompt.count - 1))
        cachedPrefixTokens = Array(cachedPrefixTokens.prefix(lcp))

        var pos = lcp
        while pos < prompt.count {
            let chunk = min(maxChunk, prompt.count - pos)
            let isLast = (pos + chunk == prompt.count)
            let tokPtr = tokBuf.contents().assumingMemoryBound(to: Int32.self)
            for i in 0..<chunk { tokPtr[i] = prompt[pos + i] }

            guard let cb = queue.makeCommandBuffer(),
                  let enc = cb.makeComputeCommandEncoder() else {
                throw NanbeigeEngineError.bufferAllocationFailed("commandBuffer")
            }
            encodeTargetForward(enc, M: chunk, offset: pos, argmaxRows: isLast ? 1 : 0)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            pos += chunk
        }
        // Prompt KV cache [0..<prompt.count] is now exact and stays untouched
        // during decode (which writes strictly at offset >= prompt.count).
        cachedPrefixTokens = prompt
        tPos = prompt.count

        let firstTok = argmaxOutBuf.contents().assumingMemoryBound(to: Int32.self)[0]
        if stopTokens.contains(firstTok) {
            return DecodeResult(tokens: [], stop: .endOfText, reusedTokens: lcp, passes: 1, draftedTokens: 0, acceptedDraftTokens: 0)
        }

        var drafter = initialDrafter
        var out: [Int32] = [firstTok]
        var outInts: [Int] = [Int(firstTok)]
        var nextTok = firstTok
        var passes = 1
        var totDraft = 0
        var totAcc = 0

        while out.count < maxTokens && !stopTokens.contains(nextTok) && tPos + 16 < maxSeq {
            passes += 1
            let rem = maxTokens - out.count
            let draftToks = drafter.propose(after: out, limit: min(15, rem))
            totDraft += draftToks.count
            var blk = [nextTok]
            blk.append(contentsOf: draftToks)

            let preds = try verifyBlock(tokens: blk)
            var nAcc = 0
            for j in 0..<draftToks.count {
                if preds[j] == draftToks[j] { nAcc += 1 } else { break }
            }
            totAcc += nAcc
            tPos += (1 + nAcc)

            var stopped = false
            for j in 0..<nAcc {
                let tok = draftToks[j]
                if stopTokens.contains(tok) {
                    return DecodeResult(
                        tokens: out, stop: .endOfText, reusedTokens: lcp,
                        passes: passes, draftedTokens: totDraft, acceptedDraftTokens: totAcc
                    )
                }
                out.append(tok)
                outInts.append(Int(tok))
                if DictateSuperCleanupModel.endsInLoop(outInts) {
                    return DecodeResult(
                        tokens: out, stop: .loop, reusedTokens: lcp,
                        passes: passes, draftedTokens: totDraft, acceptedDraftTokens: totAcc
                    )
                }
                if out.count >= maxTokens { stopped = true; break }
            }
            if stopped {
                if stopTokens.contains(preds[nAcc]) {
                    return DecodeResult(
                        tokens: out, stop: .endOfText, reusedTokens: lcp,
                        passes: passes, draftedTokens: totDraft, acceptedDraftTokens: totAcc
                    )
                }
            } else {
                nextTok = preds[nAcc]
                if stopTokens.contains(nextTok) {
                    return DecodeResult(
                        tokens: out, stop: .endOfText, reusedTokens: lcp,
                        passes: passes, draftedTokens: totDraft, acceptedDraftTokens: totAcc
                    )
                }
                out.append(nextTok)
                outInts.append(Int(nextTok))
                if DictateSuperCleanupModel.endsInLoop(outInts) {
                    return DecodeResult(
                        tokens: out, stop: .loop, reusedTokens: lcp,
                        passes: passes, draftedTokens: totDraft, acceptedDraftTokens: totAcc
                    )
                }
            }
        }

        let stop: DictateSuperCleanupModel.Stop = stopTokens.contains(nextTok) ? .endOfText : .tokenLimit
        return DecodeResult(
            tokens: out, stop: stop, reusedTokens: lcp,
            passes: passes, draftedTokens: totDraft, acceptedDraftTokens: totAcc
        )
    }

    private func verifyBlock(tokens: [Int32]) throws -> [Int32] {
        let M = tokens.count
        let tokPtr = tokBuf.contents().assumingMemoryBound(to: Int32.self)
        for i in 0..<M { tokPtr[i] = tokens[i] }

        guard let cb = queue.makeCommandBuffer(),
              let enc = cb.makeComputeCommandEncoder() else {
            throw NanbeigeEngineError.bufferAllocationFailed("commandBuffer")
        }
        encodeTargetForward(enc, M: M, offset: tPos, argmaxRows: M)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()

        let outPtr = argmaxOutBuf.contents().assumingMemoryBound(to: Int32.self)
        var preds = [Int32](repeating: 0, count: M)
        for i in 0..<M { preds[i] = outPtr[i] }
        return preds
    }

    private func longestCommonPrefix(_ a: [Int32], _ b: [Int32]) -> Int {
        let limit = min(a.count, b.count)
        var i = 0
        while i < limit && a[i] == b[i] { i += 1 }
        return i
    }

    // MARK: - Low-Level Metal Compute Encoders

    private func encEmbed(_ enc: MTLComputeCommandEncoder, M: Int) {
        enc.setComputePipelineState(pEmbed)
        enc.setBuffer(tokBuf, offset: 0, index: 0)
        enc.setBuffer(target.buffer, offset: tEmbedQ, index: 1)
        enc.setBuffer(target.buffer, offset: tEmbedS, index: 2)
        enc.setBuffer(xBuf, offset: 0, index: 3)
        var dims = SIMD2<Int32>(Int32(M), Int32(D))
        enc.setBytes(&dims, length: 8, index: 4)
        enc.dispatchThreads(
            MTLSize(width: D, height: M, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encRmsNorm(
        _ enc: MTLComputeCommandEncoder,
        x: MTLBuffer, xOff: Int,
        wBuf: MTLBuffer, wOff: Int,
        y: MTLBuffer, yOff: Int,
        M: Int
    ) {
        enc.setComputePipelineState(pRmsNorm)
        enc.setBuffer(x, offset: xOff, index: 0)
        enc.setBuffer(wBuf, offset: wOff, index: 1)
        enc.setBuffer(y, offset: yOff, index: 2)
        var e = eps
        enc.setBytes(&e, length: 4, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: M, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encLinearT1(
        _ enc: MTLComputeCommandEncoder,
        pipe: MTLComputePipelineState,
        x: MTLBuffer, xOff: Int,
        wOff: Int, sOff: Int,
        y: MTLBuffer, yOff: Int,
        M: Int, N: Int, wn: Int
    ) {
        enc.setComputePipelineState(pipe)
        enc.setBuffer(x, offset: xOff, index: 0)
        enc.setBuffer(target.buffer, offset: wOff, index: 1)
        enc.setBuffer(target.buffer, offset: sOff, index: 2)
        enc.setBuffer(y, offset: yOff, index: 3)
        var dims = SIMD2<Int32>(Int32(M), Int32(N))
        enc.setBytes(&dims, length: 8, index: 4)
        let colsPerTG = wn * 32
        enc.dispatchThreadgroups(
            MTLSize(width: (N + colsPerTG - 1) / colsPerTG, height: (M + 15) / 16, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
        )
    }

    private func encPrefillLinear(
        _ enc: MTLComputeCommandEncoder,
        pipe: MTLComputePipelineState,
        x: MTLBuffer, xOff: Int,
        wOff: Int, sOff: Int,
        y: MTLBuffer, yOff: Int,
        M: Int, N: Int, bm: Int
    ) {
        enc.setComputePipelineState(pipe)
        enc.setBuffer(x, offset: xOff, index: 0)
        enc.setBuffer(target.buffer, offset: wOff, index: 1)
        enc.setBuffer(target.buffer, offset: sOff, index: 2)
        enc.setBuffer(y, offset: yOff, index: 3)
        var dims = SIMD2<Int32>(Int32(M), Int32(N))
        enc.setBytes(&dims, length: 8, index: 4)
        enc.dispatchThreadgroups(
            MTLSize(width: N / 64, height: (M + bm - 1) / bm, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
        )
    }

    private func encGU(
        _ enc: MTLComputeCommandEncoder,
        pipe: MTLComputePipelineState,
        gQ: Int, gS: Int, uQ: Int, uS: Int,
        M: Int, isPrefill: Bool
    ) {
        enc.setComputePipelineState(pipe)
        enc.setBuffer(normBuf, offset: 0, index: 0)
        enc.setBuffer(target.buffer, offset: gQ, index: 1)
        enc.setBuffer(target.buffer, offset: gS, index: 2)
        enc.setBuffer(target.buffer, offset: uQ, index: 3)
        enc.setBuffer(target.buffer, offset: uS, index: 4)
        enc.setBuffer(mlpBuf, offset: 0, index: 5)
        var dims = SIMD2<Int32>(Int32(M), Int32(I))
        enc.setBytes(&dims, length: 8, index: 6)
        if isPrefill {
            enc.dispatchThreadgroups(
                MTLSize(width: I / 64, height: (M + 31) / 32, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        } else {
            enc.dispatchThreadgroups(
                MTLSize(width: I / 64, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        }
    }

    private func encFlashNax(_ enc: MTLComputeCommandEncoder, kvOff: Int, M: Int, offset: Int) {
        let totalSeq = offset + M
        // Tuned for M5 Pro (16 GPU cores, 8 KV heads): keeps splitOBuf within
        // 128 total rows (M * nSplits <= 128) while maximizing occupancy on
        // both M=16 verify passes (sp=4 beats sp=8) and M=17..64 key-up prefills.
        let nSplits: Int
        if totalSeq < 128 || M > 64 {
            nSplits = 1
        } else if M <= 16 {
            nSplits = totalSeq < 2048 ? 4 : 8
        } else if M <= 32 {
            nSplits = totalSeq < 512 ? 2 : 4
        } else {
            nSplits = totalSeq < 512 ? 1 : 2
        }

        var fp = FlashNaxParams(
            M: Int32(M),
            offset: Int32(offset),
            maxSeq: Int32(maxSeq),
            causal: 1,
            nSplits: Int32(nSplits)
        )
        enc.setComputePipelineState(pGqa6FlashNax)
        enc.setBuffer(qkvBuf, offset: 0, index: 0)
        enc.setBuffer(tKCache, offset: kvOff, index: 1)
        enc.setBuffer(tVCache, offset: kvOff, index: 2)
        enc.setBuffer(attnOutBuf, offset: 0, index: 3)
        enc.setBuffer(splitOBuf, offset: 0, index: 4)
        enc.setBuffer(splitMBuf, offset: 0, index: 5)
        enc.setBuffer(splitLBuf, offset: 0, index: 6)
        enc.setBytes(&fp, length: MemoryLayout<FlashNaxParams>.stride, index: 7)
        enc.dispatchThreadgroups(
            MTLSize(width: 8, height: (M + 15) / 16, depth: nSplits),
            threadsPerThreadgroup: MTLSize(width: 192, height: 1, depth: 1)
        )

        if nSplits > 1 {
            enc.setComputePipelineState(pFlashSplitReduce)
            enc.setBuffer(splitOBuf, offset: 0, index: 0)
            enc.setBuffer(splitMBuf, offset: 0, index: 1)
            enc.setBuffer(splitLBuf, offset: 0, index: 2)
            enc.setBuffer(attnOutBuf, offset: 0, index: 3)
            var rdims = SIMD2<Int32>(Int32(M), Int32(nSplits))
            enc.setBytes(&rdims, length: 8, index: 4)
            enc.dispatchThreadgroups(
                MTLSize(width: 48, height: M, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }
    }

    private func encHeadArgmax(_ enc: MTLComputeCommandEncoder, xOff: Int, M: Int) {
        let nParts = (vocabFull + 63) / 64
        enc.setComputePipelineState(tHeadQ8 ? pHeadArgmaxQ8 : pHeadArgmaxQ4)
        enc.setBuffer(xBuf, offset: xOff, index: 0)
        enc.setBuffer(target.buffer, offset: tHeadQ, index: 1)
        enc.setBuffer(target.buffer, offset: tHeadS, index: 2)
        enc.setBuffer(partValBuf, offset: 0, index: 3)
        enc.setBuffer(partIdxBuf, offset: 0, index: 4)
        var dims = SIMD2<Int32>(Int32(M), Int32(vocabFull))
        enc.setBytes(&dims, length: 8, index: 5)
        enc.dispatchThreadgroups(
            MTLSize(width: nParts, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
        )

        enc.setComputePipelineState(pArgmaxFinal)
        enc.setBuffer(partValBuf, offset: 0, index: 0)
        enc.setBuffer(partIdxBuf, offset: 0, index: 1)
        enc.setBuffer(argmaxOutBuf, offset: 0, index: 2)
        var np = Int32(nParts)
        enc.setBytes(&np, length: 4, index: 3)
        enc.dispatchThreadgroups(
            MTLSize(width: M, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
        )
    }

    private func encodeTargetForward(_ enc: MTLComputeCommandEncoder, M: Int, offset: Int, argmaxRows: Int) {
        // `t1` (16-row tiles) beats `pf2x2` (64-row tiles) up to M=112 on M5 Pro
        // (saving 10-15 ms on typical 20-100 token key-up prefills); `pf2x2_gu`
        // uses 32-row tiles and handles all M > 16.
        let usePfLinear = (M > 112)
        let usePfGU = (M > 16)
        encEmbed(enc, M: M)

        var ap = AttnParams(M: Int32(M), offset: Int32(offset), maxSeq: Int32(maxSeq), causal: 1, ropeTheta: ropeTheta, eps: eps)

        var logIdx = 0
        for _ in 0..<numLoops {
            for phys in 0..<nPhysLayers {
                let lw = tLayers[phys]
                let kvOff = logIdx * kvLayerBytes

                encRmsNorm(enc, x: xBuf, xOff: 0, wBuf: target.buffer, wOff: lw.anorm, y: normBuf, yOff: 0, M: M)
                if usePfLinear {
                    encPrefillLinear(enc, pipe: lw.attnQ8 ? pPfQ8_3072 : pPfQ4_3072, x: normBuf, xOff: 0, wOff: lw.qkvQ, sOff: lw.qkvS, y: qkvBuf, yOff: 0, M: M, N: 8192, bm: 64)
                } else {
                    encLinearT1(enc, pipe: lw.attnQ8 ? pQ8_3072_t1 : pQ4_3072_t1, x: normBuf, xOff: 0, wOff: lw.qkvQ, sOff: lw.qkvS, y: qkvBuf, yOff: 0, M: M, N: 8192, wn: 2)
                }

                enc.setComputePipelineState(pTargetRopeKV)
                enc.setBuffer(qkvBuf, offset: 0, index: 0)
                enc.setBuffer(tKCache, offset: kvOff, index: 1)
                enc.setBuffer(tVCache, offset: kvOff, index: 2)
                enc.setBytes(&ap, length: MemoryLayout<AttnParams>.stride, index: 3)
                enc.dispatchThreadgroups(
                    MTLSize(width: 56, height: M, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
                )

                encFlashNax(enc, kvOff: kvOff, M: M, offset: offset)

                if usePfLinear {
                    encPrefillLinear(enc, pipe: lw.attnQ8 ? pPfQ8_6144_r : pPfQ4_6144_r, x: attnOutBuf, xOff: 0, wOff: lw.oQ, sOff: lw.oS, y: xBuf, yOff: 0, M: M, N: D, bm: 64)
                } else {
                    encLinearT1(enc, pipe: lw.attnQ8 ? pQ8_6144_r_t1 : pQ4_6144_r_t1, x: attnOutBuf, xOff: 0, wOff: lw.oQ, sOff: lw.oS, y: xBuf, yOff: 0, M: M, N: D, wn: 1)
                }

                encRmsNorm(enc, x: xBuf, xOff: 0, wBuf: target.buffer, wOff: lw.mnorm, y: normBuf, yOff: 0, M: M)
                encGU(enc, pipe: usePfGU ? pPfQ4_gu : pQ4_gu_t1, gQ: lw.gQ, gS: lw.gS, uQ: lw.uQ, uS: lw.uS, M: M, isPrefill: usePfGU)
                if usePfLinear {
                    encPrefillLinear(enc, pipe: pPfQ4_10752_r, x: mlpBuf, xOff: 0, wOff: lw.dQ, sOff: lw.dS, y: xBuf, yOff: 0, M: M, N: D, bm: 64)
                } else {
                    encLinearT1(enc, pipe: pQ4_10752_r_t1, x: mlpBuf, xOff: 0, wOff: lw.dQ, sOff: lw.dS, y: xBuf, yOff: 0, M: M, N: D, wn: 1)
                }

                logIdx += 1
            }
            encRmsNorm(enc, x: xBuf, xOff: 0, wBuf: target.buffer, wOff: tNormW, y: xBuf, yOff: 0, M: M)
        }

        if argmaxRows == 1 {
            encHeadArgmax(enc, xOff: (M - 1) * D * 2, M: 1)
        } else if argmaxRows > 1 {
            encHeadArgmax(enc, xOff: 0, M: argmaxRows)
        }
    }
}
