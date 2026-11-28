@testable import NotTennaPodCore

extension SynchronizationAuthenticationText {
    /// The app's English wording of these keys (`App/Resources/en.lproj/Localizable.strings`), for host tests.
    static let english = SynchronizationAuthenticationText(
        usernameCharacters: "Usernames may only contain letters, digits, hyphens and underscores.",
        deviceName: "NotTennaPod on %1$@", failed: "Synchronization failed")
}
