import Foundation
import Testing
@testable import NotTennaPodCore

/// The date parser against its golden corpus (Fixtures/ParityDatesGolden.json, 43,705 cases): for each date and clock,
/// the instant the server's feed date parser answers, or null for no date. A quarter of each category's cases runs, and
/// all of a small one's; the cases whose input holds an unpaired surrogate (no Swift string can) go through the UTF-16
/// entry point.
@Suite(.serialized) struct ParityDateGoldenTests {
    struct Corpus: Decodable {
        struct Header: Decodable {
            let count: Int
            let nows: [Int64]
        }

        struct Case: Decodable {
            let category: String
            let input: String?
            let units: [UInt16]?
            let now: Int64
            let expected: Int64?
        }

        let header: Header
        let cases: [Case]
    }

    /// The corpus. JSONDecoder reads now and expected as 64-bit integers, digit for digit (the contract decoder stops
    /// at ±(2^53−1), and these reach ±(2^63−1)).
    static func corpus() throws -> Corpus {
        let data = try Data(contentsOf: ParityParseRegressionTests.fixtures.appendingPathComponent("ParityDatesGolden.json"))
        return try JSONDecoder().decode(Corpus.self, from: data)
    }

    static func describe(_ c: Corpus.Case) -> String {
        let input = c.input.map { String(reflecting: $0) } ?? "units \(c.units ?? [])"
        return "[\(c.category)] \(input.prefix(200)) at \(c.now)"
    }

    @Test func goldenCorpus() throws {
        let corpus = try Self.corpus()
        #expect(corpus.cases.count == 43_705 && corpus.header.count == 43_705)
        // The clocks at the 64-bit limits came through exactly.
        #expect(corpus.header.nows.contains(.max) && corpus.header.nows.contains(.min))
        #expect(corpus.cases.contains { $0.now == .max } && corpus.cases.contains { $0.now == .min })
        #expect(corpus.cases.contains { $0.now == 9_223_372_036_854_774_807 && $0.expected == 1_719_759_600_000 })
        let never = ParityCancellation { false }
        var failures: [String] = []
        for (_, cases) in Dictionary(grouping: corpus.cases, by: \.category) {
            for (number, c) in cases.enumerated() where cases.count < 1_000 || number % 4 == 0 {
                let got = if let input = c.input { try ParityDates.parse(input, now: c.now, cancellation: never) }
                          else { try ParityDates.parse(units: try #require(c.units), now: c.now, cancellation: never) }
                if got != c.expected { failures.append("\(Self.describe(c)): \(ParityParseRegressionTests.optional(got)); expected \(ParityParseRegressionTests.optional(c.expected))") }
            }
        }
        #expect(failures.isEmpty, "\(failures.count) differ:\n\(failures.prefix(30).joined(separator: "\n"))")
    }

}
