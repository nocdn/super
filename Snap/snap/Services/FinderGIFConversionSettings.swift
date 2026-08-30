//
//  FinderGIFConversionSettings.swift
//  snap
//

nonisolated enum FinderGIFConversionSettings {
    static let defaultFramesPerSecond = 50
    static let defaultWidth = 654
    static let defaultMaxColors = 128

    static func ffmpegArguments(
        sourcePath: String,
        destinationPath: String,
        framesPerSecond: Int = defaultFramesPerSecond,
        options: FinderConversionOptions? = nil
    ) -> [String] {
        let frameFilter = "fps=\(max(1, framesPerSecond))"
        // Default conversions keep the fixed downscale; custom conversions only
        // scale when the user picked an explicit resolution preset.
        let scaleFilter: String
        if let options {
            scaleFilter = options.scaleFilter ?? ""
        } else {
            scaleFilter = "scale=\(defaultWidth):-1:flags=lanczos"
        }
        let prePaletteFilters = scaleFilter.isEmpty
            ? frameFilter
            : "\(frameFilter),\(scaleFilter)"
        let maxColors = options?.gifMaxColors ?? defaultMaxColors

        return [
            "-nostdin",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-i", sourcePath,
            "-filter_complex",
            "\(prePaletteFilters),split[s0][s1];[s0]palettegen=max_colors=\(maxColors):stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle",
            "-loop", "0",
            destinationPath,
        ]
    }
}
