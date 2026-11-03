import CoreGraphics

nonisolated struct SelectionActionBarLayout {
    let frame: CGRect
    let isAboveSelection: Bool

    init(size: CGSize, selection: CGRect, visibleFrame: CGRect) {
        let gap: CGFloat = 10
        let area = visibleFrame.insetBy(dx: 8, dy: 8)
        let below = selection.minY - gap - size.height
        isAboveSelection = below < area.minY
        let y = isAboveSelection ? selection.maxY + gap : below
        // If neither side has room, keep the controls on screen. The toolbar
        // stays in front of the selection's input window in this fallback.
        let x = selection.midX - size.width / 2
        frame = CGRect(
            x: min(max(x, area.minX), max(area.minX, area.maxX - size.width)).rounded(),
            y: min(max(y, area.minY), max(area.minY, area.maxY - size.height)).rounded(),
            width: size.width,
            height: size.height
        )
    }
}
