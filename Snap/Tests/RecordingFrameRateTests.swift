import CoreMedia
import Foundation

@main
private enum RecordingFrameRateTests {
    static func main() {
        expect(
            RecordingFrameRate.allCases.map(\.rawValue),
            equals: [15, 24, 30, 60, 120]
        )
        expect(RecordingFrameRate.defaultValue, equals: .fps60)
        expect(RecordingFrameRate.fps120.displayName, equals: "120 FPS")
        expect(RecordingFrameRate(rawValue: 120), equals: .fps120)
        expect(GIFFrameRatePolicy.framesPerSecond(for: 24), equals: 24)
        expect(GIFFrameRatePolicy.framesPerSecond(for: 60), equals: 50)
        expect(GIFFrameRatePolicy.framesPerSecond(for: 120), equals: 50)
        expect(GIFFrameRatePolicy.outputSize(for: CGSize(width: 2978, height: 2080)), equals: CGSize(width: 1489, height: 1040))
        expect(GIFFrameRatePolicy.outputSize(for: CGSize(width: 1200, height: 800)), equals: CGSize(width: 1200, height: 800))
        testSixtyFPSTimelineRejectsHalfFrameJitter()
        testTimelinePreservesDroppedFrameGaps()
        testOneHundredTwentyFPSTimelineAcceptsHalfFrames()
        print("Recording frame rate tests passed")
    }

    private static func testSixtyFPSTimelineRejectsHalfFrameJitter() {
        var timeline = RecordingFrameTimeline(framesPerSecond: 60)

        expect(time(timeline.presentationTime(for: time(0, 120))), equals: 0)
        expect(time(timeline.presentationTime(for: time(2, 120))), equals: 2)
        expect(time(timeline.presentationTime(for: time(4, 120))), equals: 4)
        expect(timeline.presentationTime(for: time(5, 120)), equals: nil)
    }

    private static func testTimelinePreservesDroppedFrameGaps() {
        var timeline = RecordingFrameTimeline(framesPerSecond: 60)

        _ = timeline.presentationTime(for: time(0, 120))
        _ = timeline.presentationTime(for: time(2, 120))
        expect(time(timeline.presentationTime(for: time(8, 120))), equals: 8)
    }

    private static func testOneHundredTwentyFPSTimelineAcceptsHalfFrames() {
        var timeline = RecordingFrameTimeline(framesPerSecond: 120)

        expect(time(timeline.presentationTime(for: time(0, 120))), equals: 0)
        expect(time(timeline.presentationTime(for: time(1, 120))), equals: 1)
        expect(time(timeline.presentationTime(for: time(2, 120))), equals: 2)
    }

    private static func time(_ value: Int64, _ timescale: CMTimeScale) -> CMTime {
        CMTime(value: value, timescale: timescale)
    }

    private static func time(_ value: CMTime?) -> Int64? {
        value.map { CMTimeConvertScale($0, timescale: 120, method: .default).value }
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        guard actual == expected else {
            fatalError("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }
}
