import Foundation

/// Drawer and bottom-navigation counters. Source: `DBReader.getNavDrawerData` (:719-721),
/// `NavListAdapter.bindNavView` (:180-213), `NavDrawerFragment.getFeedCounterSum` (:342-351) and
/// `BottomNavigation.updateBottomNavigationBadgeIfNeeded` (:66-85).
public struct NavigationCounters: Equatable, Sendable {
    /// Queue row: `PodDBAdapter.getQueueSize` (`COUNT(Queue.id)`).
    public var queue: Int
    /// Inbox row and the bottom-navigation Inbox badge: `getTotalEpisodeCount(new FeedItemFilter(NEW))`.
    /// A filter without a feed-state property keeps subscribed feeds only (FeedItemFilterQuery:71-89),
    /// so NEW episodes of archived and not-subscribed (preview) feeds never count.
    public var inbox: Int
    /// Subscriptions row: the sum of every subscribed feed's counter under the counter setting,
    /// whatever the Subscriptions filter hides.
    public var subscriptions: Int

    /// From the counts the screens keep: the queue's length, the Inbox count (`LibraryScreenMirror.inboxCount`) and the
    /// per-feed counters of the drawer's subscription list.
    public init(queueLength: Int, inbox: Int, feedCounters: [Int64: Int]) {
        queue = queueLength
        self.inbox = inbox
        subscriptions = feedCounters.values.reduce(0, +)
    }

    /// The badge number: Material `BadgeDrawable` shows the count up to `maxNumber` 999
    /// (Widget.MaterialComponents.Badge, `m3_badge_max_number`), then "999+"; nothing at 0.
    public static let badgeMaximum = 999
    public static func badgeText(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > badgeMaximum ? "\(badgeMaximum.formatted())+" : count.formatted()
    }
}
