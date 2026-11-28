import Foundation

/// A picture larger than the limit for the network it was asked for on (`MobileImageAccess`).
public struct ArtworkTooLarge: Error, Sendable {
    /// Over the restricted-network limit: it may load on an unrestricted network, so it waits for one.
    public let restricted: Bool
    public init(restricted: Bool) { self.restricted = restricted }
}

/// Restricted connections may use an already cached cover without starting a request.
@MainActor public final class MobileImageAccess {
    /// On a restricted network (cellular, a hotspot, Low Data Mode) a picture larger than this waits for Wi-Fi: Android
    /// downloads it, but a few podcasts publish 7–40 MB pictures, a surprise mobile-data cost for one cover.
    public nonisolated static let restrictedByteLimit = AuxiliaryNetworkAdmission.restrictedByteLimit
    /// No picture larger than this is held in memory on any network.
    public nonisolated static let byteLimit = AuxiliaryNetworkAdmission.pictureByteLimit
    /// A picture read outside an admission (a downloaded or folder file's): the largest picture, no network lock.
    public nonisolated static let unlockedAllowance = AuxiliaryNetworkAdmission.Allowance(bytes: byteLimit, restricted: false,
                                                                                          pathLocked: false)

    private let network: DownloadNetworkMonitor
    /// "Cover images" and the network, as for every auxiliary fetch (`AuxiliaryNetworkAdmission.Use.pictures`).
    private let admission: AuxiliaryNetworkAdmission
    private let proxyConfiguration: (@Sendable () -> PodcastProxy)?
    private let cache: URLCache
    private var proxyTransport: RedirectingProxyTransport?
    /// Without `proxyConfiguration` pictures use a direct connection, through the same bounded client.
    public init(preferences: MobileNetworkPreferenceStore, network: DownloadNetworkMonitor = .shared,
                proxyConfiguration: (@Sendable () -> PodcastProxy)? = nil, cache: URLCache = .shared) {
        self.network = network
        admission = AuxiliaryNetworkAdmission(network: network, preferences: preferences)
        self.proxyConfiguration = proxyConfiguration; self.cache = cache
    }

    /// The most bytes a picture may have on the current network, and whether that network is restricted.
    public func byteLimit() async throws -> (bytes: Int, restricted: Bool) {
        let restricted = try await network.observedState().restricted
        return (restricted ? Self.restrictedByteLimit : Self.byteLimit, restricted)
    }

    /// Runs `fetch` with the byte budget of the network it runs on (and whether that network is restricted), or returns
    /// nil without running it when no picture may be fetched now ("Cover images" off for mobile updates on a restricted
    /// network). On an unrestricted network it runs locked to that network: when a metered or Low Data network appears
    /// it ends, and it is asked again under that network's rules (at most twice more; each needs another change).
    public func admitted<Value: Sendable>(_ fetch: @escaping @Sendable (AuxiliaryNetworkAdmission.Allowance) async throws -> Value)
        async throws -> Value? {
        var attempts = 0
        while true {
            guard let allowance = try await admission.allowance(.pictures) else { return nil }
            do { return try await admission.perform(allowance) { try await fetch(allowance) } }
            catch is DownloadNetworkInterruption {
                attempts += 1
                guard attempts < 3 else { throw DownloadNetworkInterruption.constraintsChanged }
                try Task.checkCancellation()
            }
        }
    }

    /// Returns once the network is unrestricted (Wi-Fi or Ethernet without Low Data Mode).
    public func waitUntilUnrestricted() async throws {
        let changes = network.changes()
        if network.current.map({ !$0.restricted }) == true { return }
        for await state in changes where !state.restricted { return }
        throw CancellationError()
    }

    /// The picture at `url`; `ArtworkTooLarge` once more bytes than its network's limit arrive, counted on the body
    /// as received (a declared length over the limit stops before the body). When no picture may be fetched now, only
    /// a cached copy is returned.
    public func load(_ url: URL) async throws -> (Data, URLResponse) {
        // The source artwork factory owns a separate retained newBuilder
        // client. Shared-client reinit must not replace it or its cache.
        if proxyTransport == nil {
            proxyTransport = RedirectingProxyTransport(transport: try URLSessionFeedTransport(proxy: proxyConfiguration?() ?? .init(), cache: cache))
        }
        let transport = proxyTransport!
        if let loaded = try await admitted({ allowance in
            var request = URLRequest(url: url)
            allowance.constrain(&request)
            return try await Self.send(request, transport: transport, bytes: allowance.bytes, restricted: allowance.restricted)
        }) { return loaded }
        var cached = URLRequest(url: url)
        cached.cachePolicy = .returnCacheDataDontLoad
        return try await Self.send(cached, transport: transport, bytes: Self.restrictedByteLimit, restricted: true)
    }

    private nonisolated static func send(_ request: URLRequest, transport: RedirectingProxyTransport, bytes: Int,
                                         restricted: Bool) async throws -> (Data, URLResponse) {
        do {
            let response = try await transport.send(request, bodyLimit: bytes)
            guard let native = HTTPURLResponse(url: response.url, statusCode: response.status, httpVersion: nil, headerFields: response.headers) else {
                throw URLError(.badServerResponse)
            }
            return (response.body, native)
        } catch is FeedBodyLimitExceeded {
            throw ArtworkTooLarge(restricted: restricted)
        }
    }
}
