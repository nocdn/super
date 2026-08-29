//
//  EventStoreService.swift
//  Ecosystem MCP
//

import EventKit
import Foundation

/// One `EKEventStore` for the process. Apple's EventKit guidance is to reuse a
/// single store; objects and predicates from one store must not be used with another.
@MainActor
enum EventStoreService {
    static let store = EKEventStore()
}
