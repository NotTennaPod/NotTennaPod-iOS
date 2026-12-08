import Foundation

/// "Synchronization failed" for a server library whose sync stopped for something only the person can do (signing in
/// again, an update, starting over), as Android's `SyncService.updateErrorNotification` posts it for a sync error: the
/// in-app message while a scene is in front, otherwise the system notification ("An error occurred during syncing: "
/// and the status row's title). Once sync goes on it is removed. Posted once per stop (`ServerAccounts.onPersonNeeded`);
/// each update runs after the one before it.
@MainActor public final class ServerSyncFailureNotice {
    private let publisher: any SynchronizationNotificationPublishing
    private let title: String
    private let prefix: String
    private let foreground: @MainActor (String) -> Bool
    private let enabled: @MainActor () -> Bool
    private var tail: Task<Void, Never>?

    /// `foreground`: shows the message in the app and returns true when a scene in front took it. `enabled`: Settings →
    /// Notifications → "Synchronization failed".
    public init(publisher: any SynchronizationNotificationPublishing, title: String, prefix: String,
                foreground: @escaping @MainActor (String) -> Bool, enabled: @escaping @MainActor () -> Bool) {
        self.publisher = publisher; self.title = title; self.prefix = prefix; self.foreground = foreground; self.enabled = enabled
    }

    /// `reason`: what the person has to do, in the status row's words; nil once sync goes on.
    @discardableResult public func update(_ reason: String?) -> Task<Void, Never> {
        let previous = tail
        let task = Task { [self] in
            await previous?.value
            guard let reason else { await publisher.clearErrors(); return }
            let body = prefix + reason
            if foreground(body) { return }
            guard enabled(), await publisher.isAuthorized() else { return }
            try? await publisher.publishError(title: title, body: body)
        }
        tail = task
        return task
    }
}
