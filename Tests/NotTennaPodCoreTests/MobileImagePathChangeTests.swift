import Foundation
import Synchronization
import Testing
@testable import NotTennaPodCore

/// A cover admitted on an unrestricted network is held to it: when a metered or Low Data network appears before its
/// bytes arrive, it neither takes them over that network nor keeps the unrestricted network's larger budget there.
@Suite @MainActor struct MobileImagePathChangeTests {
    private nonisolated static let picture = 6 * 1024 * 1024

    private func access(images: Bool) throws -> (MobileImageAccess, DownloadNetworkMonitor, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ImagePathChange-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let prefs = try MobileNetworkPreferenceStore(file: root.appendingPathComponent("mobile.json"))
        try prefs.setAllowed(.images, images)
        let network = DownloadNetworkMonitor(startMonitoring: false)
        network.update(.init(connected: true, metered: false, cellular: false, transport: .wifi))
        return (MobileImageAccess(preferences: prefs, network: network, cache: URLCache(memoryCapacity: 0, diskCapacity: 0)), network, root)
    }

    private static func restricted(lowData: Bool) -> DownloadNetworkState {
        .init(connected: true, metered: !lowData, cellular: !lowData, transport: lowData ? .wifi : .other, constrained: lowData)
    }

    private func waitForRequest(_ server: LoopbackHTTPServer, count: Int = 1) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while server.requests.count < count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(server.requests.count >= count)
    }

    /// "Cover images" off for mobile updates: admitted only because the network was Wi-Fi, so the restricted network
    /// that appears ends it, and nothing more is asked of the server.
    @Test(arguments: [false, true])
    func aWiFiOnlyCoverStopsWhenThePathBecomesRestricted(lowData: Bool) async throws {
        let (access, network, root) = try access(images: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try await LoopbackHTTPServer.start { _ in nil }
        defer { server.stop() }
        let url = URL(string: "/cover", relativeTo: server.url)!.absoluteURL
        let load = Task { try await access.load(url) }
        defer { load.cancel() }
        try await waitForRequest(server)
        network.update(Self.restricted(lowData: lowData))
        try? server.respond(toPath: "/cover", with: .init(headers: ["Content-Type": "image/jpeg"], body: Data(count: Self.picture)))
        do {
            let (data, _) = try await load.value
            Issue.record("a Wi-Fi-only cover took \(data.count) bytes after the network became restricted (Low Data: \(lowData))")
        } catch {}
        #expect(server.requests.count == 1, "no request after the network became restricted")
    }

    /// "Cover images" allowed on mobile: the cover is asked again under the restricted network's budget, so a picture
    /// over it waits for an unrestricted network instead of arriving whole over mobile data.
    @Test(arguments: [false, true])
    func aCoverAdmittedOnWiFiKeepsTheRestrictedBudgetWhenThePathChanges(lowData: Bool) async throws {
        let (access, network, root) = try access(images: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let served = Mutex(0)
        let server = try await LoopbackHTTPServer.start { _ in
            let index = served.withLock { value in defer { value += 1 }; return value }
            return index == 0 ? nil : .init(headers: ["Content-Type": "image/jpeg"], body: Data(count: Self.picture))
        }
        defer { server.stop() }
        let url = URL(string: "/cover", relativeTo: server.url)!.absoluteURL
        let load = Task { try await access.load(url) }
        defer { load.cancel() }
        try await waitForRequest(server)
        network.update(Self.restricted(lowData: lowData))
        try? server.respond(toPath: "/cover", with: .init(headers: ["Content-Type": "image/jpeg"], body: Data(count: Self.picture)))
        do {
            let (data, _) = try await load.value
            Issue.record("a \(data.count)-byte cover arrived whole after the network became restricted (Low Data: \(lowData))")
        } catch let tooLarge as ArtworkTooLarge {
            #expect(tooLarge.restricted, "over the restricted budget: it waits for an unrestricted network")
        } catch {
            Issue.record("expected the restricted budget to refuse it, got \(error)")
        }
    }

    // MARK: Chapter pictures inside a streamed episode

    private nonisolated static let chapterPicture = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) })
    private nonisolated static let chapterMedia = Data(count: 1000) + chapterPicture
    private nonisolated static let chapterReference = EmbeddedChapterImage(offset: 1000, length: chapterPicture.count)

    private static func locked(_ request: URLRequest) -> Bool {
        !request.allowsExpensiveNetworkAccess && !request.allowsConstrainedNetworkAccess
    }
    private static func open(_ request: URLRequest) -> Bool {
        request.allowsExpensiveNetworkAccess && request.allowsConstrainedNetworkAccess
    }

    /// A chapter picture is read under its picture admission, as covers are: admitted on Wi-Fi, every request it sends
    /// (a redirect hop too) may use neither an expensive nor a Low Data network; admitted on a restricted network with
    /// "Cover images" allowed there, it may.
    @Test func aChapterPictureRequestCarriesItsAdmissionsNetworkConstraint() async throws {
        let (access, network, root) = try access(images: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let proxy = try await LoopbackHTTPServer.start { request in
            switch URL(string: request.path)?.path {
            case "/start.mp3": return .init(status: 302, headers: ["Location": "/final.mp3"], body: Data())
            case "/final.mp3": return .init(headers: ["Content-Type": "audio/mpeg"], body: Self.chapterMedia)
            default: return .init(status: 404, body: Data())
            }
        }
        defer { proxy.stop() }
        let sent = SentRequests()
        let reader = RemoteChapterMediaReader(proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!)) {
            RecordingTransport(inner: try URLSessionFeedTransport(proxy: $0), sent: sent)
        }
        let url = URL(string: "http://chapter-media.invalid/start.mp3")!
        #expect(try await access.admitted { try await reader.artwork(Self.chapterReference, url: url, allowance: $0) } == Self.chapterPicture)
        let onWiFi = sent.take()
        #expect(onWiFi.count == 2 && onWiFi.allSatisfy(Self.locked), "admitted on Wi-Fi: held to it")
        network.update(Self.restricted(lowData: false))
        #expect(try await access.admitted { try await reader.artwork(Self.chapterReference, url: url, allowance: $0) } == Self.chapterPicture)
        let onCellular = sent.take()
        #expect(onCellular.count == 2 && onCellular.allSatisfy(Self.open), "admitted on the restricted network it uses")
    }

    /// A chapter picture's read held on Wi-Fi when a restricted network appears ends there; with "Cover images" off for
    /// mobile updates nothing more is asked, and with them allowed it is asked again under the restricted network's
    /// admission (its request may use that network) and arrives.
    @Test(arguments: [false, true])
    func aHeldChapterPictureReadEndsWhenThePathBecomesRestricted(images: Bool) async throws {
        let (access, network, root) = try access(images: images)
        defer { try? FileManager.default.removeItem(at: root) }
        let served = Mutex(0)
        let proxy = try await LoopbackHTTPServer.start { _ in
            let index = served.withLock { value in defer { value += 1 }; return value }
            return index == 0 ? nil : .init(headers: ["Content-Type": "audio/mpeg"], body: Self.chapterMedia)
        }
        defer { proxy.stop() }
        let sent = SentRequests()
        let reader = RemoteChapterMediaReader(proxy: .init(kind: .http, host: "127.0.0.1", port: proxy.url.port!)) {
            RecordingTransport(inner: try URLSessionFeedTransport(proxy: $0), sent: sent)
        }
        let url = URL(string: "http://chapter-media.invalid/held.mp3")!
        let read = Task { try await access.admitted { try await reader.artwork(Self.chapterReference, url: url, allowance: $0) } }
        defer { read.cancel() }
        try await waitForRequest(proxy)
        network.update(Self.restricted(lowData: false))
        let result = try await read.value
        try? proxy.respond(toPath: url.absoluteString, with: .init(headers: ["Content-Type": "audio/mpeg"], body: Self.chapterMedia))
        let requests = sent.take()
        #expect(requests.first.map(Self.locked) == true, "the held request was locked to Wi-Fi")
        if images {
            #expect(result == Self.chapterPicture)
            #expect(requests.count == 2 && requests.last.map(Self.open) == true)
        } else {
            #expect(result == nil)
            #expect(requests.count == 1 && proxy.requests.count == 1, "no request after the network became restricted")
        }
    }
}

/// The requests a reader gives its proxy client, after the redirect rules.
private final class SentRequests: Sendable {
    private let requests = Mutex<[URLRequest]>([])
    func append(_ request: URLRequest) { requests.withLock { $0.append(request) } }
    func take() -> [URLRequest] { requests.withLock { value in defer { value = [] }; return value } }
}

private struct RecordingTransport: FeedHTTPTransport {
    let inner: any FeedHTTPTransport
    let sent: SentRequests
    func requestScope() throws -> any FeedHTTPTransport { RecordingTransport(inner: try inner.requestScope(), sent: sent) }
    func send(_ request: URLRequest) async throws -> FeedHTTPResponse {
        sent.append(request); return try await inner.send(request)
    }
    func send(_ request: URLRequest, bodyLimit: Int) async throws -> FeedHTTPResponse {
        sent.append(request); return try await inner.send(request, bodyLimit: bodyLimit)
    }
    func send(_ request: URLRequest, bodyLimit: Int, completeAfter: @escaping @Sendable (Int) -> Int?) async throws -> FeedHTTPResponse {
        sent.append(request); return try await inner.send(request, bodyLimit: bodyLimit, completeAfter: completeAfter)
    }
    func send(_ request: URLRequest, budget: FeedTransferBudget, completeAfter: (@Sendable (Int) -> Int?)?) async throws -> FeedHTTPResponse {
        sent.append(request); return try await inner.send(request, budget: budget, completeAfter: completeAfter)
    }
}
