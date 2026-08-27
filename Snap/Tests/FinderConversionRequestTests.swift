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
