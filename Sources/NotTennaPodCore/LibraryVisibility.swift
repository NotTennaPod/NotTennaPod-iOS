import Foundation

/// Which podcasts and episodes the library's reads show (PROTOCOL §6.8, §15.4), one rule for the store, the screens' reader
/// and their library. A podcast is left out while it is pinned for removal (kept at logout, `pinned_feed_removals`, or
/// the server's, `ntp_podcasts.pinned_removal`: the player may still hold one of its episodes) or hidden while its rows
/// change in bounded transactions (`ntp_hidden_feeds`, staging or removing); an episode is left out while it is staged for
/// a unit that has not revealed it (`ntp_hidden_episodes`). Every library has these tables, and a standalone library's
/// server tables are empty, so there the rule leaves out its pinned removals alone. Each source is probed by the row's own
/// key. The player's own reads of its podcast (`playbackFeed`, `playerFeedHeader`) do not apply it.
enum LibraryVisibility {
    /// The podcast whose ID is `column` is shown.
    static func feedShown(_ column: String) -> String {
        "NOT EXISTS (SELECT 1 FROM pinned_feed_removals WHERE feed_id = \(column))"
            + " AND NOT EXISTS (SELECT 1 FROM ntp_hidden_feeds WHERE feed_id = \(column))"
            + " AND NOT EXISTS (SELECT 1 FROM ntp_podcasts p WHERE p.feed_id = \(column) AND p.pinned_removal = 1)"
    }

    /// The episode whose ID is `column` is not staged.
    static func episodeShown(_ column: String) -> String {
        "NOT EXISTS (SELECT 1 FROM ntp_hidden_episodes h WHERE h.episode_id = \(column))"
    }

    /// Whether any episode is staged now, as a column of the statement that reads the feed: with none, `episodeShown` holds
    /// for every row and a feed's episode read leaves it out.
    static let anyEpisodeStaged = "EXISTS (SELECT 1 FROM ntp_hidden_episodes)"

    /// Whether anything of the library is hidden now, in one statement (a read that finds nothing hidden skips the rule).
    static let anythingHidden = "SELECT EXISTS (SELECT 1 FROM pinned_feed_removals) OR EXISTS (SELECT 1 FROM ntp_hidden_feeds)"
        + " OR EXISTS (SELECT 1 FROM ntp_podcasts WHERE pinned_removal = 1) OR EXISTS (SELECT 1 FROM ntp_hidden_episodes)"
}
