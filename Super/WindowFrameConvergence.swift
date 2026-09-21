import CoreGraphics
import Foundation

struct WindowFrameConvergencePolicy {
    enum Evaluation: Equatable {
        case converged
        case poll
        case rewrite
        case exhausted
    }

    enum TargetEvaluation: Equatable {
        case mismatch
        case needsConfirmation
        case stable
    }

    let tolerance: CGFloat
    let pollInterval: TimeInterval
    let rewriteInterval: TimeInterval
    let maximumDuration: TimeInterval

    func evaluate(
        observedFrame: CGRect?,
        phase: WindowFrameFallbackPhase,
        elapsed: TimeInterval,
        elapsedSinceWrite: TimeInterval
    ) -> Evaluation {
        if let observedFrame, phase.isSatisfied(by: observedFrame, tolerance: tolerance) {
            return .converged
        }

        if elapsed >= maximumDuration {
            return .exhausted
        }

        return elapsedSinceWrite >= rewriteInterval ? .rewrite : .poll
    }

    func framesMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    func evaluateTarget(
        observedFrame: CGRect?,
        targetFrame: CGRect,
        afterPreviousMatch: Bool
    ) -> TargetEvaluation {
        guard let observedFrame, framesMatch(observedFrame, targetFrame) else {
            return .mismatch
        }

        return afterPreviousMatch ? .stable : .needsConfirmation
    }
}

enum WindowFrameMutation: Equatable {
    case size(CGSize)
    case position(CGPoint)
}

struct WindowFrameFallbackPhase: Equatable {
    enum Verification: Equatable {
        case size(CGSize)
        case position(CGPoint)
        case frame(CGRect)
    }

    let mutation: WindowFrameMutation
    let verification: Verification

    func isSatisfied(by observedFrame: CGRect, tolerance: CGFloat) -> Bool {
        switch verification {
        case let .size(expected):
            return abs(observedFrame.width - expected.width) <= tolerance
                && abs(observedFrame.height - expected.height) <= tolerance

        case let .position(expected):
            return abs(observedFrame.minX - expected.x) <= tolerance
                && abs(observedFrame.minY - expected.y) <= tolerance

        case let .frame(expected):
            return abs(observedFrame.minX - expected.minX) <= tolerance
                && abs(observedFrame.minY - expected.minY) <= tolerance
                && abs(observedFrame.width - expected.width) <= tolerance
                && abs(observedFrame.height - expected.height) <= tolerance
        }
    }
}

struct WindowFrameFallbackPlan {
    static func phases(
        from observedFrame: CGRect,
        to targetFrame: CGRect,
        tolerance: CGFloat
    ) -> [WindowFrameFallbackPhase] {
        var phases: [WindowFrameFallbackPhase] = []
        let bridgeSize = CGSize(
            width: min(observedFrame.width, targetFrame.width),
            height: min(observedFrame.height, targetFrame.height)
        )
        let needsBridge = observedFrame.width - targetFrame.width > tolerance
            || observedFrame.height - targetFrame.height > tolerance

        if needsBridge {
            phases.append(
                WindowFrameFallbackPhase(
                    mutation: .size(bridgeSize),
                    verification: .size(bridgeSize)
                )
            )
        }

        phases.append(
            WindowFrameFallbackPhase(
                mutation: .position(targetFrame.origin),
                verification: .position(targetFrame.origin)
            )
        )
        phases.append(
            WindowFrameFallbackPhase(
                mutation: .size(targetFrame.size),
                verification: .frame(targetFrame)
            )
        )

        return phases
    }
}
