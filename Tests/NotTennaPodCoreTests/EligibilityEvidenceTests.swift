import Foundation
import Testing
@testable import NotTennaPodCore

/// The titles the upgrade reconciliation may identify an episode by, frozen in `Fixtures/Eligibility/selection.json`: of
/// the device vectors' item titles, those in a document that reads the same under every decoding, spelled without
/// markup, references, control or unusual white space. The parity reader reports exactly these.
@Suite struct EligibilityEvidenceTests {
    struct Selection: Decodable {
        struct CorpusTitle: Decodable, Equatable {
            let file: String
            let item: Int
            let title: String
        }
        struct ValueInput: Decodable, Equatable {
            let kind: String
            let index: Int
            let input: String
        }
        var corpus: [CorpusTitle]
        var values: [ValueInput]
    }

    static let file = Bundle.module.url(forResource: "selection", withExtension: "json", subdirectory: "Fixtures/Eligibility")

    /// The parity reader's own eligibility report against the frozen selection: every corpus
    /// document the selection draws on, parsed by the parity reader, and the items it reports eligible
    /// (`ParityItem.titleEligible`), with their titles, are exactly the frozen corpus titles, input ID for input ID; and
    /// its rule-invariance test selects exactly the frozen HTML value inputs.
    @Test func theParityReaderReportsTheFrozenSelection() throws {
        let frozen = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: try #require(Self.file)))
        let files = Set(frozen.corpus.map(\.file)).sorted()
        var reported: [Selection.CorpusTitle] = []
        for file in files {
            let data = try Data(contentsOf: ParityFeedVectorTests.vectors.appendingPathComponent("feeds/" + file))
            // A document the reader refuses reports nothing (and so differs from the selection).
            let feed = try? ParityFeedParser.parse(data, source: ParityFeedVectorTests.corpusSource + file, now: ParityFeedVectorTests.corpusNow)
            for (index, item) in (feed?.items ?? []).enumerated() {
                if item.titleEligible, let title = item.title {
                    reported.append(Selection.CorpusTitle(file: file, item: index, title: title))
                }
            }
        }
        func ordered(_ titles: [Selection.CorpusTitle]) -> [Selection.CorpusTitle] {
            titles.sorted { $0.file != $1.file ? $0.file < $1.file : $0.item < $1.item }
        }
        let expected = ordered(frozen.corpus), actual = ordered(reported)
        #expect(!expected.isEmpty)
        #expect(actual == expected, "\(actual.count) reported, \(expected.count) frozen; reported only: \(actual.filter { !expected.contains($0) }.prefix(10)); frozen only: \(expected.filter { !actual.contains($0) }.prefix(10))")
        var values: [Selection.ValueInput] = []
        for (index, (_, decoded)) in try FeedFetchCharacterizationTests.valueCases().enumerated() {
            guard let entry = decoded, let kind = entry["kind"]?.stringValue, kind == "html_compact" || kind == "html_legacy",
                  let input = entry["input"]?.stringValue, ParityItem.ruleInvariant(input) else { continue }
            values.append(.init(kind: kind, index: index, input: input))
        }
        #expect(values == frozen.values, "\(values.count) value inputs rule-invariant, \(frozen.values.count) frozen")
    }
}
