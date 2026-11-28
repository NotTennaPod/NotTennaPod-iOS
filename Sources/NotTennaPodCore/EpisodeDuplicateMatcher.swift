import Foundation

public enum EpisodeDuplicateMatcher {
    public static func canonicalTitle(_ title: String?) -> String {
        guard let title else { return "" }
        return JavaString.trim(title)
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "„", with: "\"")
            .replacingOccurrences(of: "—", with: "-")
    }

    public static func identifyingValue(_ episode: ParsedEpisode) -> String? {
        if let id = episode.identifier, !id.isEmpty { return id }
        if let title = episode.title, !title.isEmpty { return title }
        return episode.media?.url ?? episode.link
    }

    public static func seemDuplicates(_ first: ParsedEpisode, _ second: ParsedEpisode,
                                      timeZone: TimeZone = .current) -> Bool {
        if sameNonempty(first.identifier, second.identifier) { return true }
        guard let lhs = first.media, let rhs = second.media else { return false }
        if sameNonempty(lhs.url, rhs.url) { return true }
        guard sameNonempty(canonicalTitle(first.title), canonicalTitle(second.title)),
              let firstDate = first.publicationDate, let secondDate = second.publicationDate else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "M/d/yy"
        guard formatter.string(from: firstDate) == formatter.string(from: secondDate) else { return false }
        let difference = lhs.durationMilliseconds &- rhs.durationMilliseconds
        let magnitude = difference < 0 ? 0 &- difference : difference
        guard magnitude < 600_000 else { return false }
        guard var firstMIME = lhs.mimeType, var secondMIME = rhs.mimeType else { return true }
        if let firstSlash = firstMIME.firstIndex(of: "/"), let secondSlash = secondMIME.firstIndex(of: "/") {
            firstMIME = String(firstMIME[..<firstSlash])
            secondMIME = String(secondMIME[..<secondSlash])
        }
        return firstMIME.utf16.elementsEqual(secondMIME.utf16)
    }

    private static func sameNonempty(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, !lhs.isEmpty, let rhs, !rhs.isEmpty else { return false }
        return lhs.utf16.elementsEqual(rhs.utf16)
    }
}

/// An episode during a refresh merge. The duplicate pools it was added to index it by its enclosure; a change of the
/// enclosure (a merge's update) moves it in their indexes.
final class RefreshEpisode {
    var value: LibraryEpisode {
        didSet {
            guard !pools.isEmpty,
                  !EpisodeDuplicatePool.enclosureKey(oldValue.details).elementsEqual(EpisodeDuplicatePool.enclosureKey(value.details))
            else { return }
            for pool in pools { pool.pool?.enclosureChanged(self) }
        }
    }
    fileprivate var pools: [WeakPool] = []

    init(_ value: LibraryEpisode) { self.value = value }
}

fileprivate struct WeakPool {
    weak var pool: EpisodeDuplicatePool?
}

/// AntennaPod's duplicate lookups (`FeedDatabaseWriter`: the identity lookup and the guess), with one rule Android does
/// not have: a GUID-less item and an episode whose enclosure URLs are both present and differ are never matched by
/// title-derived evidence, so two different episodes with the same title stay two (Android moves the second one's
/// enclosure onto the first one's row, with its download, played state and position: data loss, not copied). The rule
/// covers the identity lookup when the identifying value is the title, and the guess's title branch; the URL lookup,
/// a GUID, and any pair where one side has no enclosure or both have the same one are Android's.
///
/// Keys are the episodes' values when they were added (Android's maps); the values looked at are the episodes' current
/// ones. A title lookup for an item with an enclosure looks only at the episodes the rule allows (those with no
/// enclosure or with the same one), each set of candidates indexed by the episodes' current enclosure, so many episodes
/// with one title and different enclosures cost no search, and no heuristic is computed for a pair the rule refuses.
final class EpisodeDuplicatePool {
    /// One key's episodes in the order they were added, and their positions by current enclosure (empty for none).
    private struct Candidates {
        var all: [RefreshEpisode] = []
        var byEnclosure: [[UInt16]: [Int]] = [:]

        /// The allowed positions for an enclosure, ascending: those without one and those with the same one, merged.
        func allowed(_ enclosure: [UInt16]) -> [Int] {
            let none = byEnclosure[[]] ?? []
            guard !enclosure.isEmpty, let same = byEnclosure[enclosure], !same.isEmpty else { return none }
            guard !none.isEmpty else { return same }
            var merged: [Int] = []
            merged.reserveCapacity(none.count + same.count)
            var i = 0, j = 0
            while i < none.count || j < same.count {
                if j == same.count || i < none.count && none[i] < same[j] { merged.append(none[i]); i += 1 }
                else { merged.append(same[j]); j += 1 }
            }
            return merged
        }

        /// The first allowed position, without merging.
        func firstAllowed(_ enclosure: [UInt16]) -> Int? {
            let none = byEnclosure[[]]?.first
            guard !enclosure.isEmpty, let same = byEnclosure[enclosure]?.first else { return none }
            return none.map { min($0, same) } ?? same
        }

        mutating func move(_ position: Int, from old: [UInt16], to new: [UInt16]) {
            if var positions = byEnclosure[old], let at = Self.search(positions, position), positions[at] == position {
                positions.remove(at: at)
                byEnclosure[old] = positions.isEmpty ? nil : positions
            }
            var positions = byEnclosure[new] ?? []
            positions.insert(position, at: Self.search(positions, position) ?? positions.count)
            byEnclosure[new] = positions
        }

        /// The first index whose position is at least `position`, or nil past the end.
        private static func search(_ positions: [Int], _ position: Int) -> Int? {
            var low = 0, high = positions.count
            while low < high {
                let mid = (low + high) / 2
                if positions[mid] < position { low = mid + 1 } else { high = mid }
            }
            return low < positions.count ? low : nil
        }
    }

    /// Where an episode was added: its title and identifying-value keys, its positions there, the enclosure it is
    /// indexed by.
    private struct Membership {
        var title: [UInt16]
        var titlePosition: Int
        var identifier: [UInt16]?
        var identifierPosition: Int
        var enclosure: [UInt16]
    }

    private var titles: [[UInt16]: Candidates] = [:]
    private var urls: [[UInt16]: RefreshEpisode] = [:]
    private var identifiers: [[UInt16]: Candidates] = [:]
    private var members: [ObjectIdentifier: [Membership]] = [:]
    let timeZone: TimeZone
    /// The candidates the lookups looked at (an episode compared, or its heuristic computed): their work, for tests.
    private(set) var candidatesExamined = 0

    init(_ episodes: [RefreshEpisode], timeZone: TimeZone) {
        self.timeZone = timeZone
        for episode in episodes { add(episode) }
    }

    func add(_ episode: RefreshEpisode) {
        let details = episode.value.details
        let enclosure = Self.enclosureKey(details)
        let title = Array(EpisodeDuplicateMatcher.canonicalTitle(details.title).utf16)
        let titlePosition = Self.append(episode, enclosure, to: &titles[title, default: Candidates()])
        if let url = details.media?.url, !url.isEmpty, urls[Array(url.utf16)] == nil { urls[Array(url.utf16)] = episode }
        var identifier: [UInt16]?
        var identifierPosition = 0
        if let id = EpisodeDuplicateMatcher.identifyingValue(details) {
            identifier = Array(id.utf16)
            identifierPosition = Self.append(episode, enclosure, to: &identifiers[identifier!, default: Candidates()])
        }
        members[ObjectIdentifier(episode), default: []].append(
            Membership(title: title, titlePosition: titlePosition, identifier: identifier,
                       identifierPosition: identifierPosition, enclosure: enclosure))
        if !episode.pools.contains(where: { $0.pool === self }) { episode.pools.append(WeakPool(pool: self)) }
    }

    /// `skip`: episodes the lookup passes over (the upgrade reconciliation's reserved rows); the first one it allows
    /// otherwise.
    func findByID(_ episode: ParsedEpisode, skip: ((RefreshEpisode) -> Bool)? = nil) -> RefreshEpisode? {
        guard let id = EpisodeDuplicateMatcher.identifyingValue(episode), let candidates = identifiers[Array(id.utf16)] else {
            return nil
        }
        candidatesExamined += 1
        // A title-identified item with an enclosure takes the first episode the rule allows; any other, the first.
        let enclosure = Self.enclosureKey(episode)
        let titled = Self.isTitleIdentified(episode) && !enclosure.isEmpty
        guard let skip else {
            guard titled else { return candidates.all.first }
            return candidates.firstAllowed(enclosure).map { candidates.all[$0] }
        }
        let positions = titled ? candidates.allowed(enclosure) : Array(candidates.all.indices)
        return positions.lazy.map { candidates.all[$0] }.first { !skip($0) }
    }

    func guess(_ episode: ParsedEpisode, skip: ((RefreshEpisode) -> Bool)? = nil) -> RefreshEpisode? {
        // A passed-over URL match leaves the title's.
        if let url = episode.media?.url, !url.isEmpty, let match = urls[Array(url.utf16)], skip?(match) != true { return match }
        guard let candidates = titles[Array(EpisodeDuplicateMatcher.canonicalTitle(episode.title).utf16)] else { return nil }
        // A GUID-less item with an enclosure meets only the episodes the rule allows; any other item, every episode.
        let positions: [Int]
        if (episode.identifier ?? "").isEmpty, !Self.enclosureKey(episode).isEmpty {
            positions = candidates.allowed(Self.enclosureKey(episode))
        } else {
            positions = Array(candidates.all.indices)
        }
        for position in positions {
            let candidate = candidates.all[position]
            if let skip, skip(candidate) { continue }
            candidatesExamined += 1
            if EpisodeDuplicateMatcher.seemDuplicates(candidate.value.details, episode, timeZone: timeZone) { return candidate }
        }
        return nil
    }

    /// An episode's enclosure changed: it moves to its new enclosure's positions in every set it was added to.
    fileprivate func enclosureChanged(_ episode: RefreshEpisode) {
        guard var memberships = members[ObjectIdentifier(episode)] else { return }
        let enclosure = Self.enclosureKey(episode.value.details)
        for index in memberships.indices {
            let old = memberships[index].enclosure
            guard !old.elementsEqual(enclosure) else { continue }
            titles[memberships[index].title]?.move(memberships[index].titlePosition, from: old, to: enclosure)
            if let identifier = memberships[index].identifier {
                identifiers[identifier]?.move(memberships[index].identifierPosition, from: old, to: enclosure)
            }
            memberships[index].enclosure = enclosure
        }
        members[ObjectIdentifier(episode)] = memberships
    }

    private static func append(_ episode: RefreshEpisode, _ enclosure: [UInt16], to candidates: inout Candidates) -> Int {
        let position = candidates.all.count
        candidates.all.append(episode)
        candidates.byEnclosure[enclosure, default: []].append(position)
        return position
    }

    /// An episode's enclosure URL as UTF-16, empty when it has none (or an empty one).
    static func enclosureKey(_ episode: ParsedEpisode) -> [UInt16] {
        Array((episode.media?.url ?? "").utf16)
    }

    /// Whether the item's identifying value is its title: it has no GUID and a title.
    private static func isTitleIdentified(_ episode: ParsedEpisode) -> Bool {
        (episode.identifier ?? "").isEmpty && !(episode.title ?? "").isEmpty
    }
}
