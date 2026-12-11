// Vicinia — saved Mac passwords in the Keychain: one service, on this device
// only, never synchronized, readable only while the device is unlocked and
// only on a device with a passcode (the system removes the items when the
// passcode is). When an item cannot be stored that way, nothing is stored.
// Vicinia never authenticates anyone to use them: protecting the app itself
// is the system's own app protection. An item is written only from a password
// a session proved. Secrets go from the Keychain straight into single-use
// bytes; they never become text, JSON or log output.
// SPDX-License-Identifier: MIT

import Foundation
import LocalAuthentication
import Security

/// What reading a saved password found; never conflated.
enum CredentialRead: Sendable {
    case secret(SecretBytes)
    /// No such item.
    case absent
    /// Not readable now (the device is locked, for one): the item is kept.
    case unavailable(OSStatus)

    /// Classifies a status; the bytes of a found item go straight into single-use bytes.
    nonisolated static func classify(_ status: OSStatus, _ data: Data?) -> CredentialRead {
        switch status {
        case errSecSuccess:
            guard var data else { return .unavailable(errSecDecode) }
            defer { data.resetBytes(in: 0..<data.count) }
            return .secret(SecretBytes(bytes: [UInt8](data)))
        case errSecItemNotFound: return .absent
        default: return .unavailable(status)
        }
    }
}

/// The Keychain calls, replaceable in tests. Every call is synchronous and
/// runs off the main actor. A saved password is named by an opaque random
/// reference (the Keychain account), never by the Mac, its address or the
/// account.
struct KeychainAccess: Sendable {
    var copy: @Sendable (_ reference: String) -> (OSStatus, Data?)
    var add: @Sendable (_ reference: String, [UInt8]) -> OSStatus
    /// One item of `service`. It reads nothing and needs no authentication.
    var delete: @Sendable (_ service: String, _ reference: String) -> OSStatus

    nonisolated static let service = "it.danielebufarini.vicinia.mac-password"

    /// The attributes an item is added with, besides its data.
    nonisolated static func attributes(for reference: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: reference,
         kSecAttrSynchronizable: false, kSecUseDataProtectionKeychain: true,
         kSecAttrAccessible: kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly]
    }

    private nonisolated static func query(_ service: String, _ reference: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: reference,
         kSecUseDataProtectionKeychain: true]
    }

    static let system = KeychainAccess(
        copy: { reference in
            var query = query(service, reference)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result as? Data)
        },
        add: { reference, bytes in
            var attributes = attributes(for: reference)
            var data = Data(bytes)
            defer { data.resetBytes(in: 0..<data.count) }
            attributes[kSecValueData] = data
            return SecItemAdd(attributes as CFDictionary, nil)
        },
        delete: { service, reference in
            SecItemDelete(query(service, reference) as CFDictionary)
        })
}

@MainActor
final class CredentialStore {
    static let shared = CredentialStore(keychain: .system)

    private let keychain: KeychainAccess

    init(keychain: KeychainAccess) { self.keychain = keychain }

    /// Whether a password can be saved on this device at all. Only asks the
    /// system; nobody is authenticated and nothing is shown.
    static var deviceHasPasscode: Bool { LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) }

    func read(_ reference: String) async -> CredentialRead {
        let keychain = self.keychain
        return await Task.detached(priority: .userInitiated) {
            let (status, data) = keychain.copy(reference)
            return CredentialRead.classify(status, data)
        }.value
    }

    /// Stores `secret` (consumed, then zeroed) as `reference`.
    func add(_ secret: SecretBytes, as reference: String) async -> OSStatus {
        let keychain = self.keychain
        return await Task.detached(priority: .userInitiated) {
            secret.consume { keychain.add(reference, $0) } ?? errSecParam
        }.value
    }

    func delete(_ reference: String) async -> OSStatus {
        let keychain = self.keychain
        return await Task.detached(priority: .userInitiated) { keychain.delete(KeychainAccess.service, reference) }.value
    }

    /// Deletes the item of a reference no saved Mac uses any more. True only
    /// when it is known to be gone: deleted now, or not there.
    func purge(reference: String) async -> Bool {
        let status = await delete(reference)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
