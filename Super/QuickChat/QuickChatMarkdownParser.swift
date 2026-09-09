import Foundation
import Textual

struct QuickChatMarkdownParser: MarkupParser {
    let isStreaming: Bool

    func attributedString(for input: String) throws -> AttributedString {
        var content = try AttributedStringMarkdownParser(baseURL: nil)
            .attributedString(for: input)
        guard isStreaming else { return content }

        // Textual 0.5's async highlighter can publish stale results after cancellation.
        // Keep code blocks intact, but defer token coloring until the reply is final.
        for (intent, range) in content.runs[\.presentationIntent] {
            guard var intent else { continue }
            var changed = false
            for index in intent.components.indices {
                if case .codeBlock(let language) = intent.components[index].kind,
                   language != nil, language?.lowercased() != "math" {
                    intent.components[index].kind = .codeBlock(languageHint: nil)
                    changed = true
                }
            }
            if changed {
                content[range].presentationIntent = intent
            }
        }
        return content
    }
}
