enum QuickChatSubmitIntent: Equatable {
    case standard
    case enableSearch
}

struct QuickChatSearchActivationState: Equatable {
    private(set) var isEnabled: Bool

    init(isEnabled: Bool = false) {
        self.isEnabled = isEnabled
    }

    mutating func accept(_ intent: QuickChatSubmitIntent) {
        if intent == .enableSearch {
            isEnabled = true
        }
    }

    mutating func reset() {
        isEnabled = false
    }
}

struct QuickChatCommandSearchGestureState: Equatable {
    private(set) var isCommandHeldForSearch = false
    private var isWaitingForOpeningCommandRelease = false

    mutating func resetForPresentation(commandIsHeld: Bool) {
        isCommandHeldForSearch = false
        isWaitingForOpeningCommandRelease = commandIsHeld
    }

    mutating func update(commandIsHeld: Bool) {
        if isWaitingForOpeningCommandRelease {
            if !commandIsHeld {
                isWaitingForOpeningCommandRelease = false
            }
            isCommandHeldForSearch = false
            return
        }
        isCommandHeldForSearch = commandIsHeld
    }
}
