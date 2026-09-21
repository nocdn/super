import CoreGraphics
import Foundation

@main
private enum WindowFrameConvergenceTests {
    static func main() {
        smallChromiumWindowMovesBeforeItExpands()
        largeWindowShrinksToABridgeBeforeItMoves()
        roundedFramesConvergeWithinTolerance()
        targetFrameRequiresTwoConsecutiveObservations()
        pollingWaitsBeforeRewritingAndEventuallyExhausts()
        print("Window frame convergence tests passed")
    }

    private static func smallChromiumWindowMovesBeforeItExpands() {
        let target = CGRect(x: 934.5, y: -1_406.5, width: 1_709.5, height: 1_404.5)
        let observed = CGRect(x: -347, y: -1_218, width: 1_709, height: 1_218)

        let phases = WindowFrameFallbackPlan.phases(
            from: observed,
            to: target,
            tolerance: 1
        )

        expect(
            phases,
            equals: [
                WindowFrameFallbackPhase(
                    mutation: .position(target.origin),
                    verification: .position(target.origin)
                ),
                WindowFrameFallbackPhase(
                    mutation: .size(target.size),
                    verification: .frame(target)
                ),
            ]
        )
    }

    private static func largeWindowShrinksToABridgeBeforeItMoves() {
        let observed = CGRect(x: 40, y: 60, width: 2_200, height: 1_600)
        let target = CGRect(x: 1_100, y: 4, width: 900, height: 1_400)
        let bridgeSize = CGSize(width: 900, height: 1_400)

        let phases = WindowFrameFallbackPlan.phases(
            from: observed,
            to: target,
            tolerance: 1
        )

        expect(
            phases,
            equals: [
                WindowFrameFallbackPhase(
                    mutation: .size(bridgeSize),
                    verification: .size(bridgeSize)
                ),
                WindowFrameFallbackPhase(
                    mutation: .position(target.origin),
                    verification: .position(target.origin)
                ),
                WindowFrameFallbackPhase(
                    mutation: .size(target.size),
                    verification: .frame(target)
                ),
            ]
        )
    }

    private static func roundedFramesConvergeWithinTolerance() {
        let policy = makePolicy()
        let target = CGRect(x: 934.5, y: -1_406.5, width: 1_709.5, height: 1_404.5)
        let rounded = CGRect(x: 934, y: -1_406, width: 1_709, height: 1_404)
        let finalPhase = WindowFrameFallbackPhase(
            mutation: .size(target.size),
            verification: .frame(target)
        )

        expect(policy.framesMatch(rounded, target), equals: true)
        expect(
            policy.evaluate(
                observedFrame: rounded,
                phase: finalPhase,
                elapsed: 0.02,
                elapsedSinceWrite: 0.02
            ),
            equals: .converged
        )
    }

    private static func targetFrameRequiresTwoConsecutiveObservations() {
        let policy = makePolicy()
        let target = CGRect(x: 10, y: 20, width: 800, height: 600)

        expect(
            policy.evaluateTarget(
                observedFrame: target,
                targetFrame: target,
                afterPreviousMatch: false
            ),
            equals: .needsConfirmation
        )
        expect(
            policy.evaluateTarget(
                observedFrame: target,
                targetFrame: target,
                afterPreviousMatch: true
            ),
            equals: .stable
        )
        expect(
            policy.evaluateTarget(
                observedFrame: target.offsetBy(dx: 5, dy: 0),
                targetFrame: target,
                afterPreviousMatch: true
            ),
            equals: .mismatch
        )
    }

    private static func pollingWaitsBeforeRewritingAndEventuallyExhausts() {
        let policy = makePolicy()
        let target = CGRect(x: 10, y: 20, width: 800, height: 600)
        let phase = WindowFrameFallbackPhase(
            mutation: .position(target.origin),
            verification: .position(target.origin)
        )
        let wrongFrame = CGRect(x: 50, y: 60, width: 800, height: 600)

        expect(
            policy.evaluate(
                observedFrame: wrongFrame,
                phase: phase,
                elapsed: 0.012,
                elapsedSinceWrite: 0.012
            ),
            equals: .poll
        )
        expect(
            policy.evaluate(
                observedFrame: wrongFrame,
                phase: phase,
                elapsed: 0.1,
                elapsedSinceWrite: 0.1
            ),
            equals: .rewrite
        )
        expect(
            policy.evaluate(
                observedFrame: nil,
                phase: phase,
                elapsed: 1,
                elapsedSinceWrite: 0.1
            ),
            equals: .exhausted
        )
    }

    private static func makePolicy() -> WindowFrameConvergencePolicy {
        WindowFrameConvergencePolicy(
            tolerance: 1,
            pollInterval: 0.012,
            rewriteInterval: 0.1,
            maximumDuration: 1
        )
    }

    private static func expect<T: Equatable>(
        _ actual: T,
        equals expected: T,
        file: StaticString = #file,
        line: UInt = #line
    ) {
        precondition(actual == expected, "Expected \(expected), got \(actual)", file: file, line: line)
    }
}
