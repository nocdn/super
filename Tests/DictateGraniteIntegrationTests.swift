@preconcurrency import AVFoundation
import Foundation

enum SuperLog { static func info(_ message: String) {} }

/// No app preferences, Keychain, network, or microphone access. Optional real
/// model replay uses only explicitly supplied local runtime and audio paths.
@main
private enum DictateGraniteIntegrationTests {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("mock.py")
        try mock.write(to: script, atomically: true, encoding: .utf8)
        func worker(_ mode: String = "normal") -> DictateGraniteProcess {
            var config = DictateGraniteProcess.Configuration(
                python: URL(fileURLWithPath: "/usr/bin/python3"), script: script, model: directory, vendor: directory
            )
            config.arguments = [mode]
            config.startupTimeout = .seconds(2)
            config.finishTimeout = .seconds(2)
            return DictateGraniteProcess(configuration: config)
        }

        let process = worker()
        try await process.prepare()
        // Both tasks are alive together; the worker must never mix recordings.
        let first = DictateGraniteStream(worker: process)
        let second = DictateGraniteStream(worker: process)
        first.appendPCM(pcm(value: 1, count: 1_600))
        second.appendPCM(pcm(value: 2, count: 800))
        async let firstText = first.finish()
        async let secondText = second.finish()
        let pair = try await (firstText, secondText)
        precondition(pair.0 == "1600:1600.0" && pair.1 == "800:1600.0", "recordings mixed")

        let active = UUID()
        try await process.begin(id: active)
        let cancelled = (0..<20).map { _ in DictateGraniteStream(worker: process) }
        for stream in cancelled { stream.cancel() }
        await process.cancel(id: active)
        for stream in cancelled { await expectFailure { try await stream.finish() } }
        let survivor = DictateGraniteStream(worker: process)
        survivor.appendPCM(pcm(value: 3, count: 100))
        let survivorText = try await survivor.finish()
        precondition(survivorText == "100:300.0", "cancelled recording contaminated the next hold")
        await process.stop()

        let keywordWorker = worker("keywords")
        var words = ["Kumo/Kit", "Łódź", "two words", "a\"b"]
        let expectedWords = words
        let withKeywords = DictateGraniteStream(worker: keywordWorker, keywords: words)
        words.removeAll() // A hold owns a snapshot, even if settings change.
        precondition(withKeywords.keywords == expectedWords)
        let keywordText = try await withKeywords.finish()
        let receivedWords = try JSONDecoder().decode([String].self, from: Data(keywordText.utf8))
        precondition(receivedWords == expectedWords)
        let withoutKeywords = DictateGraniteStream(worker: keywordWorker)
        let emptyText = try await withoutKeywords.finish()
        precondition(emptyText == "[]", "a previous hold's dictionary leaked")
        await keywordWorker.stop()
        // Restarting the same actor must use fresh pipes and readiness state.
        let restarted = DictateGraniteStream(worker: process)
        restarted.appendPCM(pcm(value: 4, count: 200))
        let restartedText = try await restarted.finish()
        precondition(restartedText == "200:800.0")
        await process.stop()

        for mode in ["exit", "malformed", "no-begun", "no-ready", "no-final"] {
            let faulty = worker(mode)
            let stream = DictateGraniteStream(worker: faulty)
            stream.appendPCM(pcm(value: 1, count: 100))
            await expectFailure { try await stream.finish() }
            await faulty.stop()
        }
        let wav = DictateLocalChunkedTranscription.wav([-1, 0, 0.5])
        let parsed = try DictateGraniteStream.floatPCM(fromWAV: wav)
        precondition(parsed.count == 3 * 4)
        do {
            _ = try DictateGraniteStream.floatPCM(fromWAV: wav.dropLast())
            preconditionFailure("truncated WAV accepted")
        } catch DictateGraniteError.invalidAudio {}
        print("Granite integration tests passed (FIFO, cancellation, restart, failures, WAV)")

        var arguments = CommandLine.arguments
        var realKeywords: [String] = []
        if arguments.count > 2, arguments[1] == "--dictionary" {
            realKeywords = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[2])))
            arguments.removeSubrange(1...2)
        }
        if arguments.count > 1 {
            precondition(arguments.count >= 5, "usage: --real runtime-directory support-directory audio.wav [...]")
            precondition(arguments[1] == "--real")
            let resources = URL(fileURLWithPath: arguments[2])
            let support = URL(fileURLWithPath: arguments[3])
            let real = DictateGraniteProcess(configuration: .init(
                python: support.appendingPathComponent("venv/bin/python"),
                script: resources.appendingPathComponent("worker.py"),
                model: support.appendingPathComponent("model"),
                vendor: support.appendingPathComponent("vendor")
            ))
            try await real.prepare()
            for path in arguments.dropFirst(4) { try await replay(path, worker: real, keywords: realKeywords) }
            await real.stop()
        }
    }

    private static func pcm(value: Float, count: Int) -> Data {
        [Float](repeating: value, count: count).withUnsafeBufferPointer { Data(buffer: $0) }
    }
    private static func expectFailure(_ action: @Sendable () async throws -> String) async {
        do { _ = try await action(); preconditionFailure("expected failure") } catch {}
    }
    private final class Samples: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func append(_ samples: UnsafeBufferPointer<Float>) { lock.withLock { count += samples.count } }
    }
    private static func replay(_ path: String, worker: DictateGraniteProcess, keywords: [String]) async throws {
        let wav = try Data(contentsOf: URL(fileURLWithPath: path))
        let pcm = try DictateGraniteStream.floatPCM(fromWAV: wav)
        let samples = pcm.withUnsafeBytes { [Float]($0.bindMemory(to: Float.self)) }
        let stream = DictateGraniteStream(worker: worker, keywords: keywords)
        let delivered = Samples()
        let accumulator = DictateAudioAccumulator(
            sampleRate: 16_000, preparesIncrementally: true,
            targetSampleSink: { stream.append($0); delivered.append($0) },
            preparationChunkDuration: 0.1
        )
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let start = ContinuousClock.now
        var offset = 0
        while offset < samples.count {
            let count = min(1_600, samples.count - offset)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer {
                buffer.floatChannelData![0].update(from: $0.baseAddress!.advanced(by: offset), count: count)
            }
            _ = accumulator.append(from: buffer)
            offset += count
            try await ContinuousClock().sleep(until: start.advanced(by: .seconds(Double(offset) / 16_000)))
        }
        let release = ContinuousClock.now
        let prepared = try await accumulator.seal().prepare()
        let text = try await stream.finish()
        precondition(!text.isEmpty, "real model returned empty text")
        let preparedPCM = try DictateGraniteStream.floatPCM(fromWAV: prepared.data)
        precondition(delivered.value == samples.count, "live path lost the final PCM samples")
        precondition(preparedPCM.count <= pcm.count, "edge trimming grew the recording")
        // Compare the live draft path against a fresh whole-file pass. This is
        // a consistency check, not a claim about corpus transcription accuracy.
        let latency = release.duration(to: .now)
        let whole = DictateGraniteStream(worker: worker, keywords: keywords)
        whole.appendPCM(pcm)
        let wholeText = try await whole.finish()
        precondition(text == wholeText, "live and whole-file transcripts differ")
        print("Granite real replay passed: \(Double(samples.count) / 16_000)s, release=\(latency), exact live/batch text match on identical PCM")
    }

    private static let mock = #"""
import base64,json,struct,sys,time
mode=sys.argv[1]
def emit(**value): print(json.dumps(value),flush=True)
if mode=='no-ready': time.sleep(30)
emit(event='ready')
active=None;values=[];keywords=[]
for line in sys.stdin:
    r=json.loads(line);op=r['op']
    if op=='begin':
        if active is not None: emit(event='error',error='overlapping begin');continue
        active=r['id'];values=[];keywords=r.get('keywords',[])
        if mode!='no-begun': emit(event='begun',id=active)
    elif op=='append':
        raw=base64.b64decode(r['pcm']);values.extend(struct.unpack('<%df'%(len(raw)//4),raw))
    elif op=='finish':
        if mode=='exit': sys.exit(1)
        if mode=='malformed': print('invalid json',flush=True);continue
        if mode=='no-final': continue
        text=json.dumps(keywords,ensure_ascii=False) if mode=='keywords' else f'{len(values)}:{sum(values):.1f}'
        emit(event='final',id=active,text=text)
        active=None
    elif op=='abort': active=None;values=[]
"""#
}
