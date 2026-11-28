import Foundation
import Testing
@testable import NotTennaPodCore

/// The evidence behind the upgrade reconciliation's *eligible title*, frozen. A title is eligible when its document is decoding-invariant (UTF-8 by every reading: no
/// BOM or a UTF-8 one, no declared encoding or exactly UTF-8 in any case, valid UTF-8 bytes, no internal general
/// entity declaration) and the title is rule-invariant (no `<`, no `&`, no control, format, private-use, surrogate,
/// unassigned or line/paragraph-separator character, no whitespace but single U+0020 spaces, none leading or trailing).
///
/// The reporter below is this test's own reading, never either parser: it takes each device item title from the device
/// vectors, and selects it only when its document is decoding-invariant, the title is rule-invariant, and the item's raw
/// text holds exactly one unprefixed `title` element whose character data is that title byte for byte (the title's
/// provenance; a namespaced title, a title spelled with a reference or markup, or a second, different title element is
/// recorded as such and not selected). Its selection, with every input ID and output, is frozen in
/// `Fixtures/Eligibility/selection.json` (`NTP_ELIGIBILITY_RECORD=1` rewrites it); the counts are reconciled by
/// provenance there. Every selected title is unchanged on the device, and the parity reader reports exactly the
/// selection.
@Suite struct EligibilityEvidenceTests {
    struct Selection: Codable, Equatable {
        struct CorpusTitle: Codable, Equatable {
            let file: String
            let item: Int
            let title: String
        }
        struct ValueInput: Codable, Equatable {
            let kind: String
            let index: Int
            let input: String
        }
        struct Counts: Codable, Equatable {
            /// Corpus rows the strict decoder refuses (a lone surrogate escape in their text).
            var unreadableRows = 0
            /// Device item titles in successful corpus documents.
            var deviceTitles = 0
            /// Of those, in decoding-invariant documents, by why the others are not.
            var decodingInvariant = 0
            var notDecodingInvariant: [String: Int] = [:]
            /// Of those in decoding-invariant documents, rule-invariant titles, and the rest.
            var ruleInvariant = 0
            /// Of the rule-invariant ones, selected by provenance, and the others by their provenance.
            var selected = 0
            var selectedNonASCII = 0
            var selectedByType: [String: Int] = [:]
            var notSelected: [String: Int] = [:]
        }
        var counts: Counts
        var corpus: [CorpusTitle]
        var values: [ValueInput]
    }

    static let file = Bundle.module.url(forResource: "selection", withExtension: "json", subdirectory: "Fixtures/Eligibility")

    // MARK: The rules

    /// Why a document is not decoding-invariant, or nil when it is.
    static func decodingInvariance(_ data: Data) -> String? {
        var bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        else if bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0x00, 0x00, 0xFE, 0xFF]) { return "bom" }
        // The declaration first (its bytes are ASCII in every encoding this reads), then the bytes, then entities.
        let head = String(decoding: bytes.prefix { $0 != UInt8(ascii: ">") }, as: Unicode.ASCII.self)
        if head.hasPrefix("<?xml"), let match = head.firstMatch(of: /encoding\s*=\s*["']([^"']*)["']/) {
            let name = String(match.1).lowercased()
            if name != "utf-8" { return name.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") == "utf8" ? "alias" : "declaration" }
        }
        guard let text = String(validating: bytes, as: UTF8.self) else { return "malformed" }
        if text.firstMatch(of: /<!ENTITY\s+[^%\s]/) != nil { return "entity" }
        return nil
    }

    /// Whether a title is rule-invariant.
    static func ruleInvariant(_ title: String) -> Bool {
        guard !title.isEmpty, !title.hasPrefix(" "), !title.hasSuffix(" "), !title.contains("  ") else { return false }
        for scalar in title.unicodeScalars {
            if scalar == "<" || scalar == "&" { return false }
            if scalar != " " && scalar.properties.isWhitespace { return false }
            switch scalar.properties.generalCategory {
            case .control, .format, .privateUse, .surrogate, .unassigned, .lineSeparator, .paragraphSeparator: return false
            default: continue
            }
        }
        return true
    }

    /// The raw text of each item (`item` in RSS, `entry` in Atom), in document order.
    static func rawItems(_ text: String, atom: Bool) -> [Substring] {
        let open = atom ? /<entry[\s>]/ : /<item[\s>]/
        let close = atom ? "</entry>" : "</item>"
        var result: [Substring] = [], rest = text[...]
        while let start = rest.firstMatch(of: open) {
            guard let end = rest[start.range.lowerBound...].range(of: close) else { break }
            result.append(rest[start.range.lowerBound..<end.upperBound])
            rest = rest[end.upperBound...]
        }
        return result
    }

    /// The selected title's provenance in an item's raw text: "selected" when exactly one unprefixed `title` element's
    /// character data equals the title; otherwise why not.
    static func provenance(_ title: String, in item: Substring) -> String {
        let contents = item.matches(of: /<title(?:\s[^>]*)?>([^<]*)<\/title>/).map { String($0.1) }
        let equal = contents.filter { $0 == title }.count
        if contents.isEmpty { return item.contains("<title") ? "title with markup or CDATA" : "no unprefixed title" }
        if equal == 0 { return "title spelled otherwise" }
        if equal == 1 && contents.count == 1 { return "selected" }
        return "several title elements"
    }

    /// The reporter: the selection over the shared corpus and the device's HTML value vectors.
    static func report() throws -> Selection {
        let vectors = ContractVectorTests.directory
        var counts = Selection.Counts()
        var corpus: [Selection.CorpusTitle] = []
        for line in try String(contentsOf: vectors.appendingPathComponent("feeds/expected.jsonl"), encoding: .utf8).split(separator: "\n") {
            // A row whose text holds a lone surrogate escape is refused by the strict decoder; its titles are not
            // rule-invariant (a surrogate never is), and it is counted.
            guard let row = try? ContractJSON.decode(String(line)) else { counts.unreadableRows += 1; continue }
            let file = try #require(row["file"]?.stringValue)
            let result = try #require(row["result"])
            guard result["error"] == nil, let items = result["items"]?.arrayValue else { continue }
            let titles = items.compactMap { $0["title"]?.stringValue }
            counts.deviceTitles += titles.count
            let data = try Data(contentsOf: vectors.appendingPathComponent("feeds/" + file))
            if let reason = decodingInvariance(data) { counts.notDecodingInvariant[reason, default: 0] += titles.count; continue }
            counts.decodingInvariant += titles.count
            let text = String(decoding: data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...], as: UTF8.self)
            let atom = result["type"]?.stringValue == "atom"
            let raw = rawItems(text, atom: atom)
            for (index, item) in items.enumerated() {
                guard let title = item["title"]?.stringValue, ruleInvariant(title) else { continue }
                counts.ruleInvariant += 1
                let found = raw.count == items.count ? provenance(title, in: raw[index]) : "items not one to one"
                guard found == "selected" else { counts.notSelected[found, default: 0] += 1; continue }
                counts.selected += 1
                if title.unicodeScalars.contains(where: { !$0.isASCII }) { counts.selectedNonASCII += 1 }
                counts.selectedByType[atom ? "atom" : "rss", default: 0] += 1
                corpus.append(.init(file: file, item: index, title: title))
            }
        }
        var values: [Selection.ValueInput] = []
        for (index, (_, decoded)) in try FeedFetchCharacterizationTests.valueCases().enumerated() {
            guard let entry = decoded, let kind = entry["kind"]?.stringValue, kind == "html_compact" || kind == "html_legacy",
                  let input = entry["input"]?.stringValue, ruleInvariant(input) else { continue }
            values.append(.init(kind: kind, index: index, input: input))
        }
        return Selection(counts: counts, corpus: corpus, values: values)
    }

    // MARK: The frozen selection

    @Test func theReportersSelectionIsFrozen() throws {
        let selection = try Self.report()
        if ProcessInfo.processInfo.environment["NTP_ELIGIBILITY_RECORD"] == "1" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let target = ContractVectorTests.root.appendingPathComponent("Tests/NotTennaPodCoreTests/Fixtures/Eligibility/selection.json")
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (encoder.encode(selection) + Data("\n".utf8)).write(to: target)
            return
        }
        let frozen = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: try #require(Self.file)))
        #expect(selection.counts == frozen.counts)
        #expect(selection.corpus == frozen.corpus, "the selection of corpus titles changed")
        #expect(selection.values == frozen.values, "the selection of value inputs changed")
        // The counts reconcile: every rule-invariant title is selected or named by its provenance.
        let counts = frozen.counts
        #expect(counts.decodingInvariant + counts.notDecodingInvariant.values.reduce(0, +) == counts.deviceTitles)
        #expect(counts.selected + counts.notSelected.values.reduce(0, +) == counts.ruleInvariant)
        #expect(counts.selected == frozen.corpus.count && counts.selectedByType.values.reduce(0, +) == counts.selected)
    }

    /// Every selected title is unchanged on the device (its raw character data is the device's title, by the selection's
    /// own provenance rule, and the device row has it), and every selected value input is unchanged on the device in
    /// its mode.
    @Test func everySelectedTitleIsTheDevices() throws {
        let frozen = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: try #require(Self.file)))
        var rows: [String: ContractJSON] = [:]
        for line in try String(contentsOf: ContractVectorTests.directory.appendingPathComponent("feeds/expected.jsonl"), encoding: .utf8).split(separator: "\n") {
            guard let row = try? ContractJSON.decode(String(line)), let file = row["file"]?.stringValue else { continue }
            rows[file] = row["result"]
        }
        for title in frozen.corpus {
            let items = rows[title.file]?["items"]?.arrayValue ?? []
            let device = items.indices.contains(title.item) ? items[title.item]["title"]?.stringValue : nil
            #expect(device == title.title, "\(title.file) item \(title.item): the device's title")
        }
        let cases = try FeedFetchCharacterizationTests.valueCases().map(\.1)
        for value in frozen.values {
            let entry = cases[value.index]
            #expect(entry?["kind"]?.stringValue == value.kind && entry?["input"]?.stringValue == value.input)
            #expect(entry?["output"]?.stringValue == value.input, "\(value.kind) \(value.index): changed on the device")
        }
    }

    // MARK: Exclusions, each with a clean control

    /// The literal-byte titles (Shift_JIS `81 60`, Big5 `A1 45`, ISO-2022-JP `ESC ( J \ ~ ESC ( B`) and the
    /// BOM, declaration, alias, malformed, replacement and entity exclusions, each beside a clean control that is
    /// decoding-invariant. The upgrade fixtures (`StandaloneParseUpgradeTests`) hold the same bytes in feeds.
    @Test func eachExclusionHasACleanControl() {
        func rss(_ prolog: [UInt8], _ title: [UInt8]) -> Data {
            Data(prolog + Array("<rss version=\"2.0\"><channel><title>T</title><item><title>".utf8) + title + Array("</title></item></channel></rss>".utf8))
        }
        let declaration = Array("<?xml version=\"1.0\"?>".utf8)
        func declared(_ name: String) -> [UInt8] { Array("<?xml version=\"1.0\" encoding=\"\(name)\"?>".utf8) }
        let excluded: [(String, Data, String)] = [
            ("Shift_JIS 81 60", rss(declared("Shift_JIS"), [0x78, 0x81, 0x60, 0x78]), "declaration"),
            ("Big5 A1 45", rss(declared("Big5"), [0x78, 0xA1, 0x45, 0x78]), "declaration"),
            ("ISO-2022-JP", rss(declared("ISO-2022-JP"), [0x78, 0x1B, 0x28, 0x4A, 0x5C, 0x7E, 0x1B, 0x28, 0x42, 0x78]), "declaration"),
            ("UTF-16 BOM", Data([0xFF, 0xFE] + Array("<rss/>".utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }), "bom"),
            ("ISO-8859-1", rss(declared("ISO-8859-1"), Array("Caf".utf8) + [0xE9]), "declaration"),
            ("UTF8 alias", rss(declared("UTF8"), Array("Plain".utf8)), "alias"),
            ("malformed byte", rss(declaration, Array("Plain".utf8) + [0xFF]), "malformed"),
            ("replacement from an overlong sequence", rss(declaration, Array("A".utf8) + [0xC0, 0xAF]), "malformed"),
            ("internal entity", Data(Array("<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY e \"x\">]>".utf8))
                + rss([], Array("Plain".utf8)), "entity"),
        ]
        for (name, data, reason) in excluded { #expect(Self.decodingInvariance(data) == reason, "\(name)") }
        let clean: [(String, Data)] = [
            ("UTF-8 x～x", rss(declaration, Array("x～x".utf8))),
            ("UTF-8 x〜x", rss(declaration, Array("x〜x".utf8))),
            ("UTF-8 BOM", Data([0xEF, 0xBB, 0xBF]) + rss(declaration, Array("Plain".utf8))),
            ("declared UTF-8", rss(declared("UTF-8"), Array("Plain".utf8))),
            ("declared utf-8", rss(declared("utf-8"), Array("Plain".utf8))),
            ("valid U+FFFD", rss(declaration, Array("A\u{FFFD}".utf8))),
            ("parameter entity only", Data(Array("<?xml version=\"1.0\"?><!DOCTYPE rss [<!ENTITY % p \"x\">]>".utf8)) + rss([], Array("Plain".utf8))),
        ]
        for (name, data) in clean { #expect(Self.decodingInvariance(data) == nil, "\(name)") }
        #expect(Self.ruleInvariant("x～x") && Self.ruleInvariant("Plain words") && Self.ruleInvariant("Caf\u{E9} 第7集"))
        for title in ["Tom & Jerry ", "a<b", " lead", "trail ", "two  spaces", "tab\there", "line\nbreak", "zero\u{200B}width",
                      "bom\u{FEFF}", "private\u{E000}", "sep\u{2028}", ""] {
            #expect(!Self.ruleInvariant(title), "\(title.debugDescription)")
        }
    }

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
