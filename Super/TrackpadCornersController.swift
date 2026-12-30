import CoreGraphics
import Foundation
import os

/// Double-tapping a corner of the built-in trackpad performs that corner's action.
final class TrackpadCornersController {
    var onDoubleTap: ((TrackpadCorner) -> Void)?
    var layout = TrackpadCornerLayout() {
        didSet { sensor?.setLayout(layout) }
    }

    private var sensor: TrackpadCornerSensor?

    func setEnabled(_ enabled: Bool) {
        SuperLog.info("TrackpadCornersController.setEnabled(\(enabled))")
        if enabled {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard sensor == nil else { return }
        let sensor = TrackpadCornerSensor(
            surface: MultitouchDeviceListener.shared.surfaceSize,
            layout: layout
        ) { [weak self] corner in
            DispatchQueue.main.async {
                self?.perform(corner)
            }
        }
        guard MultitouchDeviceListener.shared.addFrameReceiver(sensor) else {
            SuperLog.error("trackpad corners could not start; the trackpad listener is unavailable")
            return
        }
        self.sensor = sensor
        if sensor.clickFilter.start() {
            SuperLog.info("trackpad corners started")
        } else {
            SuperLog.error("trackpad corners started without a click filter; corner taps will also click")
        }
    }

    private func stop() {
        guard let sensor else { return }
        MultitouchDeviceListener.shared.removeFrameReceiver(sensor)
        sensor.clickFilter.stop()
        self.sensor = nil
        SuperLog.info("trackpad corners stopped")
    }

    private func perform(_ corner: TrackpadCorner) {
        guard sensor != nil else { return }
        // The trackpad keeps reporting touches at the lock screen.
        guard !ScreenLock.isLocked else {
            SuperLog.info("trackpad corner ignored because the screen is locked; corner=\(corner.rawValue)")
            return
        }
        onDoubleTap?(corner)
    }
}

/// Follows touches on the trackpad's own thread, so a busy main thread can't
/// distort the timing of taps or let a tap's click through.
private nonisolated final class TrackpadCornerSensor: TrackpadFrameReceiver, @unchecked Sendable {
    let clickFilter: TrackpadCornerClickFilter

    private struct State {
        var recognizer: TrackpadCornerDoubleTap
        var lastFrameTime: TimeInterval = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let onDoubleTap: @Sendable (TrackpadCorner) -> Void
    private let surroundings = TrackpadCornerDoubleTap.Surroundings(
        secondsSinceKeyPress: {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        },
        isButtonDown: {
            CGEventSource.buttonState(.combinedSessionState, button: .left)
        }
    )

    init(
        surface: CGSize,
        layout: TrackpadCornerLayout,
        onDoubleTap: @escaping @Sendable (TrackpadCorner) -> Void
    ) {
        let recognizer = TrackpadCornerDoubleTap(surface: surface, layout: layout)
        let state = OSAllocatedUnfairLock(uncheckedState: State(recognizer: recognizer))
        self.state = state
        self.onDoubleTap = onDoubleTap
        clickFilter = TrackpadCornerClickFilter {
            state.withLock { $0.recognizer.hasOtherActiveContact(at: $0.lastFrameTime) }
        }
    }

    func setLayout(_ layout: TrackpadCornerLayout) {
        state.withLock { $0.recognizer.layout = layout }
    }

    func receive(_ frame: TrackpadTouchFrame) {
        let events = state.withLockUnchecked { state in
            state.lastFrameTime = frame.timestamp
            return state.recognizer.process(frame.touches, at: frame.timestamp, surroundings: surroundings)
        }

        for event in events {
            switch event {
            case .landed:
                clickFilter.cornerTouchLanded()
            case .otherTouchLanded:
                clickFilter.otherTouchLanded()
            case .tapped:
                clickFilter.cornerTapLifted()
            case .doubleTapped(let corner):
                clickFilter.cornerTapLifted()
                onDoubleTap(corner)
            }
        }
    }

    func trackpadDidRestart() {
        state.withLock { $0.recognizer.reset() }
    }
}
