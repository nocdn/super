import Accelerate
import Foundation

/// Log-spaced voice spectrum, matching Raycast's dictation HUD: a Hann
/// windowed FFT, magnitudes in dB, averaged into bands from 150 Hz to
/// 3.5 kHz, and mapped from -60...0 dB to 0...1.
nonisolated final class DictateSpectrumAnalyzer {
    private static let minimumFrequency: Float = 150
    private static let maximumFrequency: Float = 3_500
    private static let floorDecibels: Float = -60
    // Raycast analyzes 512 samples of 16 kHz audio against a reference
    // magnitude of 8. Scale both so any capture rate keeps that bin width
    // and loudness mapping.
    private static let referenceBinWidth = 16_000.0 / 512.0
    private static let referenceFFTSize: Float = 512
    private static let referenceMagnitude: Float = 8

    let sampleRate: Double
    let fftSize: Int

    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let window: [Float]
    private var windowed: [Float]
    private var real: [Float]
    private var imaginary: [Float]
    private var magnitudes: [Float]
    private var decibels: [Float]

    init?(sampleRate: Double) {
        guard sampleRate > 0 else { return nil }
        let targetSize = sampleRate / Self.referenceBinWidth
        var log2n = 9
        while log2n < 13, Double(1 << log2n) < targetSize {
            log2n += 1
        }
        guard let setup = vDSP_create_fftsetup(
            vDSP_Length(log2n),
            FFTRadix(kFFTRadix2)
        ) else { return nil }
        let size = 1 << log2n
        self.sampleRate = sampleRate
        self.fftSize = size
        self.log2n = vDSP_Length(log2n)
        self.setup = setup
        window = vDSP.window(
            ofType: Float.self,
            usingSequence: .hanningDenormalized,
            count: size,
            isHalfWindow: false
        )
        windowed = Array(repeating: 0, count: size)
        real = Array(repeating: 0, count: size / 2)
        imaginary = Array(repeating: 0, count: size / 2)
        magnitudes = Array(repeating: 0, count: size / 2)
        decibels = Array(repeating: 0, count: size / 2)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    /// `samples` must hold exactly `fftSize` mono samples, oldest first.
    func levels(from samples: [Float], barCount: Int) -> [Double] {
        guard samples.count == fftSize, barCount > 0 else {
            return Array(repeating: 0, count: max(0, barCount))
        }
        let halfSize = fftSize / 2
        vDSP.multiply(samples, window, result: &windowed)
        real.withUnsafeMutableBufferPointer { realPointer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryPointer in
                var split = DSPSplitComplex(
                    realp: realPointer.baseAddress!,
                    imagp: imaginaryPointer.baseAddress!
                )
                windowed.withUnsafeBufferPointer { windowedPointer in
                    windowedPointer.baseAddress!.withMemoryRebound(
                        to: DSPComplex.self,
                        capacity: halfSize
                    ) { complexPointer in
                        vDSP_ctoz(complexPointer, 2, &split, 1, vDSP_Length(halfSize))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                magnitudes.withUnsafeMutableBufferPointer { magnitudePointer in
                    vDSP_zvabs(
                        &split,
                        1,
                        magnitudePointer.baseAddress!,
                        1,
                        vDSP_Length(halfSize)
                    )
                }
            }
        }
        var reference = Self.referenceMagnitude * Float(fftSize) / Self.referenceFFTSize
        vDSP_vdbcon(magnitudes, 1, &reference, &decibels, 1, vDSP_Length(halfSize), 1)

        let binWidth = Float(sampleRate) / Float(fftSize)
        let maximumFrequency = min(Float(sampleRate) / 2, Self.maximumFrequency)
        let ratio = maximumFrequency / Self.minimumFrequency
        let lastBin = Float(halfSize - 1)
        return (0..<barCount).map { index in
            let lowFrequency = Self.minimumFrequency
                * powf(ratio, Float(index) / Float(barCount))
            let highFrequency = Self.minimumFrequency
                * powf(ratio, Float(index + 1) / Float(barCount))
            let lowBin = Int(lowFrequency / binWidth)
            let highBin = Int(min(highFrequency / binWidth, lastBin))
            guard highBin >= lowBin else { return 0 }
            var mean: Float = 0
            decibels.withUnsafeBufferPointer { pointer in
                vDSP_meanv(
                    pointer.baseAddress! + lowBin,
                    1,
                    &mean,
                    vDSP_Length(highBin - lowBin + 1)
                )
            }
            guard mean.isFinite else { return 0 }
            let level = (mean - Self.floorDecibels) / -Self.floorDecibels
            return Double(min(1, max(0, level)))
        }
    }
}

/// Port of Raycast's `AudioLevelWaveform` shaping: noise gate and gain,
/// a soft ramp on the leading bars, peak centering, a 3-tap blur, a
/// center-weighted envelope, and fast-attack/slow-release smoothing.
nonisolated enum DictateBottomWaveformShaper {
    struct Bar: Equatable {
        var height: Double
        var opacity: Double
    }

    struct State: Equatable {
        var bars: [Bar]
        var visualShift: Double
    }

    static let minimumHeight = 2.0
    /// Opacity of the outermost bars on each side, outermost first.
    static let edgeOpacities = [0.25, 0.5, 0.75]

    private static let noiseFloor = 0.22
    private static let gainStart = 0.32
    private static let targetPeak = 0.78
    private static let maximumGain = 3.0
    private static let heightGate = 0.3
    private static let heightExponent = 0.72
    private static let heightBoost = 1.05
    private static let leadingRampFraction = 0.18
    private static let leadingRampFloor = 0.65
    private static let maximumShiftFraction = 0.35
    private static let edgeEnvelope = 0.45
    private static let blurKernel = (0.2, 0.6, 0.2)
    private static let releaseFactor = 0.14
    private static let snapDifference = 0.5
    private static let shiftFactor = 0.5
    private static let shiftSnap = 0.05

    static func edgeOpacity(index: Int, count: Int) -> Double {
        let distance = min(index, count - 1 - index)
        return distance < edgeOpacities.count ? edgeOpacities[distance] : 1
    }

    static func shape(
        levels: [Double],
        barCount: Int,
        height: Double,
        shift: Double? = nil
    ) -> State {
        let ramped = normalized(resampled(levels, barCount: barCount))
            .enumerated()
            .map { leadingRamp($1, index: $0, count: barCount) }
        let targetShift = peakShift(ramped)
        let blurred = blur(shifted(ramped, by: shift ?? targetShift))
        let bars = blurred.enumerated().map { index, value in
            let enveloped = clamp(value * envelope(index: index, count: barCount))
            return Bar(
                height: max(minimumHeight, heightCurve(enveloped) * height),
                opacity: edgeOpacity(index: index, count: barCount)
            )
        }
        return State(bars: bars, visualShift: targetShift)
    }

    /// One 50 ms polling step, including Raycast's frame-to-frame easing.
    static func advance(
        _ previous: State?,
        levels: [Double],
        barCount: Int,
        height: Double
    ) -> State {
        let target = shape(levels: levels, barCount: barCount, height: height)
        guard let previous, previous.bars.count == target.bars.count else {
            return target
        }
        let shift = abs(target.visualShift - previous.visualShift) < shiftSnap
            ? target.visualShift
            : previous.visualShift + shiftFactor * (target.visualShift - previous.visualShift)
        let next = shape(levels: levels, barCount: barCount, height: height, shift: shift)
        return State(bars: smoothed(previous.bars, next.bars), visualShift: shift)
    }

    private static func smoothed(_ previous: [Bar], _ next: [Bar]) -> [Bar] {
        if next.allSatisfy({ $0.height <= 2 }), previous.allSatisfy({ $0.height <= 3 }) {
            return next
        }
        return zip(previous, next).map { old, new in
            guard new.height < old.height else { return new }
            let difference = new.height - old.height
            guard abs(difference) >= snapDifference else { return new }
            return Bar(height: old.height + releaseFactor * difference, opacity: new.opacity)
        }
    }

    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

    private static func gate(_ value: Double, threshold: Double) -> Double {
        clamp((value - threshold) / (1 - threshold))
    }

    private static func resampled(_ levels: [Double], barCount: Int) -> [Double] {
        var result = Array(repeating: 0.0, count: barCount)
        guard !levels.isEmpty else { return result }
        let ratio = Double(levels.count) / Double(barCount)
        for index in 0..<barCount {
            let start = Int((Double(index) * ratio).rounded(.down))
            let end = max(start + 1, Int((Double(index + 1) * ratio).rounded(.down)))
            var peak = 0.0
            for levelIndex in start..<min(end, levels.count) {
                peak = max(peak, levels[levelIndex])
            }
            result[index] = peak
        }
        return result
    }

    private static func normalized(_ values: [Double]) -> [Double] {
        let peak = values.max() ?? 0
        guard peak > noiseFloor else { return values.map { _ in 0 } }
        let gatedPeak = gate(peak, threshold: noiseFloor)
        let gainLimit = min(
            max(targetPeak / max(gatedPeak, .ulpOfOne), 1),
            maximumGain
        )
        let gain = 1 + clamp((peak - gainStart) / (1 - gainStart)) * (gainLimit - 1)
        return values.map { clamp(gate($0, threshold: noiseFloor) * gain) }
    }

    private static func leadingRamp(_ value: Double, index: Int, count: Int) -> Double {
        let rampCount = min(
            count,
            max(2, Int((Double(count) * leadingRampFraction).rounded(.up)))
        )
        guard index < rampCount else { return value }
        let progress = rampCount <= 1 ? 1 : Double(index) / Double(rampCount - 1)
        return value * (leadingRampFloor + (1 - leadingRampFloor) * progress)
    }

    private static func peakShift(_ values: [Double]) -> Double {
        let count = values.count
        guard count > 1 else { return 0 }
        let center = Double(count - 1) / 2
        var peakIndex = center
        var peakValue = -1.0
        for (index, value) in values.enumerated()
        where value > peakValue
            || (value == peakValue && abs(Double(index) - center) < abs(peakIndex - center)) {
            peakIndex = Double(index)
            peakValue = value
        }
        let limit = Double(count) * maximumShiftFraction
        return min(max(center - peakIndex, -limit), limit)
    }

    private static func shifted(_ values: [Double], by shift: Double) -> [Double] {
        values.indices.map { index in
            let position = Double(index) - shift
            guard position >= 0, position <= Double(values.count - 1) else { return 0 }
            let lower = Int(position.rounded(.down))
            let upper = Int(position.rounded(.up))
            guard lower != upper else { return values[lower] }
            let fraction = position - Double(lower)
            return values[lower] * (1 - fraction) + values[upper] * fraction
        }
    }

    private static func blur(_ values: [Double]) -> [Double] {
        values.indices.map { index in
            let previous = index > 0 ? values[index - 1] : 0
            let next = index + 1 < values.count ? values[index + 1] : 0
            return previous * blurKernel.0 + values[index] * blurKernel.1 + next * blurKernel.2
        }
    }

    private static func envelope(index: Int, count: Int) -> Double {
        guard count > 1 else { return 1 }
        let center = Double(count - 1) / 2
        let distance = abs(Double(index) - center) / center
        return edgeEnvelope + (1 - edgeEnvelope) * (1 - distance)
    }

    private static func heightCurve(_ value: Double) -> Double {
        guard value > heightGate else { return 0 }
        return clamp(pow((value - heightGate) / (1 - heightGate), heightExponent) * heightBoost)
    }
}
