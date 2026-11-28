import Foundation

/// Source `HomeFragment` sections (`arrays.xml:249–255` default order).
public enum HomeSection: String, CaseIterable, Sendable {
    case queue = "QueueSection", inbox = "InboxSection", surprise = "EpisodesSurpriseSection"
    case classics = "SubscriptionsSection", downloads = "DownloadsSection"

    public var titleKey: String {
        switch self {
        case .queue: "home_continue_title"
        case .inbox: "home_new_title"
        case .surprise: "home_surprise_title"
        case .classics: "home_classics_title"
        case .downloads: "home_downloads_title"
        }
    }
}

/// `HomePreferences` (`PrefHomeFragment`): two comma-joined tag strings, default "".
public struct HomeSectionPreferences: Codable, Equatable, Sendable {
    /// `PrefHomeSectionsString`: hidden tags.
    public var hidden: String = ""
    /// `PrefHomeSectionOrder`: ordered tags.
    public var order: String = ""
    public init(hidden: String = "", order: String = "") { self.hidden = hidden; self.order = order }

    /// `getSortedSectionTags`: stable sort of the known tags by their index in `order` (absent →
    /// after the listed ones, in default order), then remove hidden. Unknown tags never appear.
    public var sections: [HomeSection] {
        let order = TextUtils.split(self.order), hidden = Set(TextUtils.split(self.hidden))
        return HomeSection.allCases.enumerated().sorted { lhs, rhs in
            let left = order.firstIndex(of: lhs.element.rawValue) ?? .max, right = order.firstIndex(of: rhs.element.rawValue) ?? .max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element).filter { !hidden.contains($0.rawValue) }
    }

    /// The Configure dialog's rows: shown sections in order, then the stored hidden list (known tags;
    /// decision: unknown stored tags are kept in storage but not shown as blank rows).
    public var dialogHidden: [HomeSection] { TextUtils.split(hidden).compactMap(HomeSection.init(rawValue:)) }

    /// Dialog OK: order = every section in dialog order (shown, then hidden); hidden = those after "Hidden".
    public static func confirmed(shown: [HomeSection], hidden: [HomeSection]) -> Self {
        .init(hidden: hidden.map(\.rawValue).joined(separator: ","), order: (shown + hidden).map(\.rawValue).joined(separator: ","))
    }
}

@MainActor public final class HomeSectionPreferenceStore {
    public private(set) var value: HomeSectionPreferences
    private let file: URL
    public init(file: URL) throws {
        self.file = file
        // Damaged content starts from the defaults, as always; a file that cannot be read now is not replaced.
        value = try SavedState.contents(of: file).map { (try? JSONDecoder().decode(HomeSectionPreferences.self, from: $0)) ?? .init() }
            ?? .init()
    }
    public func update(_ next: HomeSectionPreferences) throws {
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        value = next
    }
}

/// The source queries Home reads apart from its kept sections (`HomeScreenModel`: Continue, Inbox and Get surprised).
public enum HomeSectionQueries {
    /// Badge text: "99+" at 100 or more (`InboxSection.java:131–136`).
    public static func badge(_ total: Int) -> String { total >= 100 ? "99+" : "\(total)" }

    /// `getStatistics(countAll, now − 3·365 d, max).feedTime` sorted by played seconds (stable over feed
    /// id), then the first 8 subscribed (archived skipped after ranking).
    public static func classics(_ feeds: [LibraryFeed], units: [Int64: [LibraryStatisticsUnit]] = [:], includeMarkedAsPlayed: Bool,
                                now: Date, limit: Int = 8) throws -> [LibraryFeed] {
        let from = Int64((now.timeIntervalSince1970 * 1000).rounded()) - 3 * 365 * 24 * 3600 * 1000
        let statistics = try LibraryStatistics(feeds: feeds, units: units, includeMarkedAsPlayed: includeMarkedAsPlayed, timeFrom: from, timeTo: .max, now: now)
        let byID = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id, $0) })
        let ranked = statistics.feeds.enumerated().sorted { lhs, rhs in
            lhs.element.playedSeconds == rhs.element.playedSeconds ? lhs.offset < rhs.offset : lhs.element.playedSeconds > rhs.element.playedSeconds
        }
        return Array(ranked.compactMap { byID[$0.element.feedID] }.filter { $0.subscriptionState == .subscribed }.prefix(limit))
    }

    /// `true` when Home shows the welcome state: no episodes in subscribed feeds.
    public static func showsWelcome(_ feeds: [LibraryFeed]) -> Bool {
        !feeds.contains { $0.subscriptionState == .subscribed && !$0.episodes.isEmpty }
    }
}
