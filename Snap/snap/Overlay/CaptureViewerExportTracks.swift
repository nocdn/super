import AVFoundation

nonisolated enum CaptureViewerExportTracks {
    /// A source track may have no samples inside the kept ranges. Keeping
    /// that empty track makes AVAssetExportSession fail with -11838 instead
    /// of exporting the remaining picture/sound. Preserve each surviving
    /// audio track's original volume when earlier tracks are removed.
    static func removeEmpty(
        from composition: AVMutableComposition,
        audioTracks: [AVMutableCompositionTrack],
        trackVolumes: [Double]
    ) -> (tracks: [AVMutableCompositionTrack], volumes: [Double]) {
        let empty = composition.tracks.filter { !$0.segments.contains(where: { !$0.isEmpty }) }
        let emptyIDs = Set(empty.map(\.trackID))
        let kept = audioTracks.enumerated().filter { !emptyIDs.contains($0.element.trackID) }
        empty.forEach(composition.removeTrack)
        return (
            kept.map(\.element),
            kept.map { trackVolumes.indices.contains($0.offset) ? trackVolumes[$0.offset] : 1 }
        )
    }
}
