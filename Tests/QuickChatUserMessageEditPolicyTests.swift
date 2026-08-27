import CoreGraphics

@main
private enum QuickChatUserMessageEditPolicyTests {
    static func main() {
        precondition(
            QuickChatUserTurnReplyState.missing.shouldRetryUnchangedEdit(
                hasLaterMessages: false
            ),
            "a user turn with no reply should retry"
        )
        precondition(
            QuickChatUserTurnReplyState.assistant(
                isStreaming: false,
                isError: true,
                content: "Network error"
            ).shouldRetryUnchangedEdit(hasLaterMessages: false),
            "a failed reply should retry"
        )
        precondition(
            QuickChatUserTurnReplyState.assistant(
                isStreaming: false,
                isError: false,
                content: " \n\t"
            ).shouldRetryUnchangedEdit(hasLaterMessages: false),
            "a whitespace-only terminal reply should retry"
        )
        precondition(
            !QuickChatUserTurnReplyState.assistant(
                isStreaming: false,
                isError: true,
                content: "Network error"
            ).shouldRetryUnchangedEdit(hasLaterMessages: true),
            "a failed reply with later transcript items should not retry"
        )
        precondition(
            !QuickChatUserTurnReplyState.assistant(
                isStreaming: true,
                isError: true,
                content: "Network error"
            ).shouldRetryUnchangedEdit(hasLaterMessages: false),
            "an active reply should not retry even if an error flag is present"
        )
        precondition(
            !QuickChatUserTurnReplyState.assistant(
                isStreaming: false,
                isError: false,
                content: "Completed response"
            ).shouldRetryUnchangedEdit(hasLaterMessages: false),
            "a completed reply should preserve unchanged-submit discard behavior"
        )

        let capturedSize = CGSize(width: 280, height: 50)
        precondition(
            QuickChatUserMessageEditSizing.preservedSize(
                capturedSize: capturedSize,
                originalText: "A wrapped message",
                editedText: "A wrapped message"
            ) == capturedSize,
            "an unchanged editor should use the exact rendered bubble size"
        )
        precondition(
            QuickChatUserMessageEditSizing.preservedSize(
                capturedSize: capturedSize,
                originalText: "A wrapped message",
                editedText: "A changed wrapped message"
            ) == nil,
            "a changed editor should resume dynamic sizing"
        )

        print("Quick Chat user message edit policy tests passed")
    }
}
