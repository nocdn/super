import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import QuartzCore

// Standalone checks of Super Cleanup decoding: no app preferences, Keychain or
// cloud clients are linked. Reads only the model folder and, optionally, a
// JSON array of {"transcript", "app"} objects to time.
//
// usage: Checks [MODEL_DIRECTORY] [TRANSCRIPTS_JSON]
@main
private enum DictateSuperCleanupDecoderTests {
    struct Item: Decodable {
        let transcript: String
        let app: String?
    }

    static let samples = [
        Item(transcript: "Um, so can you, like, move the the settings button to the left edge? Actually, no, the right edge.", app: "Codex"),
        Item(transcript: "Okay, and also when I hover over the tab it should show the popover with the GitHub PRs and GitLab MRs, you know, like we did for the other one.", app: "T3 Code"),
        Item(transcript: "Yeah sounds good, see you at three.", app: "Messages"),
        Item(transcript: "And then in this sort of nice style that we've got going on with the uh you know with this kind of editor menu. Please make a timeline, like following the same kind of UI styles and things like that. instead of them being for the uh", app: "Codex"),
    ]

    static func main() async throws {
        let arguments = CommandLine.arguments
        let directory = arguments.count > 1
            ? URL(fileURLWithPath: arguments[1])
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("bartoszbak.org.Super/super-cleanup-qwen3.5-2b")
        let items = arguments.count > 2
            ? try JSONDecoder().decode([Item].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
            : samples

        let context = try await LLMModelFactory.shared.load(from: directory, using: DictateSuperCleanupTokenizerLoader())
        print("few-row kernel layers: \(DictateSuperCleanupKernels.install(in: context.model)); draft length \(DictateSuperCleanupModel.draftLength)")
        var stops = context.configuration.eosTokenIds
        if let eos = context.tokenizer.eosTokenId { stops.insert(eos) }
        if let end = context.tokenizer.convertTokenToId("<|im_end|>") { stops.insert(end) }
        let sections = DictateSuperCleanupModel.sections(in: directory)
        print("prompt sections: \(sections.map(\.rawValue).joined(separator: ", "))")
        let emptyCache = try context.model.newCache(parameters: nil)
        precondition(DictateSuperCleanupModel.canRewind(emptyCache), "Qwen3.5 caches must be rewindable")

        // Field text: the end of the field, from a word start, trimmed.
        precondition(DictateSuperCleanupModel.fieldContext("  \u{200B} \n") == nil)
        precondition(DictateSuperCleanupModel.fieldContext("Make the popover ") == "Make the popover")
        let longField = DictateSuperCleanupModel.fieldContext(String(repeating: "word ", count: 200) + "end")!
        precondition(longField.count <= DictateSuperCleanupModel.maximumFieldCharacters && longField.hasPrefix("word") && longField.hasSuffix("end"))

        // Screen text: short passes unchanged; long screens keep top header + newest bottom
        // scrollback + deduplicated technical Terms from the omitted middle, strictly <= 2,500 chars.
        precondition(DictateSuperCleanupModel.screenContext("   \n ") == nil)
        precondition(DictateSuperCleanupModel.screenContext("Short OCR") == "Short OCR")
        let smartScreen = DictateSuperCleanupModel.screenContext(
            "TopWindowHeader\n"
                + (0..<80).map { "middle log line \($0) mentioning docs.example.org and encFlashNax and OpenCode and NAX --reset" }.joined(separator: "\n")
                + "\nNewestBottomPromptLine"
        )!
        precondition(smartScreen.count <= DictateSuperCleanupModel.maximumScreenCharacters)
        precondition(smartScreen.contains("TopWindowHeader"))
        precondition(smartScreen.contains("NewestBottomPromptLine"))
        precondition(smartScreen.contains("docs.example.org"))
        precondition(smartScreen.contains("encFlashNax"))

        // Prompt layout: the v5 sections give exactly the v5 prompt, and the
        // v6 ones add the window title and recent dictations, one per line.
        let sample = DictateSuperCleanupModel.PromptContext(
            app: "Codex", windowTitle: "Fix tabs\nNightly", dictionary: ["Groq", "Vite"], screen: "Menu\nText",
            recent: ["First one.", "Second\none.", "Third."], field: "Make the "
        )
        precondition(DictateSuperCleanupModel.userPrompt(sample, sections: DictateSuperCleanupModel.v5Sections, transcript: "hi")
            == "App: Codex\nDictionary: Groq, Vite\nScreen:\nMenu\nText\n\nField:\nMake the\n\nTranscript:\nhi")
        precondition(DictateSuperCleanupModel.userPrompt(sample, sections: DictateSuperCleanupModel.Section.allCases, transcript: "hi")
            == "App: Codex\nWindow: Fix tabs Nightly\nDictionary: Groq, Vite\nScreen:\nMenu\nText\n\nRecent:\n- Second one.\n- Third.\n\nField:\nMake the\n\nTranscript:\nhi")
        precondition(DictateSuperCleanupModel.userPrompt(.init(), sections: DictateSuperCleanupModel.Section.allCases, transcript: "hi")
            == "App: Unknown\nWindow: (none)\nDictionary: \nScreen:\n(none)\n\nRecent:\n(none)\n\nField:\n(none)\n\nTranscript:\nhi")

        // Added numbers: digits the transcript never said, as digits or words.
        let added = DictateSuperCleanupNumbers.addedNumber
        precondition(added("So the secondary will also use GPT six luna.", "So the secondary will also use GPT-6.1-Luna.") == "1")
        precondition(added("Does mute spark do better on the long ones?", "Does Muse Spark 1.3 Contributor do better on the long ones?") == "1")
        precondition(added("update it to g. p. t. six lunar with a two hundred second timeout", "Update it to GPT-6 Luna with a 200-second timeout.") == nil)
        precondition(added("twenty twenty six, four oh four, ten eighty p and a hundred and five", "2026, 404, 1080p and 105") == nil)
        precondition(added("about two thousand five hundred, one and a half times, the twenty first", "About 2,500, 1.5 times, the 21st") == nil)
        precondition(added("compare deep seek v four point one flash", "Compare DeepSeek V4.1 Flash") == nil)
        precondition(added("Use Qwen 3.5 with the 2B one", "Use Qwen3.5 with the 2B one.") == nil)
        precondition(added("see you at three", "See you at 3:30.") == "30")

        // Loop detection: three repeats of a 6+ token run, not two.
        let run = Array(1...7)
        precondition(DictateSuperCleanupModel.endsInLoop(run + run + run))
        precondition(!DictateSuperCleanupModel.endsInLoop([0, 0, 0] + run + run))

        // Transcript drafts keep their place when the cleanup adds case and punctuation.
        var drafter = DictateSuperCleanupModel.TranscriptDrafter(transcript: "okay right you know how in this new panel uh when I press command T", tokenizer: context.tokenizer)
        let expected = Array(context.tokenizer.encode(text: " you know how in this new panel uh when I press command T", addSpecialTokens: false).prefix(DictateSuperCleanupModel.draftLength))
        precondition(drafter.propose(after: context.tokenizer.encode(text: "Okay, right,", addSpecialTokens: false)) == expected)

        /// A block finished while speaking: the transcript up to the word
        /// boundary nearest 60% of it, or nil for short dictations.
        func firstBlock(_ transcript: String) -> String? {
            let words = transcript.split(separator: " ", omittingEmptySubsequences: false)
            guard words.count >= 30 else { return nil }
            return words.prefix(words.count * 3 / 5).joined(separator: " ")
        }

        func clean(_ item: Item, speculative: Bool, staged: Bool = false, screen: String? = nil) throws -> (text: String, decoded: DictateSuperCleanupModel.Decoded, milliseconds: Double, afterRelease: Int) {
            let full = try DictateSuperCleanupModel.promptTokens(context.tokenizer, context: .init(app: item.app, screen: screen), sections: sections, transcript: item.transcript)
            // As in the app: the context is prefilled at key-down, and each
            // block finished while speaking extends it.
            let prompt = try DictateSuperCleanupModel.PrefilledPrompt(model: context.model, tokenizer: context.tokenizer, context: .init(app: item.app, screen: screen), sections: sections)
            if staged, let block = firstBlock(item.transcript) {
                let added = try prompt.extend(model: context.model, tokenizer: context.tokenizer, transcriptSoFar: block)
                precondition(added > 0, "a block must extend the prefill")
            }
            guard let length = prompt.rewind(toPrefixOf: full) else { preconditionFailure("the prefill must be a prefix of the prompt") }
            let drafter = DictateSuperCleanupModel.TranscriptDrafter(transcript: item.transcript, tokenizer: context.tokenizer)
            let source = drafter.source
            let input = Array(full[length...])
            let started = CACurrentMediaTime()
            let decoded = speculative
                ? DictateSuperCleanupModel.decodeSpeculative(model: context.model, input: input, cache: prompt.cache, drafter: drafter, stopTokens: stops, maxTokens: source.count * 3 / 2 + 32)
                : try DictateSuperCleanupModel.decodeGreedy(model: context.model, input: input, cache: prompt.cache, stopTokens: stops, maxTokens: source.count * 3 / 2 + 32)
            let milliseconds = (CACurrentMediaTime() - started) * 1000
            return (context.tokenizer.decode(tokenIds: decoded.tokens, skipSpecialTokens: true), decoded, milliseconds, input.count)
        }

        // Staged prefill: rewinding restores a stage exactly, and a final
        // transcript that differs from a block falls back to the context.
        if let long = items.first(where: { firstBlock($0.transcript) != nil }), let block = firstBlock(long.transcript) {
            let prompt = try DictateSuperCleanupModel.PrefilledPrompt(model: context.model, tokenizer: context.tokenizer, context: .init(app: long.app), sections: sections)
            let contextLength = prompt.tokens.count
            try prompt.extend(model: context.model, tokenizer: context.tokenizer, transcriptSoFar: block)
            let stagedLength = prompt.tokens.count
            let full = try DictateSuperCleanupModel.promptTokens(context.tokenizer, context: .init(app: long.app), sections: sections, transcript: long.transcript)
            precondition(prompt.rewind(toPrefixOf: full) == stagedLength)
            let drafter = DictateSuperCleanupModel.TranscriptDrafter(transcript: long.transcript, tokenizer: context.tokenizer)
            func run() -> [Int] {
                let mark = DictateSuperCleanupModel.CacheSnapshot(prompt.cache)
                defer { mark.restore(prompt.cache) }
                return DictateSuperCleanupModel.decodeSpeculative(model: context.model, input: Array(full[stagedLength...]), cache: prompt.cache,
                                                                  drafter: drafter, stopTokens: stops, maxTokens: drafter.source.count * 2).tokens
            }
            precondition(run() == run(), "a rewound cache must give the same output again")
            let diverged = try DictateSuperCleanupModel.promptTokens(context.tokenizer, context: .init(app: long.app), sections: sections, transcript: "Different words. " + long.transcript)
            precondition(prompt.rewind(toPrefixOf: diverged) == contextLength, "a diverging transcript must fall back to the context")
            precondition(prompt.tokens.count == contextLength)
        }

        for item in items.prefix(3) {
            _ = try clean(item, speculative: false)
            _ = try clean(item, speculative: true)
        }
        var greedyTimes: [Double] = [], speculativeTimes: [Double] = []
        var identical = 0, tokens = 0, passes = 0, drafted = 0, accepted = 0
        for item in items {
            let greedy = try clean(item, speculative: false)
            let speculative = try clean(item, speculative: true)
            precondition(speculative.decoded.stop != .tokenLimit || greedy.decoded.stop == .tokenLimit, "Speculation ran past the limit: \(item.transcript)")
            greedyTimes.append(greedy.milliseconds)
            speculativeTimes.append(speculative.milliseconds)
            identical += greedy.text == speculative.text ? 1 : 0
            if greedy.text != speculative.text {
                print("differs, greedy:      \(greedy.text)\ndiffers, speculative: \(speculative.text)\n")
            }
            tokens += speculative.decoded.tokens.count
            passes += speculative.decoded.passes
            drafted += speculative.decoded.draftedTokens
            accepted += speculative.decoded.acceptedDraftTokens
            if items.count <= 10 {
                print("greedy      \(Int(greedy.milliseconds)) ms: \(greedy.text)")
                print("speculative \(Int(speculative.milliseconds)) ms: \(speculative.text)\n")
            }
        }

        // Release cost with and without the finished block prefilled.
        var unstagedTimes: [Double] = [], stagedTimes: [Double] = [], unstagedTokens = 0, stagedTokens = 0, stagedSame = 0
        let long = items.filter { firstBlock($0.transcript) != nil }
        for item in long {
            let unstaged = try clean(item, speculative: true)
            let staged = try clean(item, speculative: true, staged: true)
            unstagedTimes.append(unstaged.milliseconds)
            stagedTimes.append(staged.milliseconds)
            unstagedTokens += unstaged.afterRelease
            stagedTokens += staged.afterRelease
            stagedSame += unstaged.text == staged.text ? 1 : 0
        }

        // An unprefilled long screen goes through the chunked first pass.
        let screen = (0..<120).map { "Line \($0) of window text with GitHub, Groq and Tailscale" }.joined(separator: "\n")
        let longPrompt = try clean(items[0], speculative: true, screen: screen)
        precondition(longPrompt.decoded.stop == .endOfText && !longPrompt.text.isEmpty)

        func median(_ values: [Double]) -> Int { Int(values.sorted()[values.count / 2]) }
        func p90(_ values: [Double]) -> Int { Int(values.sorted()[min(values.count - 1, values.count * 9 / 10)]) }
        print("items \(items.count); identical to greedy \(identical)")
        print("greedy      median \(median(greedyTimes)) ms; p90 \(p90(greedyTimes)) ms; total \(Int(greedyTimes.reduce(0, +))) ms")
        print("speculative median \(median(speculativeTimes)) ms; p90 \(p90(speculativeTimes)) ms; total \(Int(speculativeTimes.reduce(0, +))) ms")
        print(String(format: "tokens per pass %.2f; draft acceptance %.0f%%", Double(tokens) / Double(max(1, passes)), 100 * Double(accepted) / Double(max(1, drafted))))
        if !long.isEmpty {
            print("long items \(long.count): prompt tokens after release \(unstagedTokens / long.count) -> \(stagedTokens / long.count); identical \(stagedSame)")
            print("context prefilled only median \(median(unstagedTimes)) ms; p90 \(p90(unstagedTimes)) ms")
            print("finished block prefilled  median \(median(stagedTimes)) ms; p90 \(p90(stagedTimes)) ms")
        }
        precondition(identical * 10 >= items.count * 8, "Speculation should match greedy on most items")
        precondition(speculativeTimes.reduce(0, +) < greedyTimes.reduce(0, +), "Speculation should be faster")
    }
}
