//
//  SnapLog.swift
//  snap
//
//  Unified runtime logging (Console.app / Xcode → subsystem bartoszbak.org.snap).
//  Call sites pass plain strings so they don't need to import OSLog.
//

import CoreGraphics
import Foundation
import OSLog

nonisolated enum SnapLog {
    static let subsystem = Bundle.main.bundleIdentifier ?? "bartoszbak.org.snap"

    private static let sessionLogger = Logger(subsystem: subsystem, category: "session")
    private static let captureLogger = Logger(subsystem: subsystem, category: "capture")
    private static let measureLogger = Logger(subsystem: subsystem, category: "measure")
    private static let overlayLogger = Logger(subsystem: subsystem, category: "overlay")
    private static let hotkeyLogger = Logger(subsystem: subsystem, category: "hotkey")

    // MARK: - Categories

    enum Category {
        case session, capture, measure, overlay, hotkey

        fileprivate var logger: Logger {
            switch self {
            case .session: return sessionLogger
            case .capture: return captureLogger
            case .measure: return measureLogger
            case .overlay: return overlayLogger
            case .hotkey: return hotkeyLogger
            }
        }
    }

    static func debug(_ category: Category, _ message: String) {
        category.logger.debug("\(message, privacy: .public)")
    }

    static func info(_ category: Category, _ message: String) {
        category.logger.info("\(message, privacy: .public)")
    }

    static func notice(_ category: Category, _ message: String) {
        category.logger.notice("\(message, privacy: .public)")
    }

    static func warning(_ category: Category, _ message: String) {
        category.logger.warning("\(message, privacy: .public)")
    }

    static func error(_ category: Category, _ message: String) {
        category.logger.error("\(message, privacy: .public)")
    }

    // MARK: - Formatting helpers

    static func p(_ point: CGPoint) -> String {
        String(format: "(%.1f, %.1f)", point.x, point.y)
    }

    static func r(_ rect: CGRect) -> String {
        String(format: "(%.1f, %.1f) %.1f×%.1f", rect.origin.x, rect.origin.y, rect.width, rect.height)
    }

    static func ms(_ interval: TimeInterval) -> String {
        String(format: "%.1fms", interval * 1_000)
    }

    static func bounds(_ b: MeasurementBounds?) -> String {
        guard let b else { return "nil" }
        return "\(b.pixelWidth)x\(b.pixelHeight) @ \(r(b.rect))"
    }
}
