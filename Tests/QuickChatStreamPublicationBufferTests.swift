@main
private enum QuickChatStreamPublicationBufferTests {
    static func main() {
        var buffer = QuickChatStreamPublicationBuffer("")

        buffer.update { $0 += "Hello" }
        buffer.update { $0 += ", " }
        let characterCount = buffer.update { value in
            value += "世界\n"
            return value.count
        }

        precondition(characterCount == 10, "updates should return their result")
        precondition(buffer.hasPendingPublication, "updates should request one publication")
        precondition(
            buffer.flush() == "Hello, 世界\n",
            "a publication should preserve every update in order"
        )
        precondition(
            buffer.flush() == nil,
            "multiple updates should coalesce into one publication"
        )

        buffer.update { $0 += "tail" }
        precondition(
            buffer.flush() == "Hello, 世界\ntail",
            "a terminal flush should include the pending tail"
        )
        precondition(!buffer.hasPendingPublication, "flush should clear pending state")

        buffer.update { $0 += " provisional tail" }
        buffer.update { $0 = "authoritative answer" }
        precondition(
            buffer.flush() == "authoritative answer",
            "final reconciliation must replace both published text and pending deltas"
        )

        var schedule = QuickChatStreamPublicationSchedule()
        let staleGeneration = schedule.schedule()
        precondition(staleGeneration != nil, "the first update should schedule a publication")
        precondition(schedule.schedule() == nil, "updates in one frame should share a publication")

        schedule.cancel()
        let currentGeneration = schedule.schedule()
        precondition(
            currentGeneration != nil && currentGeneration != staleGeneration,
            "a new stream should receive a new publication generation"
        )
        precondition(
            !schedule.consume(generation: staleGeneration!),
            "cancellation should invalidate a delayed publication"
        )
        precondition(
            schedule.isScheduled,
            "a stale callback should not clear the replacement publication"
        )
        precondition(
            schedule.consume(generation: currentGeneration!),
            "the current delayed publication should be accepted"
        )
        precondition(!schedule.isScheduled, "consuming should allow the next frame")

        print("Quick Chat stream publication buffer tests passed")
    }
}
