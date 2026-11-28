import Foundation
import Testing
@testable import NotTennaPodCore

struct EpisodeDuplicateMatcherTests {
    /// The matcher is Android's unmodified Java one, and so is the pool, except where the equal-title rule refuses a
    /// pair: a GUID-less item identified by its title whose enclosure differs from the first stored item's
    /// (EqualTitleEpisodesTests). There the identity lookup goes on to the next item with that title, the second one itself
    /// in these two-item pools; 27 of the 6,906 fixtures are such pairs.
    @Test func matchesJavaMatcherAndPoolButNeverMatchesTitlesAcrossEnclosures() throws {
        struct Input: Decodable {
            struct Media: Decodable {
                var url: String?
                var duration: Int32
                var mime: String?
            }
            var identifier: String?
            var title: String?
            var date: Int64?
            var media: Media?

            var episode: ParsedEpisode {
                ParsedEpisode(identifier: identifier, title: title,
                              publicationDate: date.map { Date(timeIntervalSince1970: Double($0) / 1_000) },
                              media: media.map { ParsedMedia(url: $0.url, size: 0, mimeType: $0.mime,
                                                            durationMilliseconds: $0.duration) })
            }
        }
        struct Fixture: Decodable {
            var first: Input
            var second: Input
            var zone: String
            var expected: Bool
            var guess: Int64
            var find: Int64
        }
        let url = try #require(Bundle.module.url(forResource: "duplicates-java", withExtension: "json",
                                                subdirectory: "Fixtures"))
        let fixtures = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: url))
        #expect(fixtures.count == 6_906)
        var refused = 0
        for (index, fixture) in fixtures.enumerated() {
            let zone = try #require(TimeZone(identifier: fixture.zone))
            let first = fixture.first.episode
            let second = fixture.second.episode
            #expect(EpisodeDuplicateMatcher.seemDuplicates(first, second, timeZone: zone) == fixture.expected,
                    "Java fixture \(index), zone \(fixture.zone)")
            let pool = EpisodeDuplicatePool([
                RefreshEpisode(LibraryEpisode(id: 0, details: first)),
                RefreshEpisode(LibraryEpisode(id: 1, details: second))
            ], timeZone: zone)
            #expect((pool.guess(second)?.value.id ?? -1) == fixture.guess, "Java pool guess fixture \(index)")
            let titleIdentified = (second.identifier ?? "").isEmpty && !(second.title ?? "").isEmpty
            let differentEnclosures = titleIdentified && !(first.media?.url ?? "").isEmpty && !(second.media?.url ?? "").isEmpty
                && !(first.media?.url ?? "").utf16.elementsEqual((second.media?.url ?? "").utf16)
            let find = fixture.find == 0 && differentEnclosures ? 1 : fixture.find
            if find != fixture.find { refused += 1 }
            #expect((pool.findByID(second)?.value.id ?? -1) == find, "Java pool ID fixture \(index)")
        }
        #expect(refused == 27)
    }

    @Test func identifyingValueUsesActualSourcePrecedenceIncludingEmptyMediaURL() {
        var episode = ParsedEpisode(identifier: "id", title: "title", link: "link",
                                    media: ParsedMedia(url: "media", size: 0, mimeType: nil))
        #expect(EpisodeDuplicateMatcher.identifyingValue(episode) == "id")
        episode.identifier = ""
        #expect(EpisodeDuplicateMatcher.identifyingValue(episode) == "title")
        episode.title = ""
        #expect(EpisodeDuplicateMatcher.identifyingValue(episode) == "media")
        episode.media?.url = ""
        #expect(EpisodeDuplicateMatcher.identifyingValue(episode) == "")
        episode.media?.url = nil
        #expect(EpisodeDuplicateMatcher.identifyingValue(episode) == "link")
        episode.link = nil
        #expect(EpisodeDuplicateMatcher.identifyingValue(episode) == nil)
    }

    @Test func matchingDoesNotApplySwiftCanonicalUnicodeEquality() {
        let first = ParsedEpisode(identifier: "é")
        let second = ParsedEpisode(identifier: "e\u{301}")
        #expect(!EpisodeDuplicateMatcher.seemDuplicates(first, second))
        let pool = EpisodeDuplicatePool([RefreshEpisode(LibraryEpisode(id: 7, details: first))], timeZone: .gmt)
        #expect(pool.findByID(second) == nil)
    }

    @Test func poolRetainsOriginalKeysButObservesUpdatedObjectValues() {
        let node = RefreshEpisode(LibraryEpisode(id: 1, details: ParsedEpisode(identifier: "old", title: "Title")))
        let pool = EpisodeDuplicatePool([node], timeZone: .gmt)
        node.value.details.identifier = "new"
        #expect(pool.findByID(ParsedEpisode(identifier: "old")) === node)
        #expect(pool.findByID(ParsedEpisode(identifier: "new")) == nil)
        #expect(pool.guess(ParsedEpisode(identifier: "new", title: "Title")) === node)
    }
    private static func bulletin(_ index: Int?, identifier: String? = nil) -> ParsedEpisode {
        ParsedEpisode(identifier: identifier, title: "Bulletin", publicationDate: Date(timeIntervalSince1970: 1_699_990_000),
                      media: index.map { ParsedMedia(url: "https://example.test/\($0)", size: 0, mimeType: "audio/mpeg",
                                                     durationMilliseconds: 30_000) })
    }

    /// Many GUID-less episodes with one title and different enclosures (a rolling "bulletin"): each lookup looks at a
    /// bounded number of candidates, both for the stored rows (each finds its own) and for new ones on the growing pool
    /// (neither lookup matches, and the guess computes no heuristic for a pair the rule refuses). A search that started
    /// over for every lookup would look at about n²/2.
    @Test func manyEnclosuresWithOneTitleCostBoundedLookups() {
        let count = 3_000
        let stored = (0..<count).map { RefreshEpisode(LibraryEpisode(id: Int64($0), details: Self.bulletin($0))) }
        let pool = EpisodeDuplicatePool(stored, timeZone: .gmt)
        var wrong = 0
        for index in 0..<count where pool.findByID(Self.bulletin(index)) !== stored[index] { wrong += 1 }
        for index in count..<(2 * count) {
            let item = Self.bulletin(index)
            if pool.findByID(item) != nil || pool.guess(item) != nil { wrong += 1 }
            pool.add(RefreshEpisode(LibraryEpisode(id: Int64(index), details: item)))
        }
        #expect(wrong == 0)
        #expect(pool.candidatesExamined <= 2 * count)
        // An item without an enclosure still takes the first episode with the title, as Android's lookup does.
        #expect(pool.findByID(Self.bulletin(nil)) === stored[0])
    }

    /// The rule looks at an episode's current enclosure: a text-only episode that gained an enclosure during a merge
    /// is refused to an item with another enclosure, and still found by one with the same.
    @Test func anEnclosureGainedDuringAMergeIsTheOneTheRuleSees() {
        let row = RefreshEpisode(LibraryEpisode(id: 1, details: Self.bulletin(nil)))
        let pool = EpisodeDuplicatePool([row], timeZone: .gmt)
        #expect(pool.findByID(Self.bulletin(1)) === row)
        row.value.update(from: Self.bulletin(1))
        #expect(row.value.details.media?.url == "https://example.test/1")
        #expect(pool.findByID(Self.bulletin(2)) == nil)
        #expect(pool.guess(Self.bulletin(2)) == nil)
        #expect(pool.findByID(Self.bulletin(1)) === row)
        #expect(pool.guess(Self.bulletin(1)) === row)
        // A GUID moves an enclosure as Android does; the moved enclosure is the one the rule then sees.
        row.value.update(from: Self.bulletin(3, identifier: "g"))
        #expect(pool.findByID(Self.bulletin(1)) == nil)
        #expect(pool.guess(Self.bulletin(3)) === row)
    }
}
