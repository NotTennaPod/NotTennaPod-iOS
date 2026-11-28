import Foundation

/// Cancellable metadata I/O outside an actor/cooperative thread. The caller owns
/// the input scope; the load reads through its own lease of it, and cancelling
/// preparation retires that lease, not the source or its shared cache.
final class MatroskaTimelineLoader: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var failure: (any Error)?
    func cancel() { lock.withLock { cancelled = true } }
    private func check() throws {
        try lock.withLock {
            if let failure { throw failure }
            if cancelled { throw CancellationError() }
        }
    }

    /// Media3's `MatroskaExtractor` seeks to the Cues the SeekHead declares (an extractor seek is a new request at
    /// that position); a stream of unknown length is read on. While a read waits for bytes, the source's outstanding
    /// error ends the load (`PCMSourceRetry.unownedError`, Media3's `maybeThrowPrepareError`).
    func load(url: URL?, input: (any MediaByteLeaseSource)?) async throws -> MatroskaTimeline {
        guard (url != nil) != (input != nil), url?.isFileURL ?? true else { throw MatroskaTimeline.Failure.malformed }
        let lease = input?.makeReadLease()
        defer { lease?.cancel() }
        let watcher = lease?.sourceRetry.map { retry in
            let events = retry.events()
            return Task { [weak self] in
                for await _ in events {
                    guard !Task.isCancelled, let self else { return }
                    if let error = retry.unownedError, lease?.isWaitingForData == true {
                        lock.withLock { if failure == nil { failure = error } }
                        lease?.cancel()
                        return
                    }
                }
            }
        }
        defer { watcher?.cancel() }
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MatroskaTimeline, any Error>) in
                DispatchQueue.global(qos: .userInitiated).async { [self] in
                    continuation.resume(with: Result {
                        do {
                            try check()
                            let file = try url.map { try FileHandle(forReadingFrom: $0) }
                            defer { try? file?.close() }
                            return try MatroskaTimeline.read(bytes: { offset, count in
                                try self.check()
                                if let lease { return try lease.read(at: offset, maximumCount: count) }
                                guard let file else { throw MatroskaTimeline.Failure.malformed }
                                try file.seek(toOffset: UInt64(offset))
                                return try file.read(upToCount: count) ?? Data()
                            }, onCueSeek: { offset in
                                if lease?.initialDeclaredLength != nil { lease?.prepareForIndexedSeek(to: offset) }
                                else { lease?.prepareForSeek() }
                            }, checkCancellation: {
                                try self.check()
                                try lease?.checkFailure()
                            })
                        } catch {
                            // A read the source's error cancelled ends with that error.
                            try check()
                            throw error
                        }
                    })
                }
            }
        } onCancel: { self.cancel(); lease?.cancel() }
        try Task.checkCancellation()
        try check()
        return value
    }
}
