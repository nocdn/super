import AppKit

@MainActor
enum MenuBarPopoverPresenter {
    static func show(_ popover: NSPopover, from button: NSStatusBarButton) {
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // NSPopover's native window is a nonactivating panel. Making that
        // window key reproduces clicking inside it, including its active
        // glass appearance, without bringing Super to the foreground.
        popover.contentViewController?.view.window?.makeKey()
    }
}
