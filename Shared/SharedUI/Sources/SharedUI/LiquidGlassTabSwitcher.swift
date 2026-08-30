import AppKit

public final class LiquidGlassTabSwitcher: NSSegmentedControl {
    public init(
        labels: [String],
        selectedSegment: Int = 0,
        segmentWidth: CGFloat = 80,
        target: AnyObject? = nil,
        action: Selector? = nil
    ) {
        super.init(frame: .zero)

        segmentCount = labels.count
        trackingMode = .selectOne
        if #available(macOS 27.0, *) {
            role = .tabs
        }
        segmentStyle = .capsule
        controlSize = .extraLarge
        for (segment, label) in labels.enumerated() {
            setLabel(label, forSegment: segment)
            setWidth(segmentWidth, forSegment: segment)
        }
        self.selectedSegment = selectedSegment
        self.target = target
        self.action = action
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}
