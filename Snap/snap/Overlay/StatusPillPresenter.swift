//
//  StatusPillPresenter.swift
//  snap
//

import AppKit
import SharedUI

/// Colour, copy and "No text found" messages in the dictation pill near
/// the bottom of the screen, shared with Super.
@MainActor
final class StatusPillPresenter {
    static let shared = StatusPillPresenter()

    private let presenter = BottomPillMessagePresenter { panel in
        WindowConfiguration.apply(.passive, to: panel)
    }

    private init() {}

    func dismiss() {
        presenter.dismiss()
    }

    /// Stays up until the next message. The hold is only a backstop, longer
    /// than the OCR helper is given to finish.
    func showPreparingOCRModel() {
        presenter.show("Preparing OCR model", holdFor: .seconds(300))
    }

    func show(text: String) {
        presenter.show(text, holdFor: AppSettings.shared.colorPillDuration.duration)
    }
}
