import UserNotifications

/// Uses the public OS authorization API only on an explicit settings action.
/// Provisional permission may deliver quietly; requesting never opts into it.
@MainActor
public final class NativeNotificationAuthorization: Sendable {
    private let center: UNUserNotificationCenter

    public init(center: UNUserNotificationCenter = .current()) { self.center = center }

    public func isAuthorized() async -> Bool {
        Self.permitsNotifications((await center.notificationSettings()).authorizationStatus)
    }

    /// Asks the person when a setting that needs notifications is turned on. The setting is kept whatever they answer.
    public func requestIfNeeded() async {
        if await !isAuthorized() { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
    }

    static func permitsNotifications(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional: true
        case .denied, .notDetermined: false
        #if os(iOS)
        case .ephemeral: true
        #endif
        @unknown default: false
        }
    }
}
