import Foundation
import Observation
import Security

@MainActor @Observable
final class GrokAccount {
    private(set) var hasKey = false
    var draft = ""

    init() { hasKey = Self.read() != nil }

    func save() throws {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count >= 8 else { throw GlideError("Paste an xAI API key.") }
        try Self.write(key)
        draft = ""
        hasKey = true
    }

    func clear() throws {
        try Self.delete()
        draft = ""
        hasKey = false
    }

    func key() throws -> String {
        guard let key = Self.read() else { throw GlideError("Add an xAI API key in Settings.") }
        return key
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Skydive") + ".grok",
         kSecAttrAccount as String: "api-key"]
    }

    private static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.isEmpty else { return nil }
        return key
    }

    private static func write(_ key: String) throws {
        let data = Data(key.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw GlideError("Unlock your iPhone to save the Grok key.") }
    }

    private static func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError("Couldn’t remove the saved Grok key. Unlock your iPhone and try again.")
        }
    }
}
