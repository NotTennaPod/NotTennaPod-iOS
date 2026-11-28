import Foundation

/// The sort of the Inbox, Episodes (All episodes) and Favorites lists. Each screen sorts on one column
/// (`FeedItemSortQuery`); equal keys keep the order SQLite's plan yields, reproduced by `EpisodeListSpec`.
public enum EpisodeListSort: Int, Codable, CaseIterable, Sendable {
    case dateOldest = 1, dateNewest = 2, durationShortest = 5, durationLongest = 6

    /// Source default `DATE_NEW_OLD` (`UserPreferences`); unknown stored codes also fall back to it,
    /// where Android shows an empty list and crashes on Sort (not copied).
    public static let standard = Self.dateNewest
    public static func stored(_ code: Int?) -> Self { code.flatMap(Self.init(rawValue:)) ?? .standard }

    /// `ItemSortDialog` rows kept by the Inbox and Episodes dialogs, in grid order.
    public enum Row: String, CaseIterable, Sendable {
        case duration, date
        public var titleKey: String { rawValue }
        /// Tapping an inactive row selects its default direction.
        public var defaultOrder: EpisodeListSort { self == .duration ? .durationShortest : .dateNewest }
    }
    public var row: Row { self == .dateOldest || self == .dateNewest ? .date : .duration }
    public var ascending: Bool { self == .dateOldest || self == .durationShortest }
    /// Tapping the active row flips its direction; an inactive row selects its default.
    public func selecting(_ row: Row) -> Self {
        guard row == self.row else { return row.defaultOrder }
        switch self {
        case .dateOldest: return .dateNewest
        case .dateNewest: return .dateOldest
        case .durationShortest: return .durationLongest
        case .durationLongest: return .durationShortest
        }
    }
}

public struct EpisodeListPreferences: Codable, Equatable, Sendable {
    /// `prefInboxSortedOrder` and `prefEpisodesSort` (Favorites follows the Episodes sort).
    public var inboxSort: Int?
    public var episodesSort: Int?
    /// `PrefNewEpisodesFragment.prefDoNotPromptRemovalAllFromInbox`.
    public var doNotPromptRemoveAllFromInbox = false
    public init() {}
    public var inbox: EpisodeListSort { .stored(inboxSort) }
    public var episodes: EpisodeListSort { .stored(episodesSort) }
}

@MainActor public final class EpisodeListPreferenceStore {
    public private(set) var value: EpisodeListPreferences
    private let file: URL
    /// Damaged content starts from the defaults, as always; a file that cannot be read now (before the first unlock) is
    /// thrown, so its defaults never replace the saved sorts at the next change.
    public init(file: URL) throws {
        self.file = file
        value = try SavedState.contents(of: file)
            .map { (try? JSONDecoder().decode(EpisodeListPreferences.self, from: $0)) ?? .init() } ?? .init()
    }
    public func update(_ change: (inout EpisodeListPreferences) -> Void) throws {
        var next = value; change(&next)
        guard next != value else { return }
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        value = next
    }
}
