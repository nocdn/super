import CoreGraphics
import Foundation

enum QuickChatUserTurnReplyState {
    case missing
    case streaming
    case completed
    case failed

    static func assistant(
        isStreaming: Bool,
        isError: Bool,
        content: String
    ) -> Self {
        if isStreaming {
            return .streaming
        }
        if isError || content.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty {
            return .failed
        }
        return .completed
    }

    func shouldRetryUnchangedEdit(hasLaterMessages: Bool) -> Bool {
        guard !hasLaterMessages else { return false }
        switch self {
        case .missing, .failed:
            return true
        case .streaming, .completed:
            return false
        }
    }
}

enum QuickChatUserMessageEditSizing {
    static func preservedSize(
        capturedSize: CGSize,
        originalText: String,
        editedText: String
    ) -> CGSize? {
        guard originalText == editedText,
              capturedSize.width > 0,
              capturedSize.height > 0 else {
            return nil
        }
        return capturedSize
    }
}
