//
//  LLMOCRKeyStore.swift
//  snap
//
//  Snap-only Keychain storage for the OpenAI OCR API key.
//

import Foundation
import Security

protocol LLMOCRKeyStoring: AnyObject {
    func loadAPIKey() throws -> String
    func saveAPIKey(_ value: String) throws
}

final class LLMOCRKeyStore: LLMOCRKeyStoring {
    static let shared = LLMOCRKeyStore()

    private let service = "bartoszbak.org.snap.ocr"
    private let account = "openai"

    func loadAPIKey() throws -> String {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return ""
        }
        guard status == errSecSuccess else {
            throw StoreError(operation: "read", status: status)
        }
        guard let data = result as? Data,
              let apiKey = String(data: data, encoding: .utf8) else {
            throw StoreError(operation: "decode", status: errSecDecode)
        }
        return apiKey
    }

    func saveAPIKey(_ value: String) throws {
        let query = baseQuery
        guard !value.isEmpty else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw StoreError(operation: "delete", status: status)
            }
            return
        }

        let data = Data(value.utf8)
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(
            query as CFDictionary,
            values as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw StoreError(operation: "update", status: updateStatus)
        }

        var addQuery = query
        for (key, value) in values {
            addQuery[key] = value
        }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw StoreError(operation: "save", status: addStatus)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private struct StoreError: LocalizedError {
        let operation: String
        let status: OSStatus

        var errorDescription: String? {
            "Could not \(operation) the OCR API key in Keychain (\(status))."
        }
    }
}
