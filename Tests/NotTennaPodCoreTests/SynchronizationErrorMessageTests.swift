import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// The message a failed gpodder.net synchronization reports (the in-app message or the "gpodder.net sync error"
/// notification, after "An error occurred during syncing: "). Android 3.12.1 shows the exception's message:
/// `GpodnetService.checkStatusCode` gives "<host> is currently unavailable (code <n>)" for a status of 500 or more,
/// "Unable to connect to <host> (code <n>: <reason>)" for another status, and "Wrong username or password" for 401
/// (`SyncService.updateErrorNotification`: `gpodnetsync_error_descr` + `exception.getMessage()`).
@MainActor @Suite
struct SynchronizationErrorMessageTests {
    /// The message reported after three failed attempts (a provider failure is reported on every third attempt).
    private func reportedMessage(_ server: ErrorMessageServer, backend: SynchronizationHTTPClient.Backend = .gpodder) async throws -> String? {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SyncMessage-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try FeedLibraryStore(url: root.appendingPathComponent("library.sqlite"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        // The connected account, as the login installs it.
        let account = SynchronizationAccount(backend: backend, host: "sync.example.test", username: "alice", device: "phone")
        try await store.stageSynchronizationCredential(account.credentialID)
        try await store.installSynchronizationAccount(account, fullSync: false)
        var request = try #require(try await store.requestSynchronization(immediately: true, now: now))
        let network = DownloadNetworkMonitor(startMonitoring: false)
        network.update(.init(connected: true, metered: false, cellular: false))
        let reports = ErrorMessageReports()
        let worker = SynchronizationWorker(
            store: store,
            subscriptions: .init(store: store, deletion: FeedDeletionCoordinator(store: store, retirePlayback: { _ in }, retireDownloads: { _ in }),
                                 redirect: { _ in nil }),
            provider: { _ in
                try SynchronizationHTTPClient(backend: backend, host: "sync.example.test", username: "alice", password: "secret",
                                              device: "phone", transport: server)
            },
            waitForRefresh: {}, requestRefresh: {}, effects: reports, network: network, clock: { now })
        do {
            for _ in 0..<3 {
                #expect(try await worker.run(request) == .retry)
                request = try #require(try await store.synchronizationState().request)
            }
            try await store.close()
        } catch { try? await store.close(); throw error }
        return reports.messages.withLock { $0.last }
    }

    @Test func aServerErrorIsReportedAsAndroidWordsIt() async throws {
        let message = try await reportedMessage(ErrorMessageServer(status: 503))
        #expect(message == "sync.example.test is currently unavailable (code 503)")
    }

    @Test func aNextcloudSyncFailureIsReportedAsItsResponseCode() async throws {
        // `NextcloudSyncService.performRequest`'s "Response code: <n>" (not the login flow's "Return code <n>").
        #expect(try await reportedMessage(ErrorMessageServer(status: 503), backend: .nextcloud) == "Response code: 503")
    }

    @Test func aNetworkFailureIsReportedByItsCodeWithoutTheRequest() async throws {
        let message = try #require(try await reportedMessage(ErrorMessageServer(failure: .notConnectedToInternet)))
        #expect(message == URLError(.notConnectedToInternet).localizedDescription)
        #expect(!message.contains("sync.example.test") && !message.contains("alice"), "reported: \(message)")
    }

    @Test func aRefusedLoginIsReportedAsAWrongUsernameOrPassword() async throws {
        let message = try #require(try await reportedMessage(ErrorMessageServer(loginStatus: 401)))
        #expect(message.hasSuffix("Wrong username or password"), "reported: \(message)")
    }
}

/// A gpodder.net or Nextcloud server that accepts the login and answers every other request with `status`, refuses the
/// login with `loginStatus`, or cannot be reached (`failure`).
private final class ErrorMessageServer: SynchronizationHTTPTransport, Sendable {
    let loginStatus: Int, status: Int, failure: URLError.Code?
    init(loginStatus: Int = 200, status: Int = 200, failure: URLError.Code? = nil) {
        self.loginStatus = loginStatus; self.status = status; self.failure = failure
    }
    func send(_ request: URLRequest) async throws -> SynchronizationHTTPResponse {
        if let failure { throw URLError(failure, userInfo: [NSURLErrorFailingURLStringErrorKey: request.url?.absoluteString ?? ""]) }
        if request.url?.path.hasSuffix("/login.json") == true { return .init(status: loginStatus, body: Data()) }
        return .init(status: status, body: Data())
    }
}

private final class ErrorMessageReports: SynchronizationWorkerEffects {
    let messages = Mutex<[String]>([])
    func handle(_ event: SynchronizationWorker.Event, epoch: UUID) async throws {
        if case .reportError(let message) = event { messages.withLock { $0.append(message) } }
    }
}
