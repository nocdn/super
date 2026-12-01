import Foundation

/// Splits a 16-bit mono PCM WAV into shorter WAVs, cutting each piece at
/// the quietest moment near its end so words are not split. Used when a
/// provider rejects a whole recording as too long.
nonisolated enum DictateWAVPieces {
    /// How far back from a piece's maximum length to look for a pause.
    private static let searchSeconds: Double = 12
    private static let frameSeconds: Double = 0.03

    /// The pieces, or nil when the WAV is not 16-bit mono PCM or already
    /// fits in one piece.
    static func split(_ input: Data, maximumSeconds: Double) -> [Data]? {
        let wav = input.startIndex == 0 ? input : Data(input)
        guard let layout = parse(wav), maximumSeconds > searchSeconds * 1.5 else { return nil }
        let sampleRate = layout.sampleRate
        let totalSamples = layout.samples.count / 2
        let maximumSamples = Int(maximumSeconds * Double(sampleRate))
        guard totalSamples > maximumSamples else { return nil }

        let samples: [Int16] = wav[layout.samples].withUnsafeBytes { raw in
            (0 ..< raw.count / 2).map {
                Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))
            }
        }
        let frame = max(1, Int(frameSeconds * Double(sampleRate)))
        let search = Int(searchSeconds * Double(sampleRate))
        var pieces: [Data] = []
        var start = 0
        while start < totalSamples {
            var end = min(totalSamples, start + maximumSamples)
            if end < totalSamples {
                // Quietest frame in the last `searchSeconds` of the piece.
                var bestEnergy = Int64.max
                var bestCut = end
                var frameStart = max(start + 1, end - search)
                while frameStart + frame <= end {
                    var energy: Int64 = 0
                    for index in frameStart ..< frameStart + frame {
                        let value = Int64(samples[index])
                        energy += value * value
                    }
                    if energy < bestEnergy {
                        bestEnergy = energy
                        bestCut = frameStart + frame / 2
                    }
                    frameStart += frame
                }
                end = bestCut
            }
            pieces.append(makeWAV(samples[start ..< end], sampleRate: sampleRate))
            start = end
        }
        return pieces.count > 1 ? pieces : nil
    }

    /// Expects `data.startIndex == 0`.
    private static func parse(_ data: Data) -> (sampleRate: Int, samples: Range<Int>)? {
        guard data.count >= 44,
              data.prefix(4) == Data("RIFF".utf8),
              data.subdata(in: 8 ..< 12) == Data("WAVE".utf8) else { return nil }
        func u16(_ offset: Int) -> Int { Int(data[offset]) | Int(data[offset + 1]) << 8 }
        func u32(_ offset: Int) -> Int { u16(offset) | u16(offset + 2) << 16 }
        var offset = 12
        var sampleRate: Int?
        var samples: Range<Int>?
        while offset + 8 <= data.count {
            let length = u32(offset + 4)
            let start = offset + 8
            guard length <= data.count - start else { return nil }
            let name = data.subdata(in: offset ..< (offset + 4))
            if name == Data("fmt ".utf8) {
                guard length >= 16,
                      u16(start) == 1, // linear PCM
                      u16(start + 2) == 1, // mono
                      u16(start + 14) == 16 else { return nil }
                sampleRate = u32(start + 4)
            } else if name == Data("data".utf8) {
                samples = start ..< (start + length - length % 2)
            }
            offset = start + length + length % 2
        }
        guard let sampleRate, sampleRate > 0, let samples, !samples.isEmpty else { return nil }
        return (sampleRate, samples)
    }

    private static func makeWAV(_ samples: ArraySlice<Int16>, sampleRate: Int) -> Data {
        let dataBytes = samples.count * 2
        var data = Data(capacity: 44 + dataBytes)
        func append<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(dataBytes))
        samples.map(\.littleEndian).withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
