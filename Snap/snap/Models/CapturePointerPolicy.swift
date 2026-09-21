//
//  CapturePointerPolicy.swift
//  snap
//

import Foundation

nonisolated enum CapturePointerPolicy {
    static func showsSystemCursor(
        colorPickerIsVisible: Bool,
        includeCursor: Bool = true
    ) -> Bool {
        includeCursor && !colorPickerIsVisible
    }
}
