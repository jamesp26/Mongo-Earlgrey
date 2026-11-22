import Foundation
import Security

/// Stores connection credentials in the macOS login Keychain so passwords are not persisted
/// in plaintext inside Application Support JSON files.
public enum KeychainStore {
    private static let service = "com.earlgrey.MongoEarlgrey.credentials"

    @discardableResult
    public static func savePassword(_ password: String, for connectionId: UUID) -> Bool {
        if password.isEmpty {
            deletePassword(for: connectionId)
            return true
        }

        let account = connectionId.uuidString
        guard let secretData = password.data(using: .utf8) else { return false }

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]

        let attributesToUpdate: [CFString: Any] = [
            kSecValueData: secretData,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData] = secretData
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            return addStatus == errSecSuccess
        }

        return false
    }

    public static func loadPassword(for connectionId: UUID) -> String? {
        loadPasswordStatus(for: connectionId).password
    }

    public static func loadPasswordStatus(for connectionId: UUID) -> (password: String?, status: OSStatus) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: connectionId.uuidString,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let password = String(data: data, encoding: .utf8) else {
            return (nil, status)
        }
        return (password, status)
    }

    /// Attempts to re-read from Keychain (triggering a prompt if allowed) or resets a denied ACL entry
    /// so macOS will prompt again cleanly on save.
    public static func reauthorizeAndReload(
        for connectionId: UUID,
        currentPassword: String
    ) -> (password: String?, message: String, isSuccess: Bool) {
        let lookup = loadPasswordStatus(for: connectionId)
        if lookup.status == errSecSuccess, let existing = lookup.password, !existing.isEmpty {
            return (existing, "Keychain access verified and password loaded.", true)
        }

        if !currentPassword.isEmpty {
            deletePassword(for: connectionId)
            if savePassword(currentPassword, for: connectionId) {
                return (currentPassword, "Keychain re-authorized and credentials saved.", true)
            }
            return (currentPassword, "macOS Keychain denied access. Click 'Always Allow' when prompted, or unlock your login Keychain.", false)
        }

        if lookup.status == errSecItemNotFound {
            return (nil, "No password is stored in Keychain for this connection yet. Enter your password or URI above and click Save.", false)
        }

        // Previous denial: delete the stale ACL-denied item so saving a re-entered password triggers a fresh prompt
        deletePassword(for: connectionId)
        return (nil, "Cleared previous Keychain denial. Re-enter your password or URI above and click Save Connection, then choose 'Always Allow'.", false)
    }

    public static func deletePassword(for connectionId: UUID) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: connectionId.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
