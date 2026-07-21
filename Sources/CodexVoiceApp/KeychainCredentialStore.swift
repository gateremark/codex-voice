import Foundation
import Security

protocol APIKeyStoring: Sendable {
    func loadOpenAIAPIKey() throws -> String?
    func saveOpenAIAPIKey(_ value: String) throws
    func deleteOpenAIAPIKey() throws
}

struct KeychainCredentialStore: APIKeyStoring, Sendable {
    private let service = "dev.markgatere.codexvoice.credentials"
    private let account = "openai-api-key"

    func loadOpenAIAPIKey() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainCredentialError.operationFailed(status)
        }
        guard let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty
        else {
            throw KeychainCredentialError.invalidStoredValue
        }
        return value
    }

    func saveOpenAIAPIKey(_ value: String) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let data = value.data(using: .utf8) else {
            throw KeychainCredentialError.emptyValue
        }

        let updateStatus = SecItemUpdate(
            baseQuery as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainCredentialError.operationFailed(updateStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainCredentialError.operationFailed(addStatus)
        }
    }

    func deleteOpenAIAPIKey() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainCredentialError.operationFailed(status)
        }
    }

    private var baseQuery: [String: Any] {
        // This local prototype is ad-hoc signed and therefore intentionally
        // uses the encrypted login Keychain. Move to the Data Protection
        // Keychain after stable Apple Development/Developer ID signing adds a
        // durable application identifier and access group.
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }
}

enum KeychainCredentialError: LocalizedError, Equatable {
    case emptyValue
    case invalidStoredValue
    case operationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .emptyValue:
            return "Enter a non-empty OpenAI API key."
        case .invalidStoredValue:
            return "The OpenAI credential in Keychain could not be read."
        case let .operationFailed(status):
            let detail = SecCopyErrorMessageString(status, nil) as String?
                ?? "OSStatus \(status)"
            return "Keychain could not update the OpenAI credential: \(detail)."
        }
    }
}
