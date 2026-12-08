import Foundation
import Testing
@testable import NotTennaPodCore

/// A server-sync background task's window: iOS may suspend the app as soon as a task completes, so its successors are asked
/// for before the work, again before the task completes, and at expiration before it completes; the task completes once.
@MainActor @Suite struct ServerSyncBackgroundWindowTests {
    @MainActor final class Recorder {
        var events: [String] = []
        let (stream, continuation) = AsyncStream<Void>.makeStream()
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), sourceLocation: sourceLocation)
    }

    @Test func theSuccessorsAreAskedForBeforeTheWorkAndBeforeTheTaskCompletes() async throws {
        let recorder = Recorder()
        let window = ServerSyncBackgroundWindow(submit: { recorder.events.append("submit") },
                                                complete: { recorder.events.append("complete \($0)") })
        window.start({
            recorder.events.append("work")
            for await _ in recorder.stream { break }
            recorder.events.append("worked")
            return true
        }, stop: { recorder.events.append("stop") })
        #expect(recorder.events == ["submit"], "asked for before the work starts")
        try await waitUntil { recorder.events.last == "work" }
        recorder.continuation.yield(())
        try await waitUntil { recorder.events.last == "complete true" }
        #expect(recorder.events == ["submit", "work", "worked", "submit", "complete true"])
        window.expired()
        #expect(recorder.events.count == 5, "completed once: \(recorder.events)")
    }

    @Test func atExpirationTheWorkStopsTheSuccessorsAreAskedForAndTheTaskCompletes() async throws {
        let recorder = Recorder()
        let window = ServerSyncBackgroundWindow(submit: { recorder.events.append("submit") },
                                                complete: { recorder.events.append("complete \($0)") })
        window.start({
            recorder.events.append("work")
            try? await Task.sleep(for: .seconds(3_600))
            recorder.events.append(Task.isCancelled ? "cancelled" : "worked")
            return true
        }, stop: { recorder.events.append("stop") })
        try await waitUntil { recorder.events.last == "work" }
        window.expired()
        #expect(recorder.events == ["submit", "work", "stop", "submit", "complete false"], "\(recorder.events)")
        try await waitUntil { recorder.events.last == "cancelled" }
        #expect(recorder.events.filter { $0.hasPrefix("complete") } == ["complete false"], "completed once: \(recorder.events)")
    }
}
