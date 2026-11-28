import Foundation
import Synchronization
import Testing
@testable import NotTennaPod
@testable import NotTennaPodCore

/// How a view test's library is closed: as the app closes one (`FeedLibraryStore.close` wants `closeReaders` first).
/// The screens' readers close (a read still running is interrupted and ends) and are checked closed, then the writer
/// closes, and only then are the files removed. A fixture settles or cancels, and awaits, the work it owns (screens,
/// cleanups, coordinators) before it calls this, on success and on every throw.
@MainActor enum ViewTestLibrary {
    /// Closes `store` (readers, then writer), then removes `folder` if given.
    static func close(_ store: FeedLibraryStore, removing folder: URL? = nil,
                      sourceLocation: SourceLocation = #_sourceLocation) async {
        let readers = await store.openReaders
        await store.closeReaders()
        if let readers {
            let quick = await readers.quick.isClosed, bulk = await readers.bulk.isClosed
            #expect(quick && bulk, "the screens' readers are closed before the library closes", sourceLocation: sourceLocation)
        }
        do { try await store.close() } catch { Issue.record("the library closes: \(error)", sourceLocation: sourceLocation) }
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Opens the library at `url` for `body` and closes it with `close(_:removing:)` on every way out (a second store on
    /// a test's library, to read what was saved).
    static func opened<T>(_ url: URL, sourceLocation: SourceLocation = #_sourceLocation,
                          _ body: (FeedLibraryStore) async throws -> T) async throws -> T {
        let store = try FeedLibraryStore(url: url)
        do {
            let result = try await body(store)
            await close(store, sourceLocation: sourceLocation)
            return result
        } catch { await close(store, sourceLocation: sourceLocation); throw error }
    }

    /// Ends the work a screen owns when a test leaves, on success and on every throw: the cleanup after a mark is
    /// cancelled, every gate the test made (`gates`) is released (so whatever waits on one runs on), and the cleanup is
    /// awaited.
    static func settle(_ controller: LibraryViewController, _ gates: ViewTestGates) async {
        let cleanup = controller.lastEpisodeActionDeletion
        cleanup?.cancel()
        for gate in gates.drain() { await gate.release() }
        await cleanup?.value
    }

    /// Runs `body` with `controller`'s test work collected (`ViewTestGates.current`), then settles it, on success and on
    /// every throw.
    static func settling<T>(_ controller: LibraryViewController, _ body: () async throws -> T) async throws -> T {
        let gates = ViewTestGates()
        do {
            let result = try await ViewTestGates.$current.withValue(gates) { try await body() }
            await settle(controller, gates)
            return result
        } catch { await settle(controller, gates); throw error }
    }
}

/// The gates one test made (`ViewTestLibrary.settling`), to release when it leaves. Per test, so tests running beside it
/// keep theirs.
final class ViewTestGates: Sendable {
    @TaskLocal static var current: ViewTestGates?
    private let gates = Mutex<[ViewTestGate]>([])
    func add(_ gate: ViewTestGate) { gates.withLock { $0.append(gate) } }
    func drain() -> [ViewTestGate] { gates.withLock { list in defer { list.removeAll() }; return list } }
}

/// Holds whatever waits on it (a cleanup's wait, an action's commit, a timer) until released. A gate made inside
/// `ViewTestLibrary.settling` joins that test's gates, so a test that throws leaves nothing waiting.
actor ViewTestGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    init() { ViewTestGates.current?.add(self) }
    func wait() async {
        entered = true
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
