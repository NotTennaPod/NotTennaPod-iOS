import Foundation

/// Tags in the order the pinned release presents them: the iteration of the `HashSet`s `FeedPreferences` keeps
/// (`JavaHashOrder`). Tag editing itself remains an array draft.
enum FeedTagOrder {
    static func preferences(_ stored: [String]) -> JavaHashOrder {
        // FeedPreferencesCursor maps an empty persisted tag string to #root.
        let parsed = JavaHashOrder(collection: stored.isEmpty ? [FeedTags.root] : stored)
        var preferences = JavaHashOrder(capacity: 16)
        for name in parsed.values { preferences.insert(name) }
        return preferences
    }
}
