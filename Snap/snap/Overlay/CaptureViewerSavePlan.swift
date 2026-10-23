//
//  CaptureViewerSavePlan.swift
//  snap
//
//  How the viewer saves a video or sound file, decided before it starts:
//  which way it's written, for the extension it's saved under. A video is
//  exported once into the extension's container, copying its frames and
//  sound unless they changed; a GIF is made from an MPEG-4 export. Sound is copied where nothing needs encoding
//  afresh and the format takes a copy; otherwise uncompressed formats are
//  rendered at the source's own sample rate and depth, MPEG-4 sound is
//  encoded as AAC, and FLAC, MP3 and ADTS AAC are rendered uncompressed,
//  then converted. Tracks laid in from other files are always mixed into
//  one, which nothing copies. A format Snap can't write (.mp3 without FFmpeg, say)
//  has no plan: the save never quietly comes out as something else.
//

import Foundation

nonisolated enum CaptureViewerSavePlan: Equatable, Sendable {
    case video(VideoContainer)
    case audio(AudioRoute)

    enum VideoContainer: Equatable, Sendable {
        case mp4, mov, m4v, gif
    }

    /// Formats sound is rendered into uncompressed, or copied into.
    enum AudioContainer: Equatable, Sendable {
        case wav, aiff, aifc, caf, mov
    }

    enum AudioRoute: Equatable, Sendable {
        /// Copied as it is; nothing else will do.
        case copy(AudioContainer)
        /// Rendered uncompressed (after trying a copy, when `triesCopy`).
        case pcm(AudioContainer, triesCopy: Bool)
        /// Encoded as AAC in an MPEG-4 file (after trying a copy).
        case aac(triesCopy: Bool)
        /// Rendered as WAV, then converted to this extension's format.
        case converted(String)
    }

    /// How a save writes a video (or, with `isAudio`, sound) under
    /// `targetExtension`, re-encoding the sound when `reencodesSound`
    /// (speeds or volumes changed) or `mixesTracks` (tracks were laid in);
    /// `nil` if Snap can't write that.
    static func make(
        isAudio: Bool,
        sourceExtension: String,
        targetExtension: String,
        reencodesSound: Bool,
        mixesTracks: Bool = false,
        hasFFmpeg: Bool
    ) -> CaptureViewerSavePlan? {
        let target = targetExtension.lowercased()
        guard isAudio else {
            switch target {
            case "mov", "qt": return .video(.mov)
            case "m4v": return .video(.m4v)
            case "gif": return .video(.gif)
            default: return .video(.mp4)
            }
        }
        let copies = !reencodesSound && !mixesTracks
        switch target {
        case "wav", "wave": return .audio(.pcm(.wav, triesCopy: copies))
        case "aif", "aiff": return .audio(.pcm(.aiff, triesCopy: copies))
        case "aifc": return .audio(.pcm(.aifc, triesCopy: copies))
        case "caf": return .audio(.pcm(.caf, triesCopy: copies))
        case "m4a", "m4b", "m4r", "mp4": return .audio(.aac(triesCopy: copies))
        case "flac", "aac": return .audio(.converted(target))
        case "mp3": return hasFFmpeg ? .audio(.converted(target)) : nil
        case "mov", "qt":
            // Only a trim of its own sound copies into a movie file.
            return copies && !PreviewSaveRequest.changesFormat(from: sourceExtension, to: target) ? .audio(.copy(.mov)) : nil
        default: return nil
        }
    }

    /// The extension a save comes out under: the one asked for, or `nil`
    /// when it can't be written (so Save holds back rather than change it).
    static func savedExtension(
        isAudio: Bool,
        sourceExtension: String,
        requestedExtension: String?,
        reencodesSound: Bool,
        mixesTracks: Bool = false,
        hasFFmpeg: Bool
    ) -> String? {
        let target = requestedExtension ?? sourceExtension
        return make(
            isAudio: isAudio,
            sourceExtension: sourceExtension,
            targetExtension: target,
            reencodesSound: reencodesSound,
            mixesTracks: mixesTracks,
            hasFFmpeg: hasFFmpeg
        ) == nil ? nil : target
    }
}
