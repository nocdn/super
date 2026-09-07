//
//  MeasurementEditHistory.swift
//  snap
//

nonisolated struct MeasurementEditHistory<State: Equatable> {
    private(set) var undoStates: [State] = []
    private(set) var redoStates: [State] = []

    @discardableResult
    mutating func recordChange(from previous: State, to current: State) -> Bool {
        guard previous != current else { return false }
        undoStates.append(previous)
        if undoStates.count > 100 {
            undoStates.removeFirst(undoStates.count - 100)
        }
        redoStates.removeAll()
        return true
    }

    mutating func undo(current: State) -> State? {
        guard let previous = undoStates.popLast() else { return nil }
        redoStates.append(current)
        return previous
    }

    mutating func redo(current: State) -> State? {
        guard let next = redoStates.popLast() else { return nil }
        undoStates.append(current)
        return next
    }

    mutating func reset() {
        undoStates.removeAll()
        redoStates.removeAll()
    }
}
