import Foundation
import Testing
@testable import NotTennaPodCore

/// The java.lang.String and android.text.TextUtils rules the app shares (`JavaCompatibility.swift`): feed parsing, discovery
/// and search, automatic download, tags, external entry, the HTML export, the Home sections and the sync contract's GUID
/// identity read them. Expected values are what the JDK and Android give (`String.trim`, `hashCode` and `compareTo` run on a
/// JDK 21; `TextUtils.split` from its source), not the Swift code's.
struct JavaCompatibilityTests {
    /// `Fixtures/JavaHashOrder/java-hash-order.json`, written on a JDK by `JavaHashOrderOracle.java` beside it: the puts, a
    /// default `HashMap<String, Float>`'s key order after them, the order `CombinedSearcher.weightSearchResults` gives the
    /// same URLs, and the regime each step reached (read from the map's own table).
    struct HashOrderOracle: Decodable {
        let checkpoints: [String], puts: [String], iteration: [String], combined: [String]
        static func load() throws -> Self {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/JavaHashOrder/java-hash-order.json")
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        }
    }

    @Test func trimRemovesOnlyCodeUnitsUpToSpaceAtBothEnds() {
        #expect(JavaString.trim("\u{0}\t Title\u{A0} \n") == "Title\u{A0}")
        #expect(JavaString.trim(" \u{1F}x\u{7F}") == "x\u{7F}", "U+007F is above U+0020")
        #expect(JavaString.trim("\u{2028}a\u{2003}") == "\u{2028}a\u{2003}", "Unicode spaces are not Java whitespace for trim")
        #expect(JavaString.trim("\u{A0}abc\u{A0}") == "\u{A0}abc\u{A0}")
        #expect(JavaString.trim("   ") == "" && JavaString.trim("") == "")
    }

    @Test func hashCodeIsJavasOverUTF16CodeUnits() {
        #expect(JavaString.hashCode("") == 0)
        #expect(JavaString.hashCode("Aa") == 2112 && JavaString.hashCode("BB") == 2112)
        #expect(JavaString.hashCode("de.danoeh.antennapod") == 1_790_437_538)
        #expect(JavaString.hashCode("de.danoeh.antennapod.debug") == -1_190_467_065)
        #expect(JavaString.hashCode("\u{1F600}") == 1_772_899, "a surrogate pair hashes as two code units")
        #expect(JavaString.hashCode("https://example.test/feeds/podcast.xml") == 676_080_905, "wraps like a Java int")
    }

    @Test func precedesIsUTF16CodeUnitOrder() {
        // compareTo: U+1F600 is the surrogates D83D DE00, below U+FF5E, although its scalar value is higher.
        #expect(JavaString.precedes("\u{1F600}", "\u{FF5E}") && !JavaString.precedes("\u{FF5E}", "\u{1F600}"))
        #expect(JavaString.precedes("B", "a") && JavaString.precedes("ab", "abc") && !JavaString.precedes("abc", "abc"))
    }

    @Test func textUtilsSplitKeepsEveryFieldOfANonEmptyString() {
        #expect(TextUtils.split("") == [])
        #expect(TextUtils.split("a") == ["a"])
        #expect(TextUtils.split(",") == ["", ""])
        #expect(TextUtils.split("a,,b,") == ["a", "", "b", ""])
    }

    /// A default `java.util.HashMap`'s key order through resizes and tree bins: colliding URLs in one list bin, a ninth and a
    /// tenth doubling the table instead below 64 buckets, an eleventh making the bin a tree, URLs of another hash joining
    /// it, repeated puts, the doubling to 128 splitting the tree into a tree and a list, and more URLs in both.
    @Test func hashMapOrderIsJavasThroughTreeBins() throws {
        let oracle = try HashOrderOracle.load()
        #expect(oracle.checkpoints.contains { $0.contains("capacity 64, the first group's bucket: tree of 11") })
        #expect(oracle.checkpoints.contains { $0.contains("capacity 128, the first group's bucket: tree of 13, the second group's bucket: list of 2") })
        var map = JavaHashOrder(capacity: 16)
        oracle.puts.forEach { map.insert($0) }
        #expect(map.values == oracle.iteration)
    }

    /// A default `java.util.HashMap`'s key order across its first resize (14 keys pass the 12-entry threshold of 16 buckets),
    /// as a JDK 21 iterates it.
    @Test func hashMapOrderFollowsBucketsAcrossAResize() {
        var map = JavaHashOrder(capacity: 16)
        (0..<14).forEach { map.insert("https://e.test/\($0)") }
        #expect(map.values == [9, 8, 7, 6, 5, 13, 12, 11, 10, 4, 3, 2, 1, 0].map { "https://e.test/\($0)" })
    }
}
