@main
private enum QuickChatSearchActivationTests {
    static func main() {
        var state = QuickChatSearchActivationState()

        state.accept(.standard)
        precondition(
            !state.isEnabled,
            "a standard send must not enable search"
        )

        state.accept(.enableSearch)
        precondition(
            state.isEnabled,
            "a search send must enable search for the conversation"
        )

        state.accept(.standard)
        precondition(
            state.isEnabled,
            "later standard sends must retain conversation search"
        )

        let restored = QuickChatSearchActivationState(isEnabled: true)
        precondition(
            restored.isEnabled,
            "restored conversations must retain search activation"
        )

        state.reset()
        precondition(
            !state.isEnabled,
            "a new conversation must reset search activation"
        )

        var gesture = QuickChatCommandSearchGestureState()
        gesture.resetForPresentation(commandIsHeld: true)
        precondition(
            !gesture.isCommandHeldForSearch,
            "the Command chord opening Quick Chat must be ignored"
        )
        gesture.update(commandIsHeld: true)
        precondition(
            !gesture.isCommandHeldForSearch,
            "the opening Command must stay ignored while held"
        )
        gesture.update(commandIsHeld: false)
        gesture.update(commandIsHeld: true)
        precondition(
            gesture.isCommandHeldForSearch,
            "a fresh Command press after release must show search"
        )
        gesture.update(commandIsHeld: false)
        precondition(
            !gesture.isCommandHeldForSearch,
            "releasing the fresh Command press must hide search"
        )

        print("Quick Chat search activation tests passed")
    }
}
