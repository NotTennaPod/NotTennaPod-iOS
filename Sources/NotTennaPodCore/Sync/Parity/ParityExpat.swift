// The server's expat.go: Expat's well-formedness rules that Go's encoding/xml (and GoXMLDecoder, its port) does not
// apply: the XML declaration's syntax (Expat 2.6, doParseXmlDecl), processing instruction targets, characters inside
// comments, processing instructions and the DOCTYPE, and character references to surrogates. Android's SAX parser
// (Expat through org.apache.harmony.xml.ExpatParser, fed the characters XmlStreamReader produced as UTF-16, so the
// declaration's encoding is never used) refuses a document that breaks any of them.

enum ParityExpat {
    /// A document's XML declaration checked as Expat does, and the document with the declaration blanked out (the
    /// same number of bytes, all spaces), so that the decoder, whose own rules for it differ (it refuses any version but
    /// 1.0), never reads it, and whether it declares standalone="yes" (which decides what Expat does with an
    /// undeclared entity). A document that does not start with one is returned unchanged; one that starts with a
    /// malformed one is a parser error.
    static func xmlDeclaration(_ doc: [UInt8], cancellation: ParityCancellation) throws -> (document: [UInt8], standalone: Bool) {
        // Expat's XML_TOK_XML_DECL: "<?xml" followed by white space or "?>".
        guard doc.count >= 6, doc[0..<5].elementsEqual("<?xml".utf8) else { return (doc, false) }
        let end: Int
        switch doc[5] {
        case 0x20, 0x09, 0x0D, 0x0A:
            var i = 5
            while i + 1 < doc.count && !(doc[i] == UInt8(ascii: "?") && doc[i + 1] == UInt8(ascii: ">")) {
                try cancellation.tick(1)
                i += 1
            }
            guard i + 1 < doc.count else { throw ParityParseError.parserException }  // unclosed
            end = i + 2
        case UInt8(ascii: "?"):
            guard doc.count >= 7, doc[6] == UInt8(ascii: ">") else { throw ParityParseError.parserException }
            end = 7
        default:
            return (doc, false)  // another processing instruction, or no name end: the token loop decides
        }
        guard let standalone = xmlDecl(doc[5..<(end - 2)]) else { throw ParityParseError.parserException }
        var out = doc
        out.replaceSubrange(0..<end, with: repeatElement(UInt8(ascii: " "), count: end))
        return (out, standalone)
    }

    /// doParseXmlDecl for the declaration's inside: version, then optionally encoding (starting with a letter), then
    /// optionally standalone (yes or no), each an ASCII name and a quoted value of ASCII letters, digits, '.', '-' and
    /// '_', separated by white space. Whether it says standalone="yes"; nil when it is malformed.
    static func xmlDecl(_ s: ArraySlice<UInt8>) -> Bool? {
        var p = PseudoAttributes(s: s)
        guard let version = p.next(), let first = version.0, first.elementsEqual("version".utf8) else { return nil }
        guard var pair = p.next() else { return nil }
        guard let second = pair.0 else { return false }
        var name = second
        if name.elementsEqual("encoding".utf8) {
            guard let c = pair.1.first, (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A else { return nil }
            guard let next = p.next() else { return nil }
            pair = next
            guard let third = pair.0 else { return false }
            name = third
        }
        guard name.elementsEqual("standalone".utf8), pair.1.elementsEqual("yes".utf8) || pair.1.elementsEqual("no".utf8) else {
            return nil
        }
        while p.i < s.endIndex && space(s[p.i]) { p.i += 1 }
        return p.i == s.endIndex ? pair.1.elementsEqual("yes".utf8) : nil
    }

    static func space(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0D || c == 0x0A || c == 0x09 }

    /// parsePseudoAttribute: the next name and value; a nil name means the end (white space only); nil for anything
    /// malformed, a non-ASCII character included.
    struct PseudoAttributes {
        let s: ArraySlice<UInt8>
        var i: Int

        init(s: ArraySlice<UInt8>) {
            self.s = s
            i = s.startIndex
        }

        mutating func next() -> (ArraySlice<UInt8>?, ArraySlice<UInt8>)? {
            if i == s.endIndex { return (nil, []) }
            guard ParityExpat.space(s[i]) else { return nil }
            while i < s.endIndex && ParityExpat.space(s[i]) { i += 1 }
            if i == s.endIndex { return (nil, []) }
            let start = i
            var nameEnd = start
            while true {
                guard i < s.endIndex, s[i] < 0x80 else { return nil }
                let c = s[i]
                if c == UInt8(ascii: "=") {
                    nameEnd = i
                    break
                }
                if ParityExpat.space(c) {
                    nameEnd = i
                    while i < s.endIndex && ParityExpat.space(s[i]) { i += 1 }
                    guard i < s.endIndex, s[i] == UInt8(ascii: "=") else { return nil }
                    break
                }
                i += 1
            }
            if nameEnd == start { return nil }
            i += 1  // '='
            while i < s.endIndex && ParityExpat.space(s[i]) { i += 1 }
            guard i < s.endIndex, s[i] == 0x22 || s[i] == 0x27 else { return nil }
            let open = s[i]
            i += 1
            let valueStart = i
            while true {
                guard i < s.endIndex else { return nil }
                let c = s[i]
                if c == open { break }
                let lower = c | 0x20
                guard lower >= 0x61 && lower <= 0x7A || c >= 0x30 && c <= 0x39 || c == 0x2E || c == 0x2D || c == 0x5F else {
                    return nil
                }
                i += 1
            }
            let value = s[valueStart..<i]
            i += 1
            return (s[start..<nameEnd], value)
        }
    }

    /// Expat's rules for one token the decoder returned, given its source (delimiters included). False for a token
    /// Expat refuses.
    static func token(_ token: GoXMLToken, source raw: ArraySlice<UInt8>, cancellation: ParityCancellation) throws -> Bool {
        switch token {
        case .procInst(let target):
            // "xml" is only the declaration at the very start (blanked out before the reader runs); another case of it
            // is no valid target. The target must be followed by white space or the end of the instruction.
            if target.count == 3 && (target[0] | 0x20) == UInt8(ascii: "x") && (target[1] | 0x20) == UInt8(ascii: "m")
                && (target[2] | 0x20) == UInt8(ascii: "l") {
                return false
            }
            let after = raw.startIndex + 2 + target.count
            guard after < raw.endIndex else { return false }
            switch raw[after] {
            case 0x20, 0x09, 0x0D, 0x0A: break
            case UInt8(ascii: "?"):
                guard after + 1 < raw.endIndex, raw[after + 1] == UInt8(ascii: ">") else { return false }
            default: return false
            }
            return try xmlChars(raw, cancellation)
        case .comment, .directive:
            // A DOCTYPE's comments, which the decoder drops from the directive, are checked too.
            return try xmlChars(raw, cancellation)
        case .charData:
            if raw.starts(with: "<![CDATA[".utf8) { return true }
            return try noSurrogateReference(raw, cancellation)
        case .start:
            return try attributesSeparated(raw, cancellation) && noSurrogateReference(raw, cancellation)
        case .end:
            return true
        }
    }

    /// Whether every character is an XML Char (Expat refuses others anywhere in a document).
    static func xmlChars(_ s: ArraySlice<UInt8>, _ cancellation: ParityCancellation) throws -> Bool {
        var i = s.startIndex
        while i < s.endIndex {
            let (r, n) = GoStrings.decodeRune(s, i)
            try cancellation.tick(n)
            guard r == 0x9 || r == 0xA || r == 0xD || r >= 0x20 && r <= 0xD7FF || r >= 0xE000 && r <= 0xFFFD
                    || r >= 0x10000 && r <= 0x10FFFF else { return false }
            i += n
        }
        return true
    }

    /// Whether a token's source holds no character reference to a surrogate code point, which the decoder replaces
    /// by U+FFFD and Expat refuses (checkCharRefNumber). Its other refusals the decoder shares: the replacement is
    /// outside the Char range.
    static func noSurrogateReference(_ raw: ArraySlice<UInt8>, _ cancellation: ParityCancellation) throws -> Bool {
        var i = raw.startIndex
        while i + 1 < raw.endIndex {
            try cancellation.tick(1)
            guard raw[i] == UInt8(ascii: "&") && raw[i + 1] == UInt8(ascii: "#") else {
                i += 1
                continue
            }
            i += 2
            var base: UInt64 = 10
            if i < raw.endIndex && raw[i] == UInt8(ascii: "x") {
                base = 16
                i += 1
            }
            var k = i
            var value: UInt64 = 0
            var overflow = false
            while k < raw.endIndex {
                let c = raw[k]
                let d: UInt64
                if c >= 0x30 && c <= 0x39 {
                    d = UInt64(c - 0x30)
                } else if base == 16 && (c | 0x20) >= 0x61 && (c | 0x20) <= 0x66 {
                    d = UInt64((c | 0x20) - 0x61 + 10)
                } else {
                    break
                }
                let (m, o1) = value.multipliedReportingOverflow(by: base)
                let (a, o2) = m.addingReportingOverflow(d)
                overflow = overflow || o1 || o2
                value = a
                k += 1
            }
            if k < raw.endIndex && raw[k] == UInt8(ascii: ";") && k > i && !overflow && value >= 0xD800 && value <= 0xDFFF {
                return false
            }
            i = k
        }
        return true
    }

    /// Whether a start tag's attributes are separated by white space, as Expat requires (the decoder reads
    /// name="v"name="w"). The decoder has already checked the tag's syntax: a name, then attributes each a name, '='
    /// and a quoted value. Every byte it passes is counted (one tag can be as long as the document).
    static func attributesSeparated(_ tag: ArraySlice<UInt8>, _ cancellation: ParityCancellation) throws -> Bool {
        var i = tag.startIndex + 1
        /// Moves i past bytes that match, counting each.
        func skip(while matches: (UInt8) -> Bool) throws {
            while i < tag.endIndex && matches(tag[i]) {
                try cancellation.tick(1)
                i += 1
            }
        }
        let slash = UInt8(ascii: "/"), close = UInt8(ascii: ">"), equals = UInt8(ascii: "=")
        try skip { !space($0) && $0 != slash && $0 != close }
        while i < tag.endIndex {
            let start = i
            try skip(while: space)
            if i == tag.endIndex || tag[i] == slash || tag[i] == close { return true }
            if i == start { return false }
            try skip { $0 != equals }
            guard i < tag.endIndex else { return true }  // the decoder refused it
            i += 1
            try skip(while: space)
            guard i < tag.endIndex else { return true }
            let quote = tag[i]
            i += 1
            try skip { $0 != quote }
            guard i < tag.endIndex else { return true }
            i += 1
        }
        return true
    }
}
