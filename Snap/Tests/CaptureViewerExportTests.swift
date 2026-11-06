import AVFoundation
import Foundation

@main
private enum CaptureViewerExportTests {
    static func main() async throws {
        let source = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        let outputFolder = URL(fileURLWithPath: CommandLine.arguments[2])
        let video = try await source.loadTracks(withMediaType: .video).first!
        let audio = try await source.loadTracks(withMediaType: .audio).first!
        let size = try await video.load(.naturalSize)
        let turn = try await video.load(.preferredTransform)
        let upright = CGRect(origin: .zero, size: size).applying(turn)
        let width = abs(upright.width)
        let height = abs(upright.height)
        let renderSize = CGSize(width: width, height: max(2, (height * 0.2 / 2).rounded() * 2))
        for (name, start, end, hasAudio) in [
            ("audio-kept", 0.0, 0.3, true),
            ("partial-audio", 0.4, 0.8, true),
            ("late-trim-crop", 26.3, 27.0, false),
        ] {
            let composition = AVMutableComposition()
            let range = CMTimeRange(start: time(start), end: time(end))
            var audioTracks: [AVMutableCompositionTrack] = []
            for sourceTrack in [video, audio] {
                let track = composition.addMutableTrack(withMediaType: sourceTrack.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)!
                let kept = range.intersection(try await sourceTrack.load(.timeRange))
                if !kept.isEmpty { try track.insertTimeRange(kept, of: sourceTrack, at: kept.start - range.start) }
                if sourceTrack.mediaType == .audio { audioTracks.append(track) }
                else { track.preferredTransform = turn }
            }
            let selected = CaptureViewerExportTracks.removeEmpty(from: composition, audioTracks: audioTracks, trackVolumes: [0.7])
            precondition(selected.tracks.count == (hasAudio ? 1 : 0))
            precondition(selected.volumes == (hasAudio ? [0.7] : []))
            let picture = composition.tracks.first { $0.mediaType == .video }!
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: picture)
            layer.setTransform(turn
                .concatenating(CGAffineTransform(translationX: 0, y: -height * 0.8))
                .concatenating(CGAffineTransform(scaleX: 1, y: renderSize.height / (height * 0.2))), at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
            instruction.layerInstructions = [layer]
            let frames = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
            frames.frameDuration = CMTime(value: 1, timescale: 60)
            frames.renderSize = renderSize
            frames.instructions = [instruction]
            let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality)!
            session.videoComposition = frames
            let output = outputFolder.appendingPathComponent(name).appendingPathExtension("mp4")
            try await session.export(to: output, as: .mp4)
            let result = AVURLAsset(url: output)
            let duration = try await result.load(.duration).seconds
            precondition(abs(duration - (end - start)) < 0.04)
            let resultVideo = try await result.loadTracks(withMediaType: .video).first!
            let resultSize = try await resultVideo.load(.naturalSize)
            precondition(resultSize == renderSize)
            print("Export passed:", name, "duration:", duration, "size:", renderSize)
        }
        // Dropping an earlier empty track must not apply its gain to the
        // next source or added sound track.
        let composition = AVMutableComposition()
        let empty = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        let audible = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
        try audible.insertTimeRange(CMTimeRange(start: .zero, duration: time(0.1)), of: audio, at: .zero)
        let selected = CaptureViewerExportTracks.removeEmpty(from: composition, audioTracks: [empty, audible], trackVolumes: [0.2, 0.8])
        precondition(selected.tracks.count == 1 && selected.tracks[0] === audible && selected.volumes == [0.8])
        print("Capture viewer export tests passed")
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 6000) }
}
