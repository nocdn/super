//
//  EscapeHotKeyPolicy.swift
//  snap
//

nonisolated enum EscapeHotKeyPolicy {
    static func shouldRegister(
        nativeSystemSelectorDepth: Int,
        nativeFileDragActive: Bool,
        nativeMenuActive: Bool,
        measurementNeedsEscape: Bool,
        previewNeedsEscape: Bool
    ) -> Bool {
        nativeSystemSelectorDepth == 0
            && !nativeFileDragActive
            && !nativeMenuActive
            && (measurementNeedsEscape || previewNeedsEscape)
    }
}
