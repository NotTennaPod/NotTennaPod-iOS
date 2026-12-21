import Foundation
import Testing
@testable import NotTennaPodCore

/// "No other surfaces" (PROTOCOL §15: no nags during normal use): what server mode's exchange goes
/// through (an unreachable server, a refused login, a server failure, a lost history) reaches the Synchronization page
/// through the scheduler's report, and the gpodder.net/Nextcloud delivery of "Synchronization failed" stays theirs, even
/// listening to the same library. Only a stop the person alone can end (signing in again, an update, starting over) is
/// told outside the page, once (`ServerSyncFailureNotice`).
@MainActor @Suite(.serialized) struct ServerSyncSurfacesTests {
    @MainActor final class Publisher: SynchronizationNotificationPublishing {
        var published: [String] = []
        var cleared = 0
        func isAuthorized() async -> Bool { true }
        func publishError(title: String, body: String) async throws { published.append(title + "|" + body) }
        func clearErrors() async { cleared += 1 }
    }

    struct Permitted: ServerSyncNetworkGate {
        func permitted() async -> Bool { true }
        func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
    }

    @Test func serverFailuresReachOnlyTheSynchronizationPage() async throws {
        let fixture = try await ServerLibraryFixture()
        let publisher = Publisher()
        var messages: [String] = []
        let delivery = SynchronizationDelivery(store: fixture.store, publisher: publisher,
            text: .init(errorTitle: "gpodder.net sync error", errorPrefix: "An error occurred during syncing: "),
            foreground: { messages.append($0); return true }, episodesChanged: { _ in })
        let failure = TokenBox("unreachable")
        let transport = ServerSyncEngineUnitTests.Transport { _, _ in
            switch failure.value {
            case "unreachable": throw ServerExchangeError.unreachable
            case "sign_in": throw ServerExchangeError.server(status: 401, code: "unauthorized", retryAfter: nil)
            case "lineage": throw ServerExchangeError.server(status: 409, code: "lineage_unknown", retryAfter: nil)
            default: throw ServerExchangeError.server(status: 500, code: "internal", retryAfter: nil)
            }
        }
        let engine = try await ServerSyncEngineUnitTests.engine(fixture, transport)
        let scheduler = ServerSyncScheduler(engine: engine, hints: nil, outbox: nil, network: Permitted())
        var reports: [ServerExchangeReport] = []
        scheduler.callbacks.reported = { reports.append($0) }
        scheduler.start()
        try await fixture.store.appendFactForTesting(type: "favorite.set", targets: [], payload: [:])
        for kind in ["unreachable", "internal", "sign_in", "lineage"] {
            failure.value = kind
            _ = await scheduler.synchronizeNow()
            try await engine.resume()
        }
        // Whatever the library's changes made the delivery do has been done: it reads the library once per change.
        _ = try await fixture.store.synchronizationState()
        await Task.yield()
        #expect(reports.contains { $0.unreachable } && reports.contains { $0.pause == .signIn } && reports.contains { $0.pause == .lineageUnknown })
        #expect(reports.contains { $0.retryAfter != nil && !$0.unreachable }, "a server failure")
        #expect(publisher.published.isEmpty && messages.isEmpty, "no notification and no message outside the page")
        #expect(delivery.status == nil)
        await scheduler.close()
        await fixture.close()
    }

    /// "Synchronization failed" for a stop only the person can end: the in-app message while a scene is in front,
    /// otherwise the notification (when its switch is on), and it goes once sync goes on.
    @Test func aStopOnlyThePersonCanEndIsToldOutsideThePage() async {
        final class Cleared: SynchronizationNotificationPublishing {
            var published: [String] = []
            var cleared = 0
            func isAuthorized() async -> Bool { true }
            func publishError(title: String, body: String) async throws { published.append(title + "|" + body) }
            func clearErrors() async { cleared += 1 }
        }
        let publisher = Cleared()
        var front = false, enabled = true, messages: [String] = []
        let notice = ServerSyncFailureNotice(publisher: publisher, title: "Synchronization failed", prefix: "An error occurred during syncing: ",
                                             foreground: { message in
                                                 guard front else { return false }
                                                 messages.append(message); return true
                                             }, enabled: { enabled })
        await notice.update("Sign in again").value
        await notice.update("Sign in again").value
        #expect(publisher.published == ["Synchronization failed|An error occurred during syncing: Sign in again"])
        await notice.update(nil).value
        #expect(publisher.cleared == 1)
        front = true
        await notice.update("This server needs updating").value
        #expect(messages == ["An error occurred during syncing: This server needs updating"] && publisher.published.count == 1,
                "in front: the message, not the notification")
        await notice.update(nil).value
        front = false; enabled = false
        await notice.update("Sign in again").value
        #expect(publisher.published.count == 1, "the switch off: no notification")
    }
}

extension ServerSyncSurfacesTests {
    @Test func oneWarningPerOutageEvenAsleepAndAcrossLaunches() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let publisher = Publisher()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var now = start
        var enabled = true, front = false
        var scheduled: [Date] = [], messages: [String] = []
        func launch() -> ServerSyncFailureNotice {
            ServerSyncFailureNotice(publisher: publisher, title: "Sync", prefix: "", foreground: { message in
                guard front else { return false }
                messages.append(message)
                return true
            }, enabled: { enabled }, stateURL: file, clock: { now }, schedule: { _, _, date in scheduled.append(date) })
        }
        var notice = launch()
        now = start.addingTimeInterval(90000)
        await notice.refresh().value
        #expect(scheduled.isEmpty && publisher.published.isEmpty, "sleep alone never warns")
        let last = now
        now = last.addingTimeInterval(60)
        await notice.waiting(since: last, body: "Unavailable").value
        #expect(scheduled == [last.addingTimeInterval(86400)])
        now = last.addingTimeInterval(23 * 3600)
        await notice.update(nil).value
        #expect(publisher.cleared == 1 && publisher.published.isEmpty)
        let recovered = now
        await notice.waiting(since: recovered, body: "Offline").value
        notice = launch()
        await notice.waiting(since: recovered, body: "Offline").value
        #expect(scheduled == [last.addingTimeInterval(86400), recovered.addingTimeInterval(86400)])
        now = recovered.addingTimeInterval(86400)
        notice = launch()
        await notice.waiting(since: recovered, body: "Offline").value
        await notice.update("Sign in again").value
        #expect(scheduled.count == 2 && publisher.published == ["Sync|Sign in again"])
        await notice.update("This app needs updating").value
        notice = launch()
        await notice.update("This app needs updating").value
        #expect(publisher.published == ["Sync|Sign in again", "Sync|This app needs updating"])
        await notice.update(nil).value
        enabled = false
        await notice.waiting(since: now, body: "No answer").value
        #expect(scheduled.count == 2)
        now.addTimeInterval(86400)
        front = true
        await notice.refresh().value
        notice = launch()
        await notice.refresh().value
        #expect(messages == ["No answer"] && publisher.published.count == 2)
        await notice.update(nil).value
        enabled = true
        await notice.update("Sign in again").value
        // The person dealt with the stop, then the server went away: the stop's notification goes, the outage is told in its turn.
        front = false
        notice = launch()
        let cleared = publisher.cleared
        await notice.waiting(since: now, body: "No answer").value
        #expect(messages == ["No answer", "Sign in again"] && publisher.cleared == cleared + 1)
        #expect(scheduled.count == 3 && scheduled.last == now.addingTimeInterval(86400))
    }

    @Test func changingReasonKeepsTheDeadlineAfterSleep() async {
        let publisher = Publisher()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = now
        var scheduled: [String] = []
        let notice = ServerSyncFailureNotice(publisher: publisher, title: "Sync", prefix: "", foreground: { _ in false },
            enabled: { true }, clock: { now }, schedule: { _, body, date in
                #expect(date == first.addingTimeInterval(900))
                scheduled.append(body)
            })
        let old = first.addingTimeInterval(-3 * 86400)
        await notice.waiting(since: old, body: "Offline").value
        #expect(publisher.published.isEmpty && scheduled == ["Offline"])
        now.addTimeInterval(120)
        await notice.waiting(since: old, body: "Server unreachable").value
        #expect(scheduled.last == "Server unreachable")
        await notice.update(nil).value
    }
}
