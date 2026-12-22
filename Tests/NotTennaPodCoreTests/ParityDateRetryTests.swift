import Foundation
import Testing
@testable import NotTennaPodCore

/// DateUtils' weekday retry in linear time: the date is normalized once and each retry is a suffix of it. (Its answers
/// are in the golden corpus.)
struct ParityDateRetryTests {

    /// A date of many "word, " prefixes took quadratic time (a 64 KB pubDate took 11.7 s, as on
    /// Android);
    /// it takes linear time now, with the same answer.
    @Test func manyPrefixesAreLinear() throws {
        let plain = "Sat, 09 Oct 2021 10:00:00 +0000"
        let short = String(repeating: "a, ", count: 2_000) + plain
        let long = String(repeating: "a, ", count: 8_000) + plain
        var answers: [Int64?] = []
        let shortTime = try ParityParseRegressionTests.seconds { answers.append(try ParityDates.parse(short, now: ParityFeedParserTests.now)) }
        let longTime = try ParityParseRegressionTests.seconds { answers.append(try ParityDates.parse(long, now: ParityFeedParserTests.now)) }
        #expect(answers == [1_633_773_600_000, 1_633_773_600_000])
        // 4 times the input: linear takes about 4 times as long, quadratic about 16 times.
        #expect(longTime < 8 * shortTime + 0.5, "\(shortTime) s, then \(longTime) s")
    }
}
