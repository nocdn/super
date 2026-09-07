//
//  MCPJSON.swift
//  Ecosystem MCP
//

import Foundation

nonisolated enum MCPJSON {
    static func object(from data: Data) throws -> Any {
        try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    }

    static func dictionary(from data: Data) throws -> [String: Any] {
        guard let object = try object(from: data) as? [String: Any] else {
            throw CalendarError.invalidInput("Expected a JSON object.")
        }
        return object
    }

    static func data(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    static func prettyString<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let string = String(data: try encoder.encode(value), encoding: .utf8) else {
            throw CalendarError.operationFailed("Could not encode JSON.")
        }
        return string
    }

    static func object<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: try JSONEncoder().encode(value))
    }

    static func decode<T: Decodable>(_ type: T.Type, from arguments: [String: Any]) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: arguments)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    static func string(_ object: [String: Any], _ key: String) -> String? {
        if let value = object[key] as? String {
            return value
        }
        let camel = camelCase(key)
        if camel != key, let value = object[camel] as? String {
            return value
        }
        return nil
    }

    static func bool(_ object: [String: Any], _ key: String) -> Bool? {
        if let value = object[key] as? Bool {
            return value
        }
        let camel = camelCase(key)
        if camel != key, let value = object[camel] as? Bool {
            return value
        }
        return nil
    }

    static func int(_ object: [String: Any], _ key: String) -> Int? {
        if let value = object[key] as? Int {
            return value
        }
        if let value = object[key] as? Double {
            return Int(value)
        }
        let camel = camelCase(key)
        if camel != key {
            if let value = object[camel] as? Int {
                return value
            }
            if let value = object[camel] as? Double {
                return Int(value)
            }
        }
        return nil
    }

    static func stringArray(_ object: [String: Any], _ key: String) -> [String]? {
        object[key] as? [String] ?? object[camelCase(key)] as? [String]
    }

    static func intArray(_ object: [String: Any], _ key: String) -> [Int]? {
        if let values = object[key] as? [Int] {
            return values
        }
        if let values = object[key] as? [Double] {
            return values.map { Int($0) }
        }
        let camel = camelCase(key)
        if camel != key {
            if let values = object[camel] as? [Int] {
                return values
            }
            if let values = object[camel] as? [Double] {
                return values.map { Int($0) }
            }
        }
        return nil
    }

    static func dictionary(_ object: [String: Any], _ key: String) -> [String: Any]? {
        object[key] as? [String: Any] ?? object[camelCase(key)] as? [String: Any]
    }

    private static func camelCase(_ key: String) -> String {
        let parts = key.split(separator: "_")
        guard let first = parts.first else { return key }
        return first.lowercased() + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }
}

nonisolated struct JSONRPCEnvelope {
    var jsonrpc: String
    var id: Any?
    var method: String?
    var params: Any?
    var result: Any?
    var error: [String: Any]?

    init(dictionary: [String: Any]) {
        jsonrpc = dictionary["jsonrpc"] as? String ?? "2.0"
        id = dictionary["id"]
        method = dictionary["method"] as? String
        params = dictionary["params"]
        result = dictionary["result"]
        error = dictionary["error"] as? [String: Any]
    }

    var hasID: Bool {
        guard let id else { return false }
        return !(id is NSNull)
    }

    func response(result: Any) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "result": result,
        ]
    }

    func response(error code: Int, message: String, data: Any? = nil) -> [String: Any] {
        var errorObject: [String: Any] = [
            "code": code,
            "message": message,
        ]
        if let data {
            errorObject["data"] = data
        }
        return [
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": errorObject,
        ]
    }
}
