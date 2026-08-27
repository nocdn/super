//
//  FinderGIFConversionSettings.swift
//  snap
//

nonisolated enum FinderGIFConversionSettings {
    static let defaultFramesPerSecond = 50

    static func ffmpegArguments(
        sourcePath: String,
        destinationPath: String,
        framesPerSecond: Int = defaultFramesPerSecond
    ) -> [String] {
        [
            "-nostdin",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-i", sourcePath,
            "-filter_complex",
            "fps=\(max(1, framesPerSecond)),scale=654:-1:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128:stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle",
            "-loop", "0",
            destinationPath,
        ]
    }
}
