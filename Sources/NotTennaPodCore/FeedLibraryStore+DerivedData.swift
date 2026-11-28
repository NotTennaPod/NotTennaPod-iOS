import Foundation
import Synchronization

/// Whether a library's derived list keys and counts (schema 21) are complete. A library migrated with episodes is
/// filled in background batches after its graph starts; until then every reader of derived keys also derives the keys
/// of the episodes the fill has not reached from their records, in the same statement (`LibrarySchema21.keys`), so no
/// reader waits for it. Playback and the shell never read it.
final class DerivedReadiness: Sendable {
    private let ready: Mutex<Bool>

    init(ready: Bool) { self.ready = Mutex(ready) }

    var isReady: Bool { ready.withLock { $0 } }

    func markReady() { ready.withLock { $0 = true } }
}

extension FeedLibraryStore {
    /// The derived keys and counts are complete (no fill pending).
    public nonisolated var derivedReady: Bool { derived.isReady }

    /// Fills the derived keys and counts in short background steps (`LibrarySchema21.fillBatch`: at most `batch` episodes,
    /// about 25 ms of work each), each its own write transaction, letting every other store call run between them.
    /// Resumes where an earlier fill stopped; returns at once when there is nothing to fill. A failed step is reported to
    /// `onFailure`, then retried after `retryDelay` (doubling up to a minute) until it succeeds; the library stays not
    /// ready meanwhile. Ends when the store closes (`FeedLibraryError.closed`) or the task is cancelled.
    public nonisolated func fillDerivedData(batch: Int = 1_000, retryDelay: Duration = .seconds(1),
                                            onFailure: (@Sendable (any Error) -> Void)? = nil) async throws {
        var delay = retryDelay
        while true {
            do {
                while try await !fillDerivedBatch(batch) {
                    try Task.checkCancellation()
                    await Task.yield()
                }
                return
            } catch FeedLibraryError.closed {
                throw FeedLibraryError.closed
            } catch let error as CancellationError {
                throw error
            } catch {
                onFailure?(error)
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(60))
            }
        }
    }

    /// One fill step (`LibrarySchema21.fillBatch`). Returns whether the fill is complete.
    func fillDerivedBatch(_ batch: Int) throws -> Bool {
        guard !readOnly else { throw FeedLibraryError.invalidMutation }
        if derived.isReady { return true }
        let complete = try LibrarySchema21.fillBatch(database, batch: batch)
        if complete { derived.markReady() }
        return complete
    }

    /// The graph's screen readers (two read-only connections), opened at the first call.
    public func readers() throws -> LibraryReaders {
        if let openReaders { return openReaders }
        guard !readOnly, !readersClosed else { throw FeedLibraryError.closed }
        let readers = try LibraryReaders(url: databaseURL)
        openReaders = readers
        return readers
    }

    /// Interrupts and closes the readers. The graph's teardown runs it before the store closes, and so before any Keep,
    /// switch, import or restore moves the library's files: no reader connection is open then.
    public func closeReaders() async {
        readersClosed = true
        guard let readers = openReaders else { return }
        openReaders = nil
        readers.shutdown()
        await readers.close()
    }

    /// Tests: every write transaction of this store checks the derived data before it commits.
    func verifyDerivedDataOnCommit(_ on: Bool = true) { database.verifiesDerivedData = on }

    /// Tests: what differs between the derived data and the records (empty when exact).
    func derivedDiscrepancies() throws -> [String] { try LibrarySchema21.discrepancies(database) }

    /// Tests: the store's own connection (its TEMP objects and counters are per connection).
    func withDatabaseForTesting<T>(_ body: (LibrarySQLite) throws -> T) rethrows -> T { try body(database) }
}
