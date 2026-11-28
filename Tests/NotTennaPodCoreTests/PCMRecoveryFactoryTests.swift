import Foundation
import Testing
@testable import NotTennaPodCore

@MainActor struct PCMRecoveryFactoryTests {
    typealias Transport = SampleBufferPCMOutputTests.Transport

    /// Sessions made one after another from one factory each start where asked. The app's downloaded-WAV source decodes for
    /// one session at a time (a new session retires the previous one's decoding, as a seek does) and starts at its first
    /// whole decoded buffer at or after the target, as Media3 drops whole buffers before a seek target: here within one
    /// 4096-frame buffer (85 ms at 48 kHz) after it.
    @Test func sessionsStartAtTheirRequestedPositions() async throws {
        let (url, _) = try PCMTestFixture.waveFixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var outputs: [Transport] = []
        let factory = try PCMRecoveryFactory(nativeSourceURL: url, makeTransport: {
            let t = Transport(); outputs.append(t); return t
        })
        let buffer: Int64 = 4096 * 1_000_000 / 48_000
        let a = try await factory.make(positionMilliseconds: 100, parameters: .init(speed: 1, skipSilence: false))
        defer { a.close() }
        try await a.prepare()
        let first = try #require(try a.mediaMicroseconds)
        #expect(first >= 100_000 && first - 100_000 <= buffer, "first session at \(first) µs")
        #expect(outputs.count == 1 && !outputs[0].playing)
        let b = try await factory.make(positionMilliseconds: 500, parameters: .init(speed: 2, skipSilence: true))
        defer { b.close() }
        try await b.prepare()
        let second = try #require(try b.mediaMicroseconds)
        #expect(second >= 500_000 && second - 500_000 <= buffer, "second session at \(second) µs")
        // Closing the earlier one leaves the later paused and usable.
        a.close(); #expect(outputs[0].closed && !outputs[1].closed && b.state == .paused)
    }

    @Test func badSourceOrParametersCannotConstructOutput() async throws {
        let (url, _) = try PCMTestFixture.waveFixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var outputs = 0
        let factory = try PCMRecoveryFactory(nativeSourceURL: url, makeTransport: { outputs += 1; return Transport() })
        await #expect(throws: NativePCMDecoder.Failure.invalidStart) {
            try await factory.make(positionMilliseconds: -1, parameters: .init(speed: 1, skipSilence: false))
        }
        await #expect(throws: PCMSpeedProcessor.Failure.invalidSpeed) {
            try await factory.make(positionMilliseconds: 0, parameters: .init(speed: .nan, skipSilence: false))
        }
        try FileManager.default.removeItem(at: url)
        await #expect(throws: (any Error).self) {
            try await factory.make(positionMilliseconds: 0, parameters: .init(speed: 1, skipSilence: false))
        }
        #expect(outputs == 0)
    }
}
