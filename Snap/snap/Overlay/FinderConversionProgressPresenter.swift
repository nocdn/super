//
//  FinderConversionProgressPresenter.swift
//  snap
//

import AppKit
import SharedUI

/// "Converting 1/3" beside the cursor while Finder conversions run; the pill
/// itself is shared with Super (CursorProgressPillPresenter).
@MainActor
final class FinderConversionProgressPresenter {
    static let shared = FinderConversionProgressPresenter()

    private let pill = CursorProgressPillPresenter(
        configuration: {
            CursorFollowingPanelConfiguration(
                followResponse: MotionSpec.cursorAttachmentFollowResponse,
                fadeInDuration: MotionSpec.ocrFadeIn,
                fadeOutDuration: MotionSpec.ocrFadeOut,
                blurRadius: 0,
                followsDuringFadeOut: false
            )
        },
        configureWindow: { WindowConfiguration.apply(.passive, to: $0) }
    )

    private init() {}

    func show(total: Int) {
        pill.show(title: "Converting", count: 0, total: total, showsCountForSingleItem: true)
    }

    func update(completed: Int) {
        pill.update(count: completed)
    }

    func finish() async {
        await pill.finish()
    }
}
