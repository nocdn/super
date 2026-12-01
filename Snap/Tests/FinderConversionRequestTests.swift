import Foundation

@main
private enum FinderConversionRequestTests {
    static func main() {
        let first = URL(fileURLWithPath: "/tmp/one & two.mp4")
        let second = URL(fileURLWithPath: "/tmp/three # four.mov")
        var components = URLComponents(string: "snapsnap://convert")!
        components.queryItems = [
            URLQueryItem(name: "source", value: first.absoluteString),
            URLQueryItem(name: "source", value: second.absoluteString),
            URLQueryItem(name: "source", value: first.absoluteString),
            URLQueryItem(name: "format", value: "GIF"),
        ]

        let request = FinderConversionRequest.parse(components.url!)
        expect(request?.sourceURLs, equals: [first, second])
        expect(request?.targetFormat, equals: "gif")

        expect(
            parse(sourceValues: [], formatValues: ["gif"]),
            equals: nil
        )
        expect(
            parse(sourceValues: ["https://example.com/video.mp4"], formatValues: ["gif"]),
            equals: nil
        )
        expect(
            parse(sourceValues: [first.absoluteString], formatValues: ["gif", "mp4"]),
            equals: nil
        )
        expect(
            parse(sourceValues: [first.absoluteString], formatValues: ["custom"])?.targetFormat,
            equals: FinderConversionRequest.customFormatValue
        )

        expect(
            FinderConversionMenuCatalog.configuration(
                forPathExtensions: ["mp4", "mov"]
            ),
            equals: FinderConversionMenuCatalog.Configuration(
                primaryTargets: ["m4v", "gif", "webm"],
                audioTargets: FinderConversionMenuCatalog.audioTargets
            )
        )
        expect(
            FinderConversionMenuCatalog.configuration(
                forPathExtensions: ["MP4", "wav"]
            ),
            equals: FinderConversionMenuCatalog.Configuration(
                primaryTargets: ["mp3", "m4a", "aac", "flac", "aiff"],
                audioTargets: []
            )
        )
        expect(
            FinderConversionMenuCatalog.configuration(
                forPathExtensions: ["mp3", "m4a"]
            ),
            equals: FinderConversionMenuCatalog.Configuration(
                primaryTargets: ["wav", "aac", "flac", "aiff"],
                audioTargets: []
            )
        )
        expect(
            FinderConversionMenuCatalog.configuration(
                forPathExtensions: ["mp4", "txt"]
            ),
            equals: nil
        )
        for extensions in [["heic"], ["HEIC"], ["heic", "HEIF"]] {
            let configuration = FinderConversionMenuCatalog.configuration(
                forPathExtensions: extensions
            )
            expect(configuration?.allTargets, equals: ["jpg", "png", "avif", "webp", "jxl", "tiff"])
            expect(configuration?.directActionTitle, equals: "Convert to JPEG")
            expect(configuration?.directActionTarget, equals: "jpg")
            expect(configuration?.offersCustomConversion, equals: false)
            expect(configuration?.includesAudioExtraction, equals: false)
        }
        let mixedImages = FinderConversionMenuCatalog.configuration(forPathExtensions: ["PNG", "jpeg"])
        expect(mixedImages?.allTargets, equals: ["heic", "avif", "webp", "jxl", "tiff"])
        expect(mixedImages?.directActionTitle, equals: nil)
        for extensions in [[String](), ["heic", "mp4"], ["gif", "png"]] {
            expect(
                FinderConversionMenuCatalog.configuration(forPathExtensions: extensions),
                equals: nil
            )
        }
        let heicURL = URL(fileURLWithPath: "/tmp/photo & portrait.HEIC")
        let jpegRequest = parse(sourceValues: [heicURL.absoluteString], formatValues: ["JPG"])
        expect(jpegRequest?.sourceURLs, equals: [heicURL])
        expect(jpegRequest?.targetFormat, equals: "jpg")
        expect(FinderConversionMenuCatalog.conversionTargets.contains("jpg"), equals: true)
        expect(
            FinderGIFConversionSettings.ffmpegArguments(
                sourcePath: "/tmp/input.mp4",
                destinationPath: "/tmp/output.gif"
            ),
            equals: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-i", "/tmp/input.mp4",
                "-filter_complex",
                "fps=50,scale=654:-1:flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=128:stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle",
                "-loop", "0",
                "/tmp/output.gif",
            ]
        )

        expect(
            FinderGIFConversionSettings.ffmpegArguments(
                sourcePath: "/tmp/input.mp4",
                destinationPath: "/tmp/output.gif",
                framesPerSecond: 25,
                options: FinderConversionOptions(
                    quality: 100,
                    framesPerSecond: 25,
                    maxHeight: 720
                )
            ),
            equals: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-i", "/tmp/input.mp4",
                "-filter_complex",
                "fps=25,scale=-2:min(trunc(ih/2)*2\\,720):flags=lanczos,split[s0][s1];[s0]palettegen=max_colors=256:stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle",
                "-loop", "0",
                "/tmp/output.gif",
            ]
        )

        // Custom GIF at the original resolution keeps the source untouched.
        expect(
            FinderGIFConversionSettings.ffmpegArguments(
                sourcePath: "/tmp/input.mp4",
                destinationPath: "/tmp/output.gif",
                framesPerSecond: 30,
                options: FinderConversionOptions(
                    quality: 50,
                    framesPerSecond: 30,
                    maxHeight: nil
                )
            ),
            equals: [
                "-nostdin",
                "-hide_banner",
                "-loglevel", "error",
                "-y",
                "-i", "/tmp/input.mp4",
                "-filter_complex",
                "fps=30,split[s0][s1];[s0]palettegen=max_colors=128:stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=3:diff_mode=rectangle",
                "-loop", "0",
                "/tmp/output.gif",
            ]
        )

        let defaultOptions = FinderConversionOptions()
        expect(defaultOptions.quality, equals: 70)
        expect(defaultOptions.framesPerSecond, equals: 50)
        expect(defaultOptions.maxHeight, equals: nil as Int?)
        expect(defaultOptions.scaleFilter, equals: nil as String?)

        let maximumOptions = FinderConversionOptions(
            quality: 100,
            framesPerSecond: 50,
            maxHeight: 1080
        )
        expect(maximumOptions.videoBitrateKbps, equals: 20000)
        expect(maximumOptions.webmConstantRateFactor, equals: 10)
        expect(maximumOptions.mp3Quality, equals: 0)
        expect(maximumOptions.audioBitrateKbps, equals: 320)
        expect(maximumOptions.gifMaxColors, equals: 256)
        expect(
            maximumOptions.scaleFilter,
            equals: "scale=-2:min(trunc(ih/2)*2\\,1080):flags=lanczos"
        )

        let minimumOptions = FinderConversionOptions(
            quality: 0,
            framesPerSecond: 1,
            maxHeight: -20
        )
        expect(minimumOptions.quality, equals: 0)
        expect(minimumOptions.framesPerSecond, equals: 5)
        expect(minimumOptions.videoBitrateKbps, equals: 2000)
        expect(minimumOptions.webmConstantRateFactor, equals: 63)
        expect(minimumOptions.mp3Quality, equals: 9)
        expect(minimumOptions.audioBitrateKbps, equals: 96)
        expect(minimumOptions.gifMaxColors, equals: 4)

        // Quality 70 defaults; the midpoint matches the stock GIF palette.
        expect(defaultOptions.videoBitrateKbps, equals: 10800)
        expect(defaultOptions.webmConstantRateFactor, equals: 26)
        expect(defaultOptions.mp3Quality, equals: 3)
        expect(defaultOptions.audioBitrateKbps, equals: 256)
        expect(FinderConversionOptions(quality: 50).gifMaxColors, equals: 128)

        expect(
            FinderConversionResolution.allCases.map(\.displayName),
            equals: ["480p", "720p", "1080p", "2K", "4K", "Original"]
        )
        expect(
            FinderConversionResolution.allCases.map(\.maxHeight),
            equals: [480, 720, 1080, 1440, 2160, nil] as [Int?]
        )

        // Markup: photos, playable videos and sound, every item in the selection.
        var markup = URLComponents(string: "snapsnap://markup")!
        markup.queryItems = [first, second, first].map { URLQueryItem(name: "source", value: $0.absoluteString) }
        expect(FinderMarkupRequest.parse(markup.url!)?.sourceURLs, equals: [first, second])
        expect(FinderMarkupRequest.parse(components.url!), equals: nil)
        expect(FinderConversionMenuCatalog.supportsMarkup(pathExtensions: ["PNG", "mov"]), equals: true)
        expect(FinderConversionMenuCatalog.supportsMarkup(pathExtensions: ["png", "gif"]), equals: false)
        expect(FinderConversionMenuCatalog.supportsMarkup(pathExtensions: ["M4A", "wav", "mov"]), equals: true)
        expect(FinderConversionMenuCatalog.supportsMarkup(pathExtensions: ["ogg"]), equals: false)

        // AirDrop: any files or folders, every item in the selection.
        let folder = URL(fileURLWithPath: "/tmp/a folder", isDirectory: true)
        var airDrop = URLComponents(string: "snapsnap://airdrop")!
        airDrop.queryItems = [first, folder, first].map { URLQueryItem(name: "source", value: $0.absoluteString) }
        expect(FinderAirDropRequest.parse(airDrop.url!)?.sourceURLs, equals: [first, folder])
        expect(FinderAirDropRequest.parse(markup.url!), equals: nil)
        airDrop.queryItems = [URLQueryItem(name: "source", value: "https://example.com/a.txt")]
        expect(FinderAirDropRequest.parse(airDrop.url!), equals: nil)

        print("Finder conversion request tests passed")
    }

    private static func parse(
        sourceValues: [String],
        formatValues: [String]
    ) -> FinderConversionRequest? {
        var components = URLComponents(string: "snapsnap://convert")!
        components.queryItems = sourceValues.map {
            URLQueryItem(name: "source", value: $0)
        } + formatValues.map {
            URLQueryItem(name: "format", value: $0)
        }
        return FinderConversionRequest.parse(components.url!)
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
