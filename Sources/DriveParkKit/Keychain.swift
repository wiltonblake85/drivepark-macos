// Keychain.swift: DrivePark's own secrets, in the login keychain.
//
// Two kinds today. The Transom token, which sat in plain text in the
// preferences domain, readable by anything running as this user with
// `defaults read` (audit, Low). And, since 2026-12-02, the password of each
// encrypted volume DrivePark may mount (VolumeLock.swift). The item is created by whichever DrivePark binary saves it,
// so macOS trusts that binary to read it back without asking. Any other
// binary gets the "allow access" dialog: the app for a token saved by `park
// transom token`, or the reverse, and again after every rebuild of the CLI,
// which changes its identity. An unattended CLI never reads it
// (Transom.neverReadKeychain), because nobody is there to answer.

import Foundation
import Security

enum Keychain {
    static let service = "com.wiltonblake.drivepark"

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func read(account: String) -> String? {
        var q = query(account)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Whether there is such an item, asked for its attributes only: the
    /// secret is not read, so this can run as often as the menu redraws.
    static func exists(account: String) -> Bool {
        var q = query(account)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    /// - Returns: the OSStatus, errSecSuccess when it was stored.
    @discardableResult
    static func write(_ value: String, account: String, label: String) -> OSStatus {
        let data = Data(value.utf8)
        let updated = SecItemUpdate(query(account) as CFDictionary,
                                    [kSecValueData as String: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated }
        var add = query(account)
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = label
        return SecItemAdd(add as CFDictionary, nil)
    }

    /// - Returns: true when there is no such item afterwards.
    @discardableResult
    static func delete(account: String) -> Bool {
        let status = SecItemDelete(query(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
