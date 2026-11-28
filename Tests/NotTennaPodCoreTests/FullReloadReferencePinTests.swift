import CryptoKit
import Foundation
import Testing

/// The frozen references (`Reference/`) stay as copied: their code is pinned, so they are never edited to suit the code
/// they judge, and they name none of the incremental types. Comments are not pinned; anything that can change what the
/// code means is.
@Suite struct FullReloadReferencePinTests {
    static func reference(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Reference/\(name).swift")
    }
    static let file = reference("FullReloadReference")

    static func code(_ url: URL) throws -> String { ReferenceCode.of(try String(contentsOf: url, encoding: .utf8)) }

    static func digest(_ code: String) -> String {
        SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @Test func theReferenceIsUnchanged() throws {
        #expect(Self.digest(try Self.code(Self.file)) == "977a57f5f8aa00faa8211151b182258ef10f9a73f69aa3da59f5ba47ee4f1c85",
                "the reference's code changed: it must stay the verbatim copy of the full reload it was taken from")
    }

    static let screens = reference("ScreenReference")

    /// The other screens' reference (Home, Subscriptions and the drawer, search), likewise.
    @Test func theScreensReferenceIsUnchanged() throws {
        let code = try Self.code(Self.screens)
        #expect(Self.digest(code) == "7bedac45e69d1c59c7321296b61efd8b2767d52cb45ff9242894761292b58a30",
                "the reference's code changed: it must stay the verbatim copy of the full reload it was taken from")
        for name in ["EpisodeListKeys", "ChunkedOrderedList", "EpisodeListIndex", "LibraryScreenMirror", "HomeScreenModel", "LibrarySearchMatches", "FeedLatestDates", "subscriptionList("] {
            #expect(!code.contains(name), "the reference uses \(name)")
        }
    }

    static let automaticDownload = reference("AutomaticDownloadReference")

    /// Automatic download's whole-library selection, likewise; it names none of the keyed types.
    @Test func theAutomaticDownloadReferenceIsUnchanged() throws {
        let code = try Self.code(Self.automaticDownload)
        #expect(Self.digest(code) == "0ff5b46d3964aadca0a58d9a1392db019751938dba904732e88d0c9bf1884fee",
                "the reference's code changed: it must stay the verbatim copy of the selection it was taken from")
        for name in ["EpisodeListKeys", "Policy.Item", "Policy.Library", "automaticDownloadLibrary", "EpisodeSummary", "downloadedCount",
                     "Matcher", "JavaString"] {
            #expect(!code.contains(name), "the reference uses \(name)")
        }
    }

    /// The scanner does not read bare `/…/` regular expression literals, so a reference may hold a `/` only as spaced
    /// division: anything else fails here rather than letting a `//` inside such a literal pass for a comment.
    @Test func theReferencesHoldOnlyWhatThePinReads() throws {
        for url in [Self.file, Self.screens, Self.automaticDownload] {
            let code = Array(try Self.code(url).unicodeScalars)
            let unread = code.indices.filter { code[$0] == "/" && !($0 > 0 && code[$0 - 1] == " " && $0 + 1 < code.count && code[$0 + 1] == " ") }
            #expect(unread.isEmpty, "\(url.lastPathComponent) has a `/` the pin does not read as division")
        }
    }

    @Test func theReferenceNamesNoIncrementalType() throws {
        let code = try Self.code(Self.file)
        for name in ["EpisodeListKeys", "ChunkedOrderedList", "EpisodeListIndex", "EpisodeListSpec", "LibraryScreenMirror", "LibraryScreenUpdater", "LibraryMirror"] {
            #expect(!code.contains(name), "the reference uses \(name)")
        }
    }

    /// What the pin reads: comments and the amount of space are not pinned; code, line breaks and where there is space are.
    @Test func onlyCodeIsPinned() {
        let source = "let a = f( \"x  // y\", 1 )   // note\n\n/* a /* nested */ note */\n    return \"\\(a ? \"b\" : \"c\")\"  \n"
        #expect(ReferenceCode.of(source) == "let a = f( \"x  // y\", 1 )\nreturn \"\\(a ? \"b\" : \"c\")\"")
        // Comments, indentation, blank lines and trailing or repeated spaces do not count.
        #expect(ReferenceCode.of("/// About it.\nlet a =  f(1)\n\n") == ReferenceCode.of("    let a = f(1) // about it"))
        // Code does.
        #expect(ReferenceCode.of("let a = f(1)") != ReferenceCode.of("let a = f(2)"))
        #expect(ReferenceCode.of("let a = \"x y\"") != ReferenceCode.of("let a = \"x  y\""))
        // A line break or a space can change what Swift reads: `now -1000` stays an initializer, `now\n-1000` ends the
        // statement at `now` and leaves `-1000` unused.
        #expect(ReferenceCode.of("let since = now - 1000 * 3600") != ReferenceCode.of("let since = now\n-1000 * 3600"))
        #expect(ReferenceCode.of("let x = a - b") != ReferenceCode.of("let x = a -b"))
        // A block comment is whitespace, and one with a line break in it is a line break.
        #expect(ReferenceCode.of("a/* c */-b") == ReferenceCode.of("a -b"))
        #expect(ReferenceCode.of("a/* c\n */-b") == ReferenceCode.of("a\n-b"))
        // A carriage return ends a line comment as a line feed does, alone or before one.
        #expect(ReferenceCode.of("f() // c\r        return []\n") == ReferenceCode.of("f()\nreturn []"))
        #expect(ReferenceCode.of("f() // c\r\n        return []\n") == ReferenceCode.of("f()\nreturn []"))
        #expect(ReferenceCode.of("f() // c\r        return []\n") != ReferenceCode.of("f() // c return []"))
        // Comment markers inside literals are not comments: plain, raw and multi-line strings, extended regexes.
        #expect(ReferenceCode.of("let s = \"/*\" + f() + \"*/\"") != ReferenceCode.of("let s = \"/*\" + g() + \"*/\""))
        #expect(ReferenceCode.of("let s = #\"a \"//\" b\"# + f()") == "let s = #\"a \"//\" b\"# + f()")
        #expect(ReferenceCode.of("let s = \"\"\"\n  // x\n  \"\"\"\nf()") == "let s = \"\"\"\n  // x\n  \"\"\"\nf()")
        #expect(ReferenceCode.of("let x = #/a//b/#") != ReferenceCode.of("let x = #/a//c/#"))
        // A raw string's interpolation is code: its comments go, its strings stay.
        #expect(ReferenceCode.of("let s = #\"\\#(f( /* c */ \"x\"))\"#") == "let s = #\"\\#(f( \"x\"))\"#")
    }
}

/// A Swift file's code without its comments: line, doc and (nested) block comments are dropped, string literals are kept
/// as written (interpolated code included), and every line break and every place with space stays, because both can
/// change what Swift reads. Only the amount of space goes: indentation, blank lines and trailing space are dropped, and a
/// run of spaces becomes one. A comment counts as space, or as a line break when it contains one; a line comment ends
/// at a line feed or a carriage return. Extended regular expression literals (`#/…/#`) are kept as written.
enum ReferenceCode {
    static func of(_ source: String) -> String {
        var scanner = Scanner(Array(source.unicodeScalars))
        scanner.code(interpolation: false)
        return String(String.UnicodeScalarView(scanner.output))
    }

    private struct Scanner {
        let source: [Unicode.Scalar]
        var index = 0
        var output: [Unicode.Scalar] = []
        var space = false
        var lineBreak = false

        init(_ source: [Unicode.Scalar]) { self.source = source }

        func at(_ offset: Int) -> Unicode.Scalar? { index + offset < source.count ? source[index + offset] : nil }

        /// The space or line break before the next piece of code, if there was any.
        mutating func flush() {
            if !output.isEmpty {
                if lineBreak { output.append("\n") } else if space && output.last != "\n" { output.append(" ") }
            }
            space = false
            lineBreak = false
        }

        /// Code; inside an interpolation, up to its closing parenthesis.
        mutating func code(interpolation: Bool) {
            var depth = 0
            while let scalar = at(0) {
                if scalar == "/" && at(1) == "/" {
                    while let next = at(0), next != "\n", next != "\r" { index += 1 }
                    space = true
                } else if scalar == "/" && at(1) == "*" {
                    if blockComment() { lineBreak = true } else { space = true }
                } else if scalar == "\n" || scalar == "\r" {
                    index += 1
                    lineBreak = true
                } else if scalar == " " || scalar == "\t" {
                    index += 1
                    space = true
                } else if scalar == "\"" || (scalar == "#" && rawStringAhead()) {
                    flush()
                    string()
                } else if scalar == "#" && regexAhead() {
                    flush()
                    regex()
                } else {
                    if interpolation && scalar == "(" { depth += 1 }
                    if interpolation && scalar == ")" {
                        if depth == 0 { return }
                        depth -= 1
                    }
                    flush()
                    output.append(scalar)
                    index += 1
                }
            }
        }

        /// An extended regular expression literal, `#/…/#`.
        func regexAhead() -> Bool {
            var offset = 0
            while at(offset) == "#" { offset += 1 }
            return at(offset) == "/"
        }

        /// An extended regular expression literal as written, up to `/` and as many `#` as it opened with.
        mutating func regex() {
            var hashes = 0
            while at(hashes) == "#" { hashes += 1 }
            copy(hashes + 1)
            while let scalar = at(0) {
                if scalar == "/" && (0..<hashes).allSatisfy({ at(1 + $0) == "#" }) { copy(1 + hashes); return }
                copy(1)
            }
        }

        func rawStringAhead() -> Bool {
            var offset = 0
            while at(offset) == "#" { offset += 1 }
            return at(offset) == "\""
        }

        /// Skips a (nested) block comment; true when it contains a line break.
        mutating func blockComment() -> Bool {
            var depth = 0, lines = false
            while let scalar = at(0) {
                if scalar == "/" && at(1) == "*" { depth += 1; index += 2 }
                else if scalar == "*" && at(1) == "/" {
                    depth -= 1; index += 2
                    if depth == 0 { return lines }
                } else {
                    if scalar == "\n" || scalar == "\r" { lines = true }
                    index += 1
                }
            }
            return lines
        }

        mutating func copy(_ count: Int) {
            for _ in 0..<count { if let scalar = at(0) { output.append(scalar); index += 1 } }
        }

        /// A string literal as written: plain, multi-line or raw, with its interpolations' code read as code.
        mutating func string() {
            var hashes = 0
            while at(hashes) == "#" { hashes += 1 }
            let quotes = at(hashes + 1) == "\"" && at(hashes + 2) == "\"" ? 3 : 1
            copy(hashes + quotes)
            func delimited(_ start: Int) -> Bool { (0..<hashes).allSatisfy { at(start + $0) == "#" } }
            while let scalar = at(0) {
                if scalar == "\\" && delimited(1) {
                    copy(1 + hashes)
                    if at(0) == "(" {
                        copy(1)
                        code(interpolation: true)
                        flush()
                        copy(1)
                    } else {
                        copy(1)
                    }
                } else if scalar == "\"" && (quotes == 1 || (at(1) == "\"" && at(2) == "\"")) && delimited(quotes) {
                    copy(quotes + hashes)
                    return
                } else {
                    copy(1)
                }
            }
        }
    }
}
