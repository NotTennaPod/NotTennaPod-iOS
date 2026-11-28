import Foundation
import Security
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

/// The Keychain services of podcasts' logins, the gpodder.net/Nextcloud account, the proxy and the Nextcloud login's
/// polling token are saved-data identifiers: items written by the product's own vaults are found under the literal
/// services (and accounts) they have always used, in the real data-protection Keychain. A renamed service would leave
/// every saved item behind. Every item a test makes is removed again.
@MainActor @Suite(.serialized) struct CredentialKeychainServicesTests {
    private func item(service: String, account: String) -> [String: Any]? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? [String: Any]
    }

    private func delete(service: String, account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account, kSecUseDataProtectionKeychain as String: true] as CFDictionary)
    }

    @Test func podcastLoginsAreUnderTheFeedsService() throws {
        let id = UUID()
        defer { delete(service: "org.nottennapod.app.feeds", account: id.uuidString) }
        try KeychainSynchronizationCredentials.feeds.insert("{}", id: id)
        #expect(item(service: "org.nottennapod.app.feeds", account: id.uuidString) != nil)
    }

    @Test func theSynchronizationAccountIsUnderTheSynchronizationService() throws {
        let id = UUID()
        defer { delete(service: "org.nottennapod.app.synchronization", account: id.uuidString) }
        try KeychainSynchronizationCredentials().insert("secret", id: id)
        #expect(item(service: "org.nottennapod.app.synchronization", account: id.uuidString) != nil)
    }

    @Test func theProxyIsUnderTheProxyService() throws {
        let account = "UITests-\(UUID().uuidString)"
        defer { delete(service: "org.nottennapod.app.proxy", account: account) }
        try KeychainProxyPreferences(account: account).save(PodcastProxy())
        #expect(item(service: "org.nottennapod.app.proxy", account: account) != nil)
    }

    @Test func theNextcloudPollingTokenIsUnderItsNamespacedServiceAndSceneAccount() throws {
        let namespace = "UITests-\(UUID().uuidString)"
        // The scene's account is the first 16 bytes of SHA-256("restored-scene") as a UUID.
        let service = "org.nottennapod.app.nextcloud.authorization." + namespace, account = "8624BF0F-2B9D-2D09-9195-C425328FC528"
        defer { delete(service: service, account: account) }
        let restoration = NextcloudAuthenticationRestoration(sceneID: "restored-scene", namespace: namespace)
        try restoration.update(NextcloudAuthenticationSession(rawHost: "cloud.example.test", token: "token",
                                                              endpoint: URL(string: "https://cloud.example.test/poll")!, expectedEpoch: UUID()))
        #expect(item(service: service, account: account) != nil)
    }
}
