import Foundation

/// A transcript load: what can be shown now, whether an asked-for refresh is still owed, and what the network fetch
/// waits for when it could not run (`AuxiliaryNetworkAdmission`). A denial is never a result: nothing is cached for it.
public struct TranscriptLoad: Equatable, Sendable {
    public let transcript: EpisodeTranscript?
    /// A forced refresh that could not run yet; the retry must be forced too.
    public let refreshPending: Bool
    public let deferred: AuxiliaryNetworkAdmission.Wake?
    public init(transcript: EpisodeTranscript?, refreshPending: Bool = false, deferred: AuxiliaryNetworkAdmission.Wake? = nil) {
        self.transcript = transcript; self.refreshPending = refreshPending; self.deferred = deferred
    }
}

/// TranscriptUtils' local sidecar / cached response / forced-network precedence.
/// The shared transport retains configured proxy ownership and redirect behavior. A remote miss is fetched by the
/// rule chapter lists share (`AuxiliaryMetadataFetch`: the admission for small metadata, its byte budget and the
/// session's budget memory).
public actor TranscriptLoader {
    private let fetch: AuxiliaryMetadataFetch
    public nonisolated var admission: AuxiliaryNetworkAdmission { fetch.admission }

    public init(transport: any FeedHTTPTransport, cache: URLCache, userAgent: String, admission: AuxiliaryNetworkAdmission) {
        fetch = AuxiliaryMetadataFetch(transport: transport, cache: cache, userAgent: userAgent, admission: admission)
    }

    /// Tests: every fetch admitted, on the unrestricted budget.
    init(transport: any FeedHTTPTransport, cache: URLCache, userAgent: String) {
        self.init(transport: transport, cache: cache, userAgent: userAgent, admission: .unrestricted)
    }

    /// The transcript, or `AuxiliaryNetworkDenied` when its fetch must wait (`loadTranscript` keeps what can be shown).
    public func load(_ descriptor: FeedTranscript, localMediaPath: String? = nil, forceRefresh: Bool = false) async throws -> EpisodeTranscript {
        let load = try await loadTranscript(descriptor, localMediaPath: localMediaPath, forceRefresh: forceRefresh)
        if let deferred = load.deferred, load.transcript == nil || load.refreshPending { throw AuxiliaryNetworkDenied(wake: deferred) }
        guard let transcript = load.transcript else { throw URLError(.resourceUnavailable) }
        return transcript
    }

    /// The sidecar or cached transcript without a request; otherwise the network, when admitted. A denied forced
    /// refresh keeps showing what was there, with `refreshPending`, and makes no request.
    public func loadTranscript(_ descriptor: FeedTranscript, localMediaPath: String? = nil, forceRefresh: Bool = false) async throws -> TranscriptLoad {
        try Task.checkCancellation()
        let request = try request(descriptor)
        let local = try localText(descriptor, localMediaPath: localMediaPath, request: request)
        if !forceRefresh, let local { return .init(transcript: try TranscriptParser.parse(local, format: descriptor.format)) }
        // What a refresh that cannot run yet keeps showing.
        func held(_ wake: AuxiliaryNetworkAdmission.Wake) throws -> TranscriptLoad {
            .init(transcript: local.flatMap { try? TranscriptParser.parse($0, format: descriptor.format) },
                  refreshPending: forceRefresh, deferred: wake)
        }
        switch try await fetch.fetch(request, key: descriptor.url) {
        case .fetched(let response):
            return .init(transcript: try TranscriptParser.parse(try remoteText(response, for: request), format: descriptor.format))
        case .deferred(let wake): return try held(wake)
        case .refused: throw FeedBodyLimitExceeded()
        }
    }

    /// Download completion stores the original text even when its parser rejects it, under the download's own network
    /// constraint (a Wi-Fi-only download never fetches its transcript over mobile data) and the budget of the network
    /// it runs on. The URL's earlier budget outcomes hold here too, and its own are kept for the transcript screen: a
    /// transcript over the restricted budget waits for an unrestricted network, one over the unrestricted budget is
    /// not fetched again this session. Publication and removal share a lock so a late fetch cannot recreate a deleted sidecar.
    public func storeSidecar(_ descriptor: FeedTranscript, media: URL, constraint: DownloadNetworkConstraint,
                             network: DownloadNetworkMonitor) async throws {
        guard media.isFileURL else { throw FeedLibraryError.invalidLocation }
        let request = try request(descriptor)
        guard case .fetched(let response) = try await fetch.fetch(request, key: descriptor.url, under: constraint, network: network)
        else { throw FeedBodyLimitExceeded() }
        let text = try remoteText(response, for: request)
        try Task.checkCancellation()
        try LibraryMoveLock.withLock {
            guard FileManager.default.fileExists(atPath: media.path) else { throw CocoaError(.fileNoSuchFile) }
            try Data(text.utf8).write(to: URL(fileURLWithPath: media.path + ".transcript"), options: .atomic)
        }
    }

    private func request(_ descriptor: FeedTranscript) throws -> URLRequest {
        guard let request = fetch.request(descriptor.url) else { throw URLError(.badURL) }
        return request
    }

    /// The sidecar beside downloaded media, else a usable cached response.
    private func localText(_ descriptor: FeedTranscript, localMediaPath: String?, request: URLRequest) throws -> String? {
        if let localMediaPath {
            let file = localMediaPath.hasPrefix("file:") ? URL(string: localMediaPath) : URL(fileURLWithPath: localMediaPath)
            if let file, file.isFileURL,
               let text = try? String(contentsOf: URL(fileURLWithPath: file.path + ".transcript"), encoding: .utf8), !text.isEmpty {
                return text
            }
        }
        if let cached = fetch.cached(request), let text = AuxiliaryMetadataFetch.text(cached.body, contentType: cached.contentType),
           text.utf16.count > 1 {
            return text
        }
        return nil
    }

    /// A fetched transcript's text; a successful answer with text is cached. Nothing over the budget is cached.
    private func remoteText(_ response: FeedHTTPResponse, for request: URLRequest) throws -> String {
        guard (200..<300).contains(response.status) else { throw URLError(.badServerResponse) }
        guard let text = AuxiliaryMetadataFetch.text(response.body, contentType: response.header("Content-Type")), !text.isEmpty else {
            throw TranscriptParseError.invalidDocument
        }
        // FORCE_CACHE may reuse a stale cacheable response. no-store remains binding.
        fetch.store(response, for: request)
        return text
    }
}
