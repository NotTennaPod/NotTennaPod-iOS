import Foundation
import UserNotifications

private let synchronizationNotifications = DispatchQueue(label: "AntennaPod.SynchronizationNotifications", qos: .utility)

/// The part of the system notification center the publisher uses; tests substitute a recording center,
/// so they need no notification permission on the device.
@MainActor public protocol SynchronizationNotificationCenter: AnyObject {
    func authorizationStatus() async -> UNAuthorizationStatus
    func post(_ request: UNNotificationRequest) async throws
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}
extension UNUserNotificationCenter: SynchronizationNotificationCenter {
    public func authorizationStatus() async -> UNAuthorizationStatus { await notificationSettings().authorizationStatus }
    /// The request is built for this call and not used afterwards.
    public func post(_ request: UNNotificationRequest) async throws {
        nonisolated(unsafe) let request = request
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            synchronizationNotifications.async {
                UNUserNotificationCenter.current().add(request) { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                }
            }
        }
    }
}

@MainActor public final class NativeSynchronizationNotifications: SynchronizationNotificationPublishing {
    public nonisolated static let category = "synchronization-error"
    public nonisolated static let errorIdentifier = "synchronization-error"
    public nonisolated static let authenticationIdentifier = "synchronization-authentication-error"
    private let center: any SynchronizationNotificationCenter
    public init(center: any SynchronizationNotificationCenter = UNUserNotificationCenter.current()) { self.center = center }
    public func isAuthorized() async -> Bool {
        NativeNotificationAuthorization.permitsNotifications(await center.authorizationStatus())
    }
    public func publishError(title: String, body: String) async throws {
        try Task.checkCancellation()
        try await center.post(Self.request(title: title, body: body))
    }
    public func scheduleError(title: String, body: String, at deadline: Date) async throws {
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, deadline.timeIntervalSinceNow), repeats: false)
        try await center.post(Self.request(title: title, body: body, trigger: trigger))
    }

    public func clearErrors() async {
        let ids = [Self.errorIdentifier, Self.authenticationIdentifier]
        if center is UNUserNotificationCenter {
            // Removal can block on the system service. Queue it in order with posts without delaying sync.
            synchronizationNotifications.async {
                let center = UNUserNotificationCenter.current()
                center.removePendingNotificationRequests(withIdentifiers: ids)
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
            return
        }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
    public static func request(title: String, body: String, trigger: UNNotificationTrigger? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.categoryIdentifier = category
        content.interruptionLevel = .active; content.sound = .default
        return UNNotificationRequest(identifier: errorIdentifier, content: content, trigger: trigger)
    }
    public nonisolated static func opensApplication(identifier: String, category: String) -> Bool {
        category == Self.category && [errorIdentifier, authenticationIdentifier].contains(identifier)
    }
}
