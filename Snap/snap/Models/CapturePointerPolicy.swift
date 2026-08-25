//
//  CapturePointerPolicy.swift
//  snap
//

import Foundation

nonisolated enum CapturePointerPolicy {
    static func showsSystemCursor(colorPickerIsVisible: Bool) -> Bool {
        !colorPickerIsVisible
    }
}
