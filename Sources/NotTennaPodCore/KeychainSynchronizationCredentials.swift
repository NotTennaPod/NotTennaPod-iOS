import Foundation
import Security

/// The service namespace is app-owned; account names are opaque UUIDs. No
/// internet-password matching, shared cookies or iCloud synchronization occurs.
public struct KeychainSynchronizationCredentials: SynchronizationCredentialStore {
    /// The Keychain services this vault is used with: saved-data identifiers, never renamed (a new value loses every
    /// item saved under the old one). Podcasts' logins (`FeedCredentials`) in every library.
    public static let feedsService = "org.nottennapod.app.feeds"
    /// The gpodder.net or Nextcloud account's password or app token.
    public static let synchronizationService = "org.nottennapod.app.synchronization"
    /// The Nextcloud login's polling token while its browser step is open, followed by the scene restoration namespace.
    public static let nextcloudAuthorizationServicePrefix = "org.nottennapod.app.nextcloud.authorization."

    /// The vault of podcasts' logins.
    public static var feeds: KeychainSynchronizationCredentials { .init(service: feedsService) }

    private let service: String
    public init(service: String = KeychainSynchronizationCredentials.synchronizationService) { self.service = service }

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString, kSecAttrSynchronizable as String: false,
         kSecUseDataProtectionKeychain as String: true]
    }
    public func insert(_ password: String, id: UUID) throws {
        var attributes = query(id)
        attributes[kSecValueData as String] = Data(password.utf8)
        // Allows background synchronization after the first unlock, including
        // encrypted device migration without placing tokens in library backups.
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw SynchronizationCredentialError.keychain(status) }
    }
    public func password(id: UUID) throws -> String {
        var attributes = query(id)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { throw SynchronizationCredentialError.missing }
        guard status == errSecSuccess else { throw SynchronizationCredentialError.keychain(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else { throw SynchronizationCredentialError.corrupt }
        return value
    }
    public func remove(id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw SynchronizationCredentialError.keychain(status) }
    }
}
