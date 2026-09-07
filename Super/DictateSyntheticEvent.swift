import AppKit
import CoreGraphics

nonisolated enum DictateSyntheticEvent {
    static let marker: Int64 = 0x0053_5550_4552

    static func isMarked(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    static func isMarked(_ event: NSEvent) -> Bool {
        guard let event = event.cgEvent else { return false }
        return isMarked(event)
    }
}
