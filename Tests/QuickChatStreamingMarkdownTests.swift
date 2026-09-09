import AppKit
import Observation
import SwiftUI
import Textual

@main
private enum QuickChatStreamingMarkdownTests {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        let source = Source()
        let parser = RecordingParser()
        let host = NSHostingView(rootView: LiveMarkdown(source: source, parser: parser))
        host.frame = NSRect(x: 0, y: 0, width: 560, height: 800)

        func render(_ markdown: String) -> AttributedString {
            source.markdown = markdown
            let deadline = Date().addingTimeInterval(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            } while parser.lastInput != markdown && Date() < deadline
            precondition(parser.lastInput == markdown, "live content must trigger a new Markdown parse")
            return parser.output
        }

        let partial = render("# Heading\n\n**Bo")
        precondition(String(partial.characters).contains("Bo"), "incomplete syntax must remain visible")

        let openFence = """
        # Heading

        **Bold** and `code`.

        - first
        - second

        [Link](https://example.com)

        ```swift
        let number = 1
        """
        let live = render(openFence)
        precondition(live.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        precondition(live.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
        precondition(live.runs.contains { $0.link == URL(string: "https://example.com") })
        precondition(live.runs.contains { run in
            run.presentationIntent?.components.contains {
                if case .codeBlock(languageHint: nil) = $0.kind { return true }
                return false
            } == true
        }, "an unfinished fenced block must already have code formatting")

        let closed = render(openFence + "\n```\n\nAfter the code.")
        precondition(String(closed.characters).contains("After the code."))
        precondition(!String(closed.characters).contains("```"))

        let final = try! QuickChatMarkdownParser(isStreaming: false)
            .attributedString(for: openFence + "\n```")
        precondition(final.runs.contains { run in
            run.presentationIntent?.components.contains {
                $0.kind == .codeBlock(languageHint: "swift")
            } == true
        }, "finished code must retain its language for syntax highlighting")
        let math = try! QuickChatMarkdownParser(isStreaming: true)
            .attributedString(for: "```Math\nx^2\n```")
        precondition(math.runs.contains { run in
            run.presentationIntent?.components.contains {
                $0.kind == .codeBlock(languageHint: "Math")
            } == true
        }, "math block semantics must not change while streaming")

        let replaced = render("**Corrected** answer")
        precondition(String(replaced.characters) == "Corrected answer", "replacement must not retain stale blocks")
        precondition(replaced.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        print("Quick Chat streaming Markdown tests passed")
    }
}

@MainActor @Observable
private final class Source {
    var markdown = ""
}

@MainActor
private final class RecordingParser: MarkupParser {
    var lastInput: String?
    var output = AttributedString()

    func attributedString(for input: String) throws -> AttributedString {
        output = try QuickChatMarkdownParser(isStreaming: true).attributedString(for: input)
        lastInput = input
        return output
    }
}

private struct LiveMarkdown: View {
    let source: Source
    let parser: RecordingParser

    var body: some View {
        StructuredText(source.markdown, parser: parser)
            .textual.structuredTextStyle(.gitHub)
    }
}
