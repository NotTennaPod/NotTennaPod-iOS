import Foundation

/// One playback graph owns the factory across item changes and decoder recovery.
/// Local reader selection follows content; remote identification reuses the captured authenticated connection.
@MainActor final class PCMPlaybackFactory {
    private let cacheDirectory: URL
    private let maximumOutputFrames: Int
    private let maximumQueuedBuffers: Int
    /// See `PCMRecoveryFactory.minimumQueuedSeconds`; the application passes `productionQueuedSeconds`.
    private let minimumQueuedSeconds: Double
    private let makeTransport: @MainActor () throws -> any PCMPresentationTransport
    private var cacheResult: Result<SharedStreamingCache, any Error>?
    /// Where streamed items' relays are retired when the app may be suspended.
    private let reclaim: StreamingRelayReclaim

    init(cacheDirectory: URL, maximumOutputFrames: Int = 4096, maximumQueuedBuffers: Int = 4, minimumQueuedSeconds: Double = 0,
         reclaim: StreamingRelayReclaim = .shared,
         makeTransport: @escaping @MainActor () throws -> any PCMPresentationTransport) {
        self.cacheDirectory = cacheDirectory
        self.reclaim = reclaim
        self.maximumOutputFrames = maximumOutputFrames
        self.maximumQueuedBuffers = maximumQueuedBuffers
        self.minimumQueuedSeconds = minimumQueuedSeconds
        self.makeTransport = makeTransport
    }

    /// How an episode at an address plays: the processed path (native readers or FFmpeg), AVPlayer on an HLS
    /// playlist's own address, or AVPlayer through its progressive source (a file the processed path cannot take, or streamed bytes its
    /// identification left undecided). The playlist verdict is identification's, made once.
    enum StreamRoute {
        case processed(PCMRecoveryFactory)
        case nativePlaylist
        case avPlayer
    }

    /// Select from captured bytes and actual tracks. Native elementary audio
    /// retains its proven decoder; container families use typed demux inspection
    /// before choosing audio-only processing or a joined audio/video session.
    func streamRoute(url: URL, proxy: PodcastProxy, credentials: FeedCredentials?, userAgent: String) async throws -> StreamRoute {
        if url.isFileURL { return try await processedLocal(file: LocalAudioBytes(url: url), url: url).map { .processed(configured($0)) } ?? .avPlayer }
        return try await remoteRoute(url: url, proxy: proxy, credentials: credentials, userAgent: userAgent)
    }

    func processedIfSupported(document: LocalPlaybackDocument) async throws -> PCMRecoveryFactory? {
        try await unconfiguredProcessed(document: document).map(configured)
    }

    private func configured(_ factory: PCMRecoveryFactory) -> PCMRecoveryFactory {
        var factory = factory
        factory.minimumQueuedSeconds = minimumQueuedSeconds
        return factory
    }

    private func remoteRoute(url: URL, proxy: PodcastProxy, credentials: FeedCredentials?,
                             userAgent: String) async throws -> StreamRoute {
        let result = cacheResult ?? Result { try SharedStreamingCache(directory: cacheDirectory) }
        cacheResult = result
        let cache = try result.get()
        let remote: PCMRemoteInput
        do { remote = try await PCMRemoteInput.open(url: url, proxy: proxy, credentials: credentials, cache: cache, userAgent: userAgent,
                                                    reclaim: reclaim) }
        catch StreamingAudioTypeError.requiresNativePlaylist { return .nativePlaylist }
        catch StreamingAudioTypeError.unrecognized { return .avPlayer }
        catch PCMRemoteInput.Failure.unidentified { return .avPlayer }
        let format = try? NativeAudioSourceTimeline.Format(remote.format)
        if remote.format == .mp3 || format == .adts || format == .flac {
            return .processed(configured(try PCMRecoveryFactory(remote: remote, url: url, proxy: proxy, credentials: credentials, cache: cache,
                maximumOutputFrames: maximumOutputFrames, maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)))
        }
        let source = FFmpegPlaybackSource(remote: remote, url: url, proxy: proxy, credentials: credentials,
            cache: cache, maximumFrames: maximumOutputFrames)
        // A streamed single-AAC MP4 plays through the source its downloaded copy plays through.
        if format == .mp4 {
            switch try await Self.mp4Route(metadata: source.prepareMediaMetadata(), timeline: remote.makeReadLease()) {
            case .native:
                return .processed(configured(try PCMRecoveryFactory(remote: remote, url: url, proxy: proxy, credentials: credentials, cache: cache,
                    maximumOutputFrames: maximumOutputFrames, maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)))
            case .media(let duration): await source.adoptTimelineDuration(microseconds: duration)
            }
        }
        return .processed(configured(try await processedMedia(source)))
    }

    private func unconfiguredProcessed(document: LocalPlaybackDocument) async throws -> PCMRecoveryFactory? {
        try await processedLocal(file: LocalAudioBytes(document: document),
            url: URL(string: "antennapod-local://\(UUID().uuidString)/media")!)
    }

    private func processedLocal(file: LocalAudioBytes, url: URL) async throws -> PCMRecoveryFactory? {
        let identified: PCMRemoteInput.Format
        do { identified = try await file.identify() }
        catch StreamingAudioTypeError.requiresNativePlaylist { return nil }
        catch StreamingAudioTypeError.unrecognized { return nil }
        catch StreamingAudioTypeError.native { return nil }
        catch PCMRemoteInput.Failure.unidentified { return nil }
        if identified == .mp3 {
            return try PCMRecoveryFactory(mp3Source: NativeMP3PlaybackSource(localURL: url, file: file),
                maximumOutputFrames: maximumOutputFrames, maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)
        }
        let format = try? NativeAudioSourceTimeline.Format(identified)
        if let format, format == .adts || format == .flac || format == .wav {
            let timeline = try await NativeAudioSourceTimeline.read(input: file.lease(), format: format)
            if timeline.supportsNativePacketTimeline {
                return try PCMRecoveryFactory(nativeSource: NativeLocalAudioSource(url: url, maximumFrames: maximumOutputFrames,
                    file: file, format: format), maximumOutputFrames: maximumOutputFrames,
                    maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)
            }
        }
        let source = FFmpegPlaybackSource(file: file, maximumFrames: maximumOutputFrames)
        if format == .mp4 {
            switch try await Self.mp4Route(metadata: source.prepareMediaMetadata(), timeline: file.lease()) {
            case .native:
                return try PCMRecoveryFactory(nativeSource: NativeLocalAudioSource(url: url, maximumFrames: maximumOutputFrames,
                    file: file, format: .mp4), maximumOutputFrames: maximumOutputFrames,
                    maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)
            case .media(let duration): await source.adoptTimelineDuration(microseconds: duration)
            }
        }
        return try await processedMedia(source)
    }

    /// The generalized source carries Media3's duration when the native timeline has it and FFmpeg's may differ.
    private enum MP4Route { case native, media(durationMicroseconds: Int64?) }

    /// Native MP4 is retained only for its proven single-AAC-track contract, downloaded or streamed alike.
    /// Actual video, additional audio choices and fragmented tables use the generalized source; no selected
    /// visual track disappears in an audio route. So does AAC timed in other media ticks than it decodes to
    /// (`NativeMP4SourceTimeline.AudioClock`): the generalized source keeps Media3's container timestamps, so its
    /// positions and seek map, and plays with Media3's duration. An audio track without samples is no playable track.
    private static func mp4Route(metadata: FFmpegMediaMetadata, timeline input: any MediaByteInput) async throws -> MP4Route {
        guard metadata.selectedVideoTrackID == nil, metadata.tracks.filter({ $0.kind == .audio }).count == 1,
              metadata.tracks.first(where: { $0.kind == .audio })?.codec == "aac" else { return .media(durationMicroseconds: nil) }
        let timeline: NativeAudioSourceTimeline
        do { timeline = try await NativeAudioSourceTimeline.read(input: input, format: .mp4) }
        catch is NativeMP4SourceTimeline.Failure { return .media(durationMicroseconds: nil) }
        guard timeline.supportsNativePacketTimeline else { return .media(durationMicroseconds: nil) }
        switch timeline.mp4AudioClock {
        case .empty?: throw PlaybackTrackSelectionError.unsupported
        case .container?: return .media(durationMicroseconds: timeline.durationMicroseconds)
        case .decoded?, nil: return .native
        }
    }

    private func processedMedia(_ source: FFmpegPlaybackSource) async throws -> PCMRecoveryFactory {
        let metadata = try await source.prepareMediaMetadata()
        guard metadata.selectedAudioTrackID != nil || metadata.selectedVideoTrackID != nil,
              !metadata.tracks.contains(where: { $0.kind == .video }) || metadata.selectedVideoTrackID != nil else {
            throw PlaybackTrackSelectionError.unsupported
        }
        if metadata.selectedVideoTrackID == nil,
           metadata.tracks.filter({ $0.kind == .audio }).count == 1,
           let codec = metadata.tracks.first(where: { $0.kind == .audio })?.codec,
           ["vorbis", "opus"].contains(codec),
           metadata.containerName.contains("ogg") || metadata.containerName.contains("matroska") {
            return try PCMRecoveryFactory(bufferedSource: source, maximumOutputFrames: maximumOutputFrames,
                maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)
        }
        return try PCMRecoveryFactory(mediaSource: source, maximumOutputFrames: maximumOutputFrames,
            maximumQueuedBuffers: maximumQueuedBuffers, makeTransport: makeTransport)
    }
}
