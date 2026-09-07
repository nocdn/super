//
//  CalendarError.swift
//  Ecosystem MCP
//

import Foundation

nonisolated enum CalendarError: Error, LocalizedError, Equatable {
    case accessDenied(String)
    case notFound(String)
    case invalidInput(String)
    case permissionRequired(String)
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .accessDenied(let message),
             .notFound(let message),
             .invalidInput(let message),
             .permissionRequired(let message),
             .operationFailed(let message):
            return message
        }
    }
}
