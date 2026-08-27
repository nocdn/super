struct QuickChatStreamPublicationBuffer<Value> {
    private(set) var value: Value
    private(set) var hasPendingPublication = false

    init(_ value: Value) {
        self.value = value
    }

    @discardableResult
    mutating func update<Result>(
        _ body: (inout Value) -> Result
    ) -> Result {
        let result = body(&value)
        hasPendingPublication = true
        return result
    }

    mutating func flush() -> Value? {
        guard hasPendingPublication else { return nil }
        hasPendingPublication = false
        return value
    }
}

struct QuickChatStreamPublicationSchedule {
    private(set) var generation = 0
    private(set) var isScheduled = false

    mutating func schedule() -> Int? {
        guard !isScheduled else { return nil }
        generation &+= 1
        isScheduled = true
        return generation
    }

    mutating func consume(generation: Int) -> Bool {
        guard isScheduled, generation == self.generation else { return false }
        isScheduled = false
        return true
    }

    mutating func cancel() {
        generation &+= 1
        isScheduled = false
    }
}
