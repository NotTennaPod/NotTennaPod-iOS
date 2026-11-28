import Foundation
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
