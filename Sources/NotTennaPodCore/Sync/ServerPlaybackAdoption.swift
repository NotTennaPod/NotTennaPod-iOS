import Foundation

/// One owner for following the latest listen (§8.7) and applying the selected
/// episode’s position (§8.6). Launch, foreground, sync and pause all wake it.
@MainActor public final class ServerPlaybackAdoption {
    private let store: FeedLibraryStore
    private weak var playback: PlaybackCoordinator?
    private var running: Task<Void, Never>?
    private var again = false

    public init(store: FeedLibraryStore, playback: PlaybackCoordinator) {
        self.store = store
        self.playback = playback
    }

    /// A fresh start can be at zero. A completion or reset there does not
    /// reopen the episode, and this device's own echo never undoes a switch.
    nonisolated fileprivate static func shouldSelect(_ episode: LibraryEpisode, current: Int64?, own: Bool,
                                                     source: String?, position: ServerObservedPosition?) -> Bool {
        guard episode.id != current, !own else { return false }
        if episode.userState.positionMilliseconds > 0 { return true }
        guard let source else { return false }
        return position?.claim == source && position?.provenance == [source]
    }

    /// Tries once now (or once more after the attempt in progress).
    public func attempt() {
        guard running == nil else { again = true; return }
        guard let playback, !playback.playsForSynchronization, !playback.awaitsInterruptionResumption else { return }
        let store = store, interaction = playback.interactionRevision
        running = Task { [weak self] in
            defer {
                self?.running = nil
                if self?.again == true { self?.again = false; self?.attempt() }
            }
            let current = playback.episode?.id
            if let next = try? await store.newListening() {
                try? await playback.adoptRemoteEpisode(from: current, interaction: interaction) { stillPaused in
                    try await store.followListening(next, current: current, stillPaused: stillPaused)
                }
            }
            guard let episodeID = playback.episode?.id else { return }
            // A rebaseline settles the version without moving the player; only an adoption goes through the
            // coordinator's command queue (which checks again that nothing plays).
            switch (try? await store.serverAdoptionCheck(episodeID: episodeID)) ?? .none {
            case .adopt:
                try? await playback.adoptRemotePosition(episodeID: episodeID) { stillPaused in
                    try await store.adoptRemotePosition(episodeID: episodeID, stillPaused: stillPaused)
                }
            case .rebaseline:
                _ = try? await store.noteAdoptionBaseline(episodeID: episodeID)
            case .none:
                break
            }
        }
    }

    /// Returns once the attempt in progress (and any it queued) has finished, for tests.
    func settle() async {
        while let running { await running.value }
    }
}

struct ServerListening: Codable, Equatable, Sendable {
    let time: Int64
    let episode: String
}

extension FeedLibraryStore {
    /// The account's newest normalized listening time. An unexported save or a
    /// listening overlay means the view cannot decide between devices yet.
    func newListening() throws -> ServerListening? {
        guard isServerLibrary else { return nil }
        let indexed = try database.scalar("SELECT count(*) FROM sqlite_master WHERE type = 'index' AND name = 'ntp_latest_listening'") == 1
        guard let row = try database.rows("""
            SELECT id, json_extract(CAST(value AS TEXT), '$.time') AS played
            FROM ntp_records \(indexed ? "INDEXED BY ntp_latest_listening" : "")
            WHERE entity = 'episode' AND field_group = 'last_played'
              AND EXISTS (SELECT 1 FROM ntp_episodes e JOIN ntp_podcasts p ON p.podcast_id = e.podcast_id
                          WHERE e.episode_id = ntp_records.id AND e.merged_into IS NULL AND p.live_generation IS NOT NULL AND p.pinned_removal = 0)
            ORDER BY played DESC, id DESC LIMIT 1
            """).first, let wire = row[0].text, let time = row[1].integer, time > 0 else { return nil }
        if let seen = try transitionState().followed, (time, wire) <= (seen.time, seen.episode) { return nil }
        guard try !hasUnsentListening(), try !positionFenced(wire: wire) else { return nil }
        return .init(time: time, episode: wire)
    }

    /// A projection mark alone can belong to a local folder or a detached episode.
    /// Only a session that can still send listening, or an outstanding fact, delays the follow.
    private func hasUnsentListening() throws -> Bool {
        if try database.scalar("SELECT EXISTS(SELECT 1 FROM ntp_overlays WHERE property = 'last_played')") == 1 { return true }
        let pending = try syncSessions("""
            state != 'pending' AND episode_id IN (SELECT episode_id FROM ntp_local_playback WHERE fields & ? != 0)
            AND NOT EXISTS (SELECT 1 FROM ntp_refused WHERE kind = 'session' AND subject = ntp_sessions.session_id
                            AND disposition IN ('kept', 'ended'))
            """, [.integer(Int64(ServerEpisodeFields.lastPlayed.rawValue))])
        return pending.contains { !$0.startRecorded || !$0.unexported.isEmpty }
    }

    /// Selection alone never runs a switch's completion or a load's queue add.
    /// Only local player records change, together with the settled listening time.
    func followListening(_ next: ServerListening, current: Int64?, stillPaused: @Sendable () -> Bool) throws -> LibraryEpisode? {
        guard try newListening() == next, try playbackSelectionEpisodeID() == current else { return nil }
        let wire = next.episode
        guard let id = try database.rows("""
            SELECT local_id FROM ntp_episodes WHERE episode_id = ?
            """, [.text(wire)]).first?.first?.integer, try hiddenEpisodeIDs([id]).isEmpty,
              let episode = try loadEpisode(id), let media = episode.details.media,
              episode.userState.isDownloaded || !(media.url ?? "").isEmpty,
              try !pendingOwnPositionIntent(id) else { return nil }
        let source = try provenance(entity: "episode", id: wire, groups: ["last_played"]).first
        let own = try source.map { try database.scalar("SELECT EXISTS(SELECT 1 FROM ntp_nodes WHERE node_id = ? AND kind IN ('local','draft'))",
                                                       [.text($0)]) == 1 } ?? false
        let change = try ServerPlaybackAdoption.shouldSelect(episode, current: current, own: own,
                                                             source: source, position: positionVersion(id))
        return try write(.playbackSave, durable: true) {
            if change, let current {
                try closePlaybackLocally(episodeID: current, now: milliseconds(Date()))
            }
            var state = try transitionState()
            state.followed = next
            if change {
                try database.execute("DELETE FROM playback_session WHERE id = 1")
                try database.execute("INSERT OR REPLACE INTO playback_selection VALUES (1, ?)", [.integer(id)])
                state.current = try loadedTransition(id)
            }
            try storeTransitionState(state, journal)
            guard stillPaused() else { throw CancellationError() }
            return change ? episode : nil
        }
    }
}
