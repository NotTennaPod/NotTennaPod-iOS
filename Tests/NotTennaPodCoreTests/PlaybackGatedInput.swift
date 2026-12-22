import Foundation
@testable import NotTennaPodCore

/// A byte source for the packet producers' lifecycle tests. Bytes below `open` (and from `tailOpen` on) are served
/// at once; a read in between blocks at the gate until the test releases it, with the remaining bytes or with an
/// error, or moves the gate further (`open(through:)`), or until its reader is cancelled. Cancelling does not finish `failure`, so its subscriber count shows
/// whether a producer retired its observer. `makeReadLease()` gives readers their own cancellation over one gate.
final class PlaybackGatedInput: MediaByteLeaseSource, @unchecked Sendable {
    enum Release { case data, error(any Error) }
    /// The gate, shared by the source and its leases. A test may keep only this, to observe a producer that has
    /// released its input.
    final class Gate: @unchecked Sendable {
        let data: Data
        let open: Int, tailOpen: Int
        let retry: PCMSourceRetry?
        let failure = PCMSourceFailure()
        fileprivate let condition = NSCondition()
        fileprivate var release: Release?
        /// Bytes below this are served at once; it starts at `open`.
        fileprivate var limit: Int
        fileprivate var blocked = 0
        fileprivate var cancelled = false
        init(data: Data, open: Int, tailOpen: Int, retry: PCMSourceRetry?) {
            self.data = data; self.open = open; self.tailOpen = tailOpen; self.retry = retry; limit = open
        }
        /// Reads blocked at the gate right now.
        var waitingReaders: Int { condition.withLock { blocked } }
        /// The source itself was cancelled (a lease's cancellation does not count).
        var isCancelled: Bool { condition.withLock { cancelled } }
        func open(_ release: Release) { condition.withLock { self.release = release; condition.broadcast() } }
        /// Serves the bytes below `end` too; reads past it keep waiting.
        func open(through end: Int) { condition.withLock { limit = max(limit, end); condition.broadcast() } }

        fileprivate func read(at offset: Int64, maximumCount: Int, isCancelled: () -> Bool) throws -> Data {
            let start = Int(offset)
            guard start < data.count else { return Data() }
            let served = condition.withLock { limit }
            if start < served { return data.subdata(in: start..<min(served, start + maximumCount)) }
            if start >= tailOpen { return data.subdata(in: start..<min(data.count, start + maximumCount)) }
            condition.lock()
            blocked += 1
            condition.unlock(); retry?.notifyReadWaitChanged(); condition.lock()
            while release == nil && !cancelled && !isCancelled() && start >= limit { condition.wait() }
            blocked -= 1
            let outcome = release, stopped = cancelled || isCancelled(), moved = limit
            condition.unlock(); retry?.notifyReadWaitChanged()
            if stopped { throw CancellationError() }
            guard let outcome else { return data.subdata(in: start..<min(moved, start + maximumCount)) }
            switch outcome {
            case .error(let error): throw error
            case .data: return data.subdata(in: start..<min(data.count, start + maximumCount))
            }
        }
    }

    let gate: Gate
    init(_ data: Data, open: Int, tailOpen: Int? = nil, retry: PCMSourceRetry? = nil) {
        gate = Gate(data: data, open: open, tailOpen: tailOpen ?? data.count, retry: retry)
    }
    var sourceFailure: PCMSourceFailure? { gate.failure }
    var sourceRetry: PCMSourceRetry? { gate.retry }
    var length: Int64? { Int64(gate.data.count) }
    var supportsRandomAccess: Bool { true }
    var isWaitingForData: Bool { gate.waitingReaders > 0 }
    func prepareForSeek() {}
    func checkFailure() throws { if gate.isCancelled { throw CancellationError() } }
    func cancel() { gate.condition.withLock { gate.cancelled = true; gate.condition.broadcast() } }
    func read(at offset: Int64, maximumCount: Int) throws -> Data {
        try gate.read(at: offset, maximumCount: maximumCount, isCancelled: { false })
    }
    func makeReadLease() -> any MediaByteInput { Lease(gate: gate) }

    private final class Lease: MediaByteInput, @unchecked Sendable {
        let gate: Gate
        private var cancelled = false
        init(gate: Gate) { self.gate = gate }
        var sourceFailure: PCMSourceFailure? { gate.failure }
        var sourceRetry: PCMSourceRetry? { gate.retry }
        var length: Int64? { Int64(gate.data.count) }
        var supportsRandomAccess: Bool { true }
        var isWaitingForData: Bool { gate.waitingReaders > 0 }
        func prepareForSeek() {}
        func checkFailure() throws {
            if gate.condition.withLock({ cancelled || gate.cancelled }) { throw CancellationError() }
        }
        func cancel() { gate.condition.withLock { cancelled = true; gate.condition.broadcast() } }
        func read(at offset: Int64, maximumCount: Int) throws -> Data {
            try gate.read(at: offset, maximumCount: maximumCount, isCancelled: { cancelled })
        }
    }
}

/// Polls a condition until it holds or a bound passes; false at the bound, so the caller asserts it. Runs in the
/// caller's isolation, so a main-actor test's condition reads its state directly.
func playbackEventually(seconds: Double = 30, isolation: isolated (any Actor)? = #isolation,
                        _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
