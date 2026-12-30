import CoreGraphics
import CoreText
import Foundation
import Metal
import Vision

extension Bundle {
    /// Swift Package Manager makes one for the real module.
    static let module = Bundle(path: ProcessInfo.processInfo.environment["SCREEN_TEXT_BUNDLE"]!)!
}

/// Tests the shared OCR: the GPU's real model, and everything around it. Runs
/// itself as the helper, with a recogniser that acts by picture width.
@main
@MainActor
private enum ScreenTextTests {
    private nonisolated enum Width {
        static let fails = 11
        static let dies = 12
        static let hangs = 13
        static let isSlow = 14
    }

    private nonisolated static let slowSeconds = 2.0

    static func main() async throws {
        if CommandLine.arguments == [CommandLine.arguments[0], TextRecognitionHelper.argument, "fast"] {
            _exit(3) // Gone before it has read the picture.
        }
        TextRecognitionHelper.runIfRequested { image, mode in
            switch image.width {
            case Width.fails: throw Failure.expected
            case Width.dies: kill(getpid(), SIGKILL)
            case Width.hangs: sleep(60)
            case Width.isSlow: Thread.sleep(forTimeInterval: slowSeconds)
            default: break
            }
            print("a framework's own output")
            fflush(stdout)
            return [line("\(image.width)×\(image.height)"), line(mode.rawValue), line("\(red(of: image))")]
        }

        // Independent of each other, so at the same time.
        async let transport: Void = pictureAndTextCrossThePipe()
        async let failures: Void = helperFailuresAreReported()
        async let timeout: Void = hungHelperTimesOut()
        async let cancellation: Void = cancelledReadLeavesTheHelperWorking()
        _ = try await (transport, failures, timeout, cancellation)

        try await gpuReadNeedsNothingElse()
        try await gpuFailureFallsBackToVision()
        try await fastModeIsVisions()
        try await lostModelFallsBackToTheHelper()
        try await slowReadSaysItIsPreparing()
        await unreadablePictureIsNotRetried()
        await cancelledReadSaysNothing()
        try await otherScriptsComeFromVision()

        iconsAreNotChinese()
        regionsAreFoundInTheMap()
        readingOrderFollowsColumnsAndTables()

        if MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) == true {
            try await realTextIsRead()
            try await unknownLettersAreNoticed()
        } else {
            print("No Metal 4 GPU: the real model wasn't tested")
        }
        print("Screen text tests passed")
    }

    // MARK: - The helper process

    private static func pictureAndTextCrossThePipe() async throws {
        let helper = TextRecognitionHelper()
        for (width, height) in [(3, 3), (280, 94), (3024, 1964)] {
            let lines = try await helper.lines(in: picture(width, height))
            expect(lines.map(\.text) == ["\(width)×\(height)", "accurate", "200"], "picture or reply changed: \(lines)")
        }
    }

    private static func helperFailuresAreReported() async throws {
        let helper = TextRecognitionHelper()
        let failed = await error { try await helper.lines(in: picture(Width.fails, 9)) }
        expect(failed == .failed("expected failure"), "a failure must carry its reason: \(String(describing: failed))")
        let died = await error { try await helper.lines(in: picture(Width.dies, 9)) }
        expect(died == .stopped(SIGKILL), "a killed helper must be an error: \(String(describing: died))")
        // Far more than a pipe holds, to a helper that has already gone.
        let gone = await error { try await helper.lines(in: picture(3024, 1964), mode: .fast) }
        expect(gone == .stopped(3), "a helper gone early must be an error: \(String(describing: gone))")
        let lines = try await helper.lines(in: picture(20, 9))
        expect(lines.first?.text == "20×9", "the helper must work again after failures")
    }

    private static func hungHelperTimesOut() async throws {
        let helper = TextRecognitionHelper(timeout: 1)
        let hung = await error { try await helper.lines(in: picture(Width.hangs, 9)) }
        expect(hung == .timedOut, "a hung helper must time out: \(String(describing: hung))")
    }

    private static func cancelledReadLeavesTheHelperWorking() async throws {
        let helper = TextRecognitionHelper()
        let clock = ContinuousClock()
        let start = clock.now
        let first = Task { try await helper.lines(in: picture(Width.isSlow, 9)) }
        try await Task.sleep(for: .seconds(0.5))
        // Queued behind the first and given up on, so it never starts.
        let second = Task { try await helper.lines(in: picture(Width.isSlow, 9)) }
        try await Task.sleep(for: .seconds(0.1))
        first.cancel()
        second.cancel()
        for task in [first, second] {
            let result = await task.result
            expect(throws: CancellationError.self, result, "a cancelled read must end as cancelled")
        }
        expect(clock.now - start < .seconds(slowSeconds - 0.4), "cancelling must not wait for the helper")
        _ = try await helper.lines(in: picture(20, 9))
        let elapsed = clock.now - start
        expect(elapsed >= .seconds(slowSeconds), "the next read must wait for the helper at work: \(elapsed)")
        expect(elapsed < .seconds(slowSeconds * 2), "an abandoned read must not run: \(elapsed)")
    }

    // MARK: - Falling back

    private static func gpuReadNeedsNothingElse() async throws {
        let calls = Calls()
        let lines = try await recognizer(calls, gpu: { page([part("on the GPU")]) }).lines(in: picture(20, 9)) { calls.preparing += 1 }
        expect(lines == ["on the GPU"] && calls.vision == 0 && calls.preparing == 0, "a clear read needs no other: \(lines)")
    }

    private static func gpuFailureFallsBackToVision() async throws {
        let calls = Calls()
        let lines = try await recognizer(calls).lines(in: picture(20, 9)) { calls.preparing += 1 }
        expect(lines == ["Vision accurate"] && calls.helper == 0 && calls.preparing == 0, "Vision must step in: \(lines)")
    }

    private static func fastModeIsVisions() async throws {
        let calls = Calls()
        let lines = try await recognizer(calls, gpu: { page([part("on the GPU")]) }).lines(in: picture(20, 9), mode: .fast)
        expect(lines == ["Vision fast"], "fast mode is Vision's: \(lines)")
    }

    private static func lostModelFallsBackToTheHelper() async throws {
        let calls = Calls()
        let recognizer = recognizer(calls, vision: { _ in throw Failure.expected })
        func read() async throws -> [String] {
            try await recognizer.lines(in: picture(20, 9)) { calls.preparing += 1 }
        }
        var lines = try await read()
        expect(lines == ["helper"] && calls.preparing == 1, "the first fallback says it is preparing, at once")
        lines = try await read()
        expect(lines == ["helper"] && calls.helper == 2, "later reads still get their text")
        expect(calls.preparing == 1, "with the model rebuilt there is nothing to prepare")

        calls.helperFails = true
        let failed = await Task { try await read() }.result
        expect(throws: Failure.self, failed, "a helper failure must reach the caller")
        calls.helperFails = false
        _ = try await read()
        expect(calls.preparing == 2, "after a helper failure the model may need preparing again")
    }

    private static func slowReadSaysItIsPreparing() async throws {
        let calls = Calls()
        let recognizer = recognizer(calls, slowReadDelay: .seconds(0.05), gpu: {
            try await Task.sleep(for: .seconds(0.6))
            return page([part("on the GPU")])
        })
        let lines = try await recognizer.lines(in: picture(20, 9)) { calls.preparing += 1 }
        expect(lines == ["on the GPU"] && calls.vision == 0, "a slow read is still the one that counts")
        expect(calls.preparing == 1, "a slow read must say so once")
    }

    private static func unreadablePictureIsNotRetried() async {
        let calls = Calls()
        let recognizer = recognizer(calls, vision: { _ in
            throw NSError(domain: VNErrorDomain, code: VNErrorCode.invalidImage.rawValue)
        })
        let result = await Task {
            try await recognizer.lines(in: picture(2, 2)) { calls.preparing += 1 }
        }.result
        expect(throws: NSError.self, result, "Vision's refusal must reach the caller")
        expect(calls.helper == 0 && calls.preparing == 0, "no process can read a picture that small")
    }

    private static func cancelledReadSaysNothing() async {
        let calls = Calls()
        // As Vision does, it carries on when cancelled, then fails.
        let recognizer = recognizer(calls, slowReadDelay: .seconds(0.2), vision: { _ in
            await Task.detached { try? await Task.sleep(for: .seconds(0.6)) }.value
            throw Failure.expected
        })
        let read = Task { try await recognizer.lines(in: picture(20, 9)) { calls.preparing += 1 } }
        try? await Task.sleep(for: .seconds(0.05))
        read.cancel()
        expect(throws: CancellationError.self, await read.result, "a cancelled read must end as cancelled")
        expect(calls.helper == 0 && calls.preparing == 0, "a cancelled read must not start or say anything")
    }

    private static func otherScriptsComeFromVision() async throws {
        // A Russian line under three English ones. They're all 10 tall.
        let english = part("The English text here", y: 0), unread = part(",", y: 60, isDoubtful: true)
        let mixed = page([english, part("Another English line", y: 20), part("The last of them", y: 40), unread]), calls = Calls()
        var lines = try await recognizer(calls, gpu: { mixed }, vision: { size in
            // Only the doubtful part and its margin are looked at again.
            expect(size == CGSize(width: 210, height: 30), "wrong area: \(size)")
            return [line("Текст по-русски", x: 0, y: 10)]
        }).lines(in: picture(300, 100))
        expect(lines == ["The English text here", "Another English line", "The last of them", "Текст по-русски"], "a line of Cyrillic: \(lines)")

        // Vision read the same letters differently: the GPU's are better.
        lines = try await recognizer(calls, gpu: { page([english, part("Learn m0re about it", y: 60, isDoubtful: true), part("And one more line", y: 80), part("And another line", y: 100)]) }, vision: { _ in
            [line("Leam more about it", x: 10, y: 10)]
        }).lines(in: picture(300, 100))
        expect(lines == ["The English text here", "Learn m0re about it", "And one more line", "And another line"], "Vision must only add other scripts: \(lines)")

        // Vision sees Cyrillic in Japanese now and then, even where the GPU was
        // sure. Only what was doubtful may change.
        let japanese = page([part("光学文字認識"), part("", y: 20, confidence: 0, isDoubtful: true)])
        lines = japanese.lines(correctedBy: [line("ЖУХF"), line("Привет", y: 20)]).map(\.text)
        expect(lines == ["光学文字認識", "Привет"], "Vision must only replace what was doubtful: \(lines)")

        // Vision stuck preparing its model holds up a clear page for a moment.
        let start = ContinuousClock.now
        lines = try await recognizer(calls, gpu: { mixed }, vision: { _ in
            await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
            return []
        }).lines(in: picture(300, 100)) { calls.preparing += 1 }
        expect(lines == ["The English text here", "Another English line", "The last of them"], "a stray comma isn't worth having: \(lines)")
        expect(ContinuousClock.now - start < .seconds(2) && calls.preparing == 0, "a small doubt must not take long")

        // But a page that's all Cyrillic is worth the wait, in Vision's order.
        let foreign = [line("второй", y: 20), line("первый", y: 0)]
        lines = try await recognizer(calls, slowReadDelay: .seconds(0.1), gpu: { page([unread, part("", confidence: 0, isDoubtful: true)]) }, vision: { size in
            expect(size == CGSize(width: 300, height: 100), "all of the picture must be read: \(size)")
            try await Task.sleep(for: .seconds(1.3))
            return foreign
        }).lines(in: picture(300, 100)) { calls.preparing += 1 }
        expect(lines == ["второй", "первый"] && calls.preparing == 1, "a page in another script: \(lines)")
    }

    private static func iconsAreNotChinese() {
        let menu = part("三", y: 0), name = part("Settings", y: 20)
        expect(page([menu, name]).lines.map(\.text) == ["Settings"], "a menu icon isn't text")
        expect(page([menu, part("第一章", y: 20)]).lines.count == 2, "but it is among other Chinese")
        expect(page([menu]).lines.count == 1, "and when it's all there is")
    }

    // MARK: - Layout

    private static func regionsAreFoundInTheMap() {
        let (width, height) = (200, 100)
        var map = [UInt8](repeating: 0, count: width * height)
        func fill(_ x: Range<Int>, _ y: Range<Int>, _ value: UInt8 = 250) { for row in y { for c in x { map[row * width + c] = value } } }
        fill(10 ..< 90, 10 ..< 20)
        fill(80 ..< 86, 5 ..< 10) // A superscript doesn't make the line taller.
        fill(110 ..< 190, 10 ..< 20)
        fill(10 ..< 60, 40 ..< 50, 80) // Too faint to be text.
        for i in 0 ..< 60 { fill(100 + i ..< 114 + i, 35 + i / 2 ..< 41 + i / 2) } // At an angle.
        let regions = map.withUnsafeBufferPointer { ScreenTextLayout.regions(in: $0.baseAddress!, width: width, height: height) }
            .sorted { ($0.bounds.minY, $0.bounds.minX) < ($1.bounds.minY, $1.bounds.minX) }
        expect(regions.count == 3, "wrong regions: \(regions)")
        // The map marks the middle of the letters, so regions are taller.
        expect(abs(regions[0].center.y - 15) < 0.1 && abs(regions[0].size.y - 27.8) < 0.1, "wrong line height: \(regions[0])")
        let angle = atan2(regions[2].along.y, regions[2].along.x) * 180 / .pi
        expect(abs(angle - 26.6) < 4, "wrong angle: \(angle)")
    }

    private static func readingOrderFollowsColumnsAndTables() {
        let sentence = "a sentence long enough to be prose"
        // A title over two columns, whose lines aren't level.
        let columns = [
            line("title", x: 0, y: 0, width: 700), line(sentence + " 3", x: 400, y: 46), line(sentence + " 1", x: 0, y: 40),
            line(sentence + " 4", x: 400, y: 66), line(sentence + " 2", x: 0, y: 60),
        ]
        var order = ScreenTextLayout.ordered(columns).map { $0.text.suffix(1) }
        expect(order == ["e", "1", "2", "3", "4"], "columns: \(order)")
        // Labels with their values: across.
        let table = (0 ..< 4).flatMap { [line("value \($0)", x: 300, y: CGFloat($0) * 20, width: 80), line("label \($0)", x: 0, y: CGFloat($0) * 20, width: 80)] }
        order = ScreenTextLayout.ordered(table).map { $0.text.prefix(5) }
        expect(order == Array(repeating: ["label", "value"], count: 4).flatMap(\.self), "table: \(order)")
        // Two halves of a line split at a wide space.
        let joined = ScreenTextLayout.joined([line("right", x: 212, y: 1), line("left", x: 0, y: 0)])
        expect(joined.map(\.text) == ["left right"], "halves: \(joined)")
    }

    // MARK: - The real model

    private static func realTextIsRead() async throws {
        let reader = ScreenTextReader()
        reader.prepare()
        for (text, size, isDark) in [
            ("The quick brown fox jumps over the lazy dog.", 26.0, false),
            ("func lines(in image: CGImage) async throws -> [String] {", 24, true),
            ("Zażółć gęślą jaźń, Świętokrzyska 12/4, 1 234,56 zł", 28, false),
            ("Größe über Äpfel, ça coûte 25 €, ¿qué pasó?", 30, true),
            ("Album · 2026 · 24 songs, col·lecció", 28, true),
            ("東京都の天気は晴れ、最高気温は25度です。", 32, false),
        ] {
            let page = try await reader.page(in: drawing([text], size: size, isDark: isDark), pixelsPerPoint: 2)
            expect(page.lines.map(\.text) == [text], "read \(page.lines.map(\.text)), not \(text)")
            expect(page.doubt == 0, "doubted \(text)")
        }
        // Several at once, from top to bottom, the widest not first.
        let lines = ["Settings", "Launch at login automatically after an update", "Show in menu bar", "Off"]
        let page = try await reader.page(in: drawing(lines, size: 26), pixelsPerPoint: 2)
        expect(page.lines.map(\.text) == lines, "read \(page.lines.map(\.text))")
        // On its side.
        let upright = drawing(["Turned on its side"], size: 28)
        let turned = context(upright.height, upright.width)
        turned.translateBy(x: CGFloat(upright.height), y: 0)
        turned.rotate(by: .pi / 2)
        turned.draw(upright, in: CGRect(x: 0, y: 0, width: upright.width, height: upright.height))
        let side = try await reader.page(in: turned.makeImage()!, pixelsPerPoint: 2)
        expect(side.lines.map(\.text) == ["Turned on its side"], "read \(side.lines.map(\.text))")
        // Nothing to read, and next to nothing.
        for (width, height) in [(1, 1), (3, 200), (64, 48), (900, 5)] {
            let empty = try await reader.page(in: picture(width, height), pixelsPerPoint: 2)
            expect(empty.lines.isEmpty, "read \(empty.lines) in an empty picture")
        }
    }

    private static func unknownLettersAreNoticed() async throws {
        let reader = ScreenTextReader()
        for text in ["Съешь ещё этих мягких французских булок", "다람쥐 헌 쳇바퀴에 타고파 한국어 문장", "Đường phố Hà Nội rất đẹp vào những buổi sáng mùa thu"] {
            let doubt = try await reader.page(in: drawing([text], size: 28), pixelsPerPoint: 2).doubt
            expect(doubt > 0.5, "must doubt \(text): \(doubt)")
        }
    }

    /// Black lines of text on white, or the reverse.
    private nonisolated static func drawing(_ lines: [String], size: CGFloat, isDark: Bool = false) -> CGImage {
        let font = CTFontCreateUIFontForLanguage(.system, size, nil)!, ink = isDark ? 0.9 : 0.1
        let set = lines.map { text in
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: ink, alpha: 1),
            ]))
        }
        let width = set.map { CTLineGetTypographicBounds($0, nil, nil, nil) }.max()!, step = size * 2
        let context = context(Int(width) + 40, Int(step) * lines.count + 20)
        context.setFillColor(CGColor(gray: 1 - ink, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        for (index, line) in set.enumerated() {
            context.textPosition = CGPoint(x: 20, y: CGFloat(context.height) - step * (CGFloat(index) + 0.7) - 10)
            CTLineDraw(line, context)
        }
        return context.makeImage()!
    }

    // MARK: - Support

    @MainActor
    private final class Calls {
        var vision = 0
        var helper = 0
        var preparing = 0
        var helperFails = false
    }

    /// The GPU fails and Vision and the helper work, unless told otherwise.
    /// `vision` is given the picture's size.
    private static func recognizer(
        _ calls: Calls,
        slowReadDelay: Duration = .seconds(30),
        gpu: @escaping @Sendable () async throws -> ScreenTextPage = { throw Failure.expected },
        vision: (@Sendable (CGSize) async throws -> [ScreenTextLine])? = nil
    ) -> TextRecognizer {
        TextRecognizer(readers: .init(
            prepare: {},
            gpu: { _, _ in try await gpu() },
            vision: { image, mode in
                await MainActor.run { calls.vision += 1 }
                return try await vision?(CGSize(width: image.width, height: image.height)) ?? [line("Vision \(mode.rawValue)")]
            },
            helper: { _, _ in
                let fails = await MainActor.run {
                    calls.helper += 1
                    return calls.helperFails
                }
                if fails { throw Failure.expected }
                return [line("helper")]
            }
        ), slowReadDelay: slowReadDelay)
    }

    private nonisolated static func line(_ text: String, x: CGFloat = 0, y: CGFloat = 0, width: CGFloat = 200) -> ScreenTextLine {
        ScreenTextLine(text: text, confidence: 1, bounds: CGRect(x: x, y: y, width: width, height: 10))
    }

    private nonisolated static func part(_ text: String, y: CGFloat = 0, confidence: Float = 1, isDoubtful: Bool = false) -> ScreenTextPage.Part {
        var line = line(text, y: y)
        line.confidence = confidence
        return .init(line: line, isDoubtful: isDoubtful)
    }

    private nonisolated static func page(_ parts: [ScreenTextPage.Part]) -> ScreenTextPage {
        ScreenTextPage(parts: parts, alphabet: Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789,.- "))
    }

    private nonisolated enum Failure: LocalizedError {
        case expected
        var errorDescription: String? { "expected failure" }
    }

    /// Red is 200 everywhere, so the far side can check its pixels.
    private nonisolated static func picture(_ width: Int, _ height: Int) -> CGImage {
        let context = context(width, height)
        context.setFillColor(CGColor(srgbRed: 200 / 255, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private nonisolated static func red(of image: CGImage) -> UInt8 {
        let context = context(1, 1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return context.data!.load(as: UInt8.self)
    }

    private nonisolated static func context(_ width: Int, _ height: Int) -> CGContext {
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
    }

    private static func error(
        _ body: () async throws -> [ScreenTextLine]
    ) async -> TextRecognitionHelper.HelperError? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error as? TextRecognitionHelper.HelperError
        }
    }

    private nonisolated static func expect<E: Error, Value>(throws type: E.Type, _ result: Result<Value, any Error>, _ message: String) {
        guard case let .failure(error) = result, error is E else { fatalError("\(message): \(result)") }
    }

    private nonisolated static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
