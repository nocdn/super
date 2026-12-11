//
//  FinderConversionProgressPresenter.swift
//  snap
//

import AppKit
import SharedUI

/// "Converting file", or "Converting files 1 / 3", in the pill near the
/// bottom of the screen while Finder conversions run. It's the pill Super
/// shows for file transcriptions, its cancel circle included.
@MainActor
final class FinderConversionProgressPresenter {
    static let shared = FinderConversionProgressPresenter()

    private let pill = BottomPillMessagePresenter(stepsAside: true) { panel in
        WindowConfiguration.apply(.passive, to: panel)
    }

    private init() {}

    func show(index: Int, total: Int, onCancel: @escaping () -> Void) {
        pill.showProgress(.working("Converting", onFile: index, of: total), onCancel: onCancel)
    }

    /// Holds the last of them a moment, so a quick conversion can be read,
    /// then fades away.
    func finish(total: Int) async {
        let hold: CFTimeInterval = 0.35
        pill.show(.working("Converting", onFile: total - 1, of: total), holdFor: .seconds(hold))
        try? await Task.sleep(for: .seconds(hold + BottomPill.panelConfiguration.fadeOutDuration))
    }

    func cancel() {
        pill.fadeOut()
    }
}
