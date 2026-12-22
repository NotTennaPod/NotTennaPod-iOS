import Foundation
import Testing
@testable import NotTennaPodCore

/// The streaming waits a host test shortens or records for the sources it creates inside `with` (`PlaybackHTTPWaits`,
/// read when a source is created). The app-hosted test build has no test seams: there the body runs with the real
/// waits, and `injected` is false, so a test checks what it recorded only where it could record it.
enum PlaybackTestWaits {
#if NTP_TEST_SEAMS
    static let injected = true

    static func with<R>(idleSeconds: TimeInterval? = nil, retryWait: PCMSourceRetry.Sleep? = nil,
                        _ body: () throws -> R) rethrows -> R {
        try PlaybackHTTPWaits.$idleSeconds.withValue(idleSeconds ?? PlaybackHTTPWaits.idleSeconds) {
            try PlaybackHTTPWaits.$retryWait.withValue(retryWait ?? PlaybackHTTPWaits.retryWait, operation: body)
        }
    }

    nonisolated(nonsending) static func with<R>(idleSeconds: TimeInterval? = nil, retryWait: PCMSourceRetry.Sleep? = nil,
                                                _ body: () async throws -> R) async rethrows -> R {
        try await PlaybackHTTPWaits.$idleSeconds.withValue(idleSeconds ?? PlaybackHTTPWaits.idleSeconds) {
            try await PlaybackHTTPWaits.$retryWait.withValue(retryWait ?? PlaybackHTTPWaits.retryWait, operation: body)
        }
    }
#else
    static let injected = false

    static func with<R>(idleSeconds: TimeInterval? = nil, retryWait: PCMSourceRetry.Sleep? = nil,
                        _ body: () throws -> R) rethrows -> R { try body() }

    nonisolated(nonsending) static func with<R>(idleSeconds: TimeInterval? = nil, retryWait: PCMSourceRetry.Sleep? = nil,
                                                _ body: () async throws -> R) async rethrows -> R { try await body() }
#endif
}

/// A suite whose streams fail after one second without a byte and retry after a tenth of the real delays, so no test waits
/// for them (`MediaStreamingTimeoutTests` holds the limit itself, `ProgressiveRetryRuleTests` the delays).
struct ShortStreamingWaits: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await PlaybackTestWaits.with(idleSeconds: 1, retryWait: { try await PlaybackHTTPWaits.defaultRetryWait($0 / 10) }) {
            try await function()
        }
    }
}
extension Trait where Self == ShortStreamingWaits {
    static var shortStreamingWaits: Self { Self() }
}

/// Runs the cases at the same time: for tests that spend their time waiting for a player or a connection.
@MainActor func sideBySide<Case: Sendable>(_ cases: [Case], sourceLocation: SourceLocation = #_sourceLocation,
                                           _ body: @escaping @MainActor (Case) async throws -> Void) async {
    let running = cases.map { value in
        Task { do { try await body(value) } catch { Issue.record("\(value): \(error)", sourceLocation: sourceLocation) } }
    }
    for task in running { await task.value }
}
