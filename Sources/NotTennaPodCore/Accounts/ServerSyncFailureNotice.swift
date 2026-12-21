import Foundation

/// Both kinds of stop use the same notification and switch. A scheduled request survives suspension.
/// A scheduled warning belongs to iOS. Until its deadline it can be replaced or cancelled.
@MainActor public final class ServerSyncFailureNotice {
    private struct Outage: Codable {
        enum Kind: Codable { case waiting, stopped }
        let kind: Kind
        let reason: String
        let deadline: Date
        var told = false
    }

    private let publisher: any SynchronizationNotificationPublishing
    private let title: String
    private let prefix: String
    private let foreground: @MainActor (String) -> Bool
    private let enabled: @MainActor () -> Bool
    private let clock: () -> Date
    private let stateURL: URL?
    private let schedule: ((String, String, Date) async throws -> Void)?
    private var tail: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var outage: Outage? {
        didSet {
            guard let stateURL else { return }
            if let outage { try? DurableFile.replace(stateURL, with: JSONEncoder().encode(outage)) }
            else { try? FileManager.default.removeItem(at: stateURL) }
        }
    }

    public init(publisher: any SynchronizationNotificationPublishing, title: String, prefix: String,
                foreground: @escaping @MainActor (String) -> Bool, enabled: @escaping @MainActor () -> Bool,
                stateURL: URL? = nil, clock: @escaping () -> Date = Date.init,
                schedule: ((String, String, Date) async throws -> Void)? = nil) {
        self.publisher = publisher; self.title = title; self.prefix = prefix; self.foreground = foreground; self.enabled = enabled
        self.stateURL = stateURL; self.clock = clock; self.schedule = schedule
        if let stateURL, let data = try? Data(contentsOf: stateURL) {
            outage = try? JSONDecoder().decode(Outage.self, from: data)
        }
    }

    @discardableResult private func enqueue(_ action: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task {
            await previous?.value
            await action()
        }
        tail = task
        return task
    }

    @discardableResult public func update(_ reason: String?) -> Task<Void, Never> {
        enqueue { [self] in
            guard let reason else {
                guard outage != nil else { return }
                timer?.cancel()
                outage = nil
                await publisher.clearErrors()
                return
            }
            let body = prefix + reason
            if outage?.kind != .stopped || outage?.reason != body {
                if outage != nil { await publisher.clearErrors() }
                outage = Outage(kind: .stopped, reason: body, deadline: clock())
            }
            await reconcile()
        }
    }

    @discardableResult public func waiting(since lastSync: Date?, body: String) -> Task<Void, Never> {
        enqueue { [self] in
            let now = clock()
            // The stop is over, but sync has not come back: an outage of its own.
            if outage?.kind == .stopped {
                await publisher.clearErrors()
                outage = nil
            }
            if let outage, outage.told && outage.deadline <= now { return }
            if outage?.reason != body {
                let last = min(lastSync ?? now, now)
                let due = max(last.addingTimeInterval(86400), now.addingTimeInterval(ServerSynchronizationPage.grace))
                outage = Outage(kind: .waiting, reason: body, deadline: outage?.deadline ?? due)
            }
            await reconcile()
        }
    }

    @discardableResult public func refresh() -> Task<Void, Never> {
        enqueue { [self] in await reconcile() }
    }

    private func reconcile() async {
        guard var state = outage else { return }
        let delay = state.deadline.timeIntervalSince(clock())
        if state.told && (delay <= 0 || enabled()) { return }
        timer?.cancel()
        if state.told {
            await publisher.clearErrors()
            state.told = false
            outage = state
        }
        if delay <= 0, foreground(state.reason) {
            state.told = true
        } else if enabled(), await publisher.isAuthorized() {
            do {
                if delay > 0, let schedule { try await schedule(title, state.reason, state.deadline) }
                else if delay <= 0 { try await publisher.publishError(title: title, body: state.reason) }
                else { return }
                state.told = true
            } catch {}
        }
        if state.told { outage = state }
        else if delay > 0 {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.refresh()
            }
        }
    }
}
