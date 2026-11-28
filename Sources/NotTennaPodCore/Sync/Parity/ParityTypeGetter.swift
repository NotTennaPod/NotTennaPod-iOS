// The server's typegetter.go: TypeGetter reads the document with Android's own pull parser, libcore's KXmlParser
// (Android 16), namespace aware, neither relaxed nor processing the DTD: one next() from the start of the document,
// which skips the XML declaration, comments, processing instructions, the DOCTYPE and white space and stops at the
// first start tag. A port of that path, rule for rule, over the characters XmlStreamReader produced:
//
// - an XmlPullParserException (any malformed construct KXmlParser checks, text or an entity before the root, an end
//   tag) makes TypeGetter ask jsoup: the document is a website;
// - a RuntimeException from the namespace pass (an attribute named ":x" or with an undefined prefix) is "Unable to get
//   type";
// - the end of the document before a start tag is the unknown type.
//
// KXmlParser checks far less than Expat: it accepts characters XML forbids, an XML declaration's version is not
// checked, and anything at or below ' ' is white space between names and attributes. Its buffer holds UTF-16 code
// units; where it counts characters ahead, so does this port.

enum ParityTypeGetter {
    /// How reading stops: KXmlParser's two exceptions (cancellation is a thrown CancellationError).
    enum Stop: Error { case pull, runtime }

    /// TypeGetter.getType: the first start tag decides; an Atom feed's xml:lang is its language.
    static func typeOf(_ text: [UInt8], cancellation: ParityCancellation) throws -> (ParitySAX.Kind, String?) {
        var k = KXml(s: text, cancellation: cancellation)
        do {
            try k.firstStartTag()
        } catch Stop.pull {
            throw try ParityWebsite.error(text, cancellation: cancellation)
        } catch Stop.runtime {
            throw ParityParseError(label: "unsupported_type", detail: "Unable to get type")
        }
        guard let name = k.name else {
            throw ParityParseError(label: "unsupported_type", detail: "Unknown problem when trying to determine feed type")
        }
        if name.is("feed") {
            let language = k.attribute(ParitySAX.nsXML, "lang").map { String(decoding: $0, as: UTF8.self) }
            return (.atom, language)
        }
        if name.is("rss") {
            guard let version = k.attribute(nil, "version"), !version.is("2.0") else { return (.rss20, nil) }
            if version.is("0.91") || version.is("0.92") { return (.rss091, nil) }
            throw ParityParseError(label: "unsupported_type", detail: "Unsupported rss version")
        }
        throw try ParityWebsite.error(text, cancellation: cancellation)
    }
}

/// KXmlParser's reading, from the start of the document to its first start tag.
private struct KXml {
    struct Attribute {
        var ns: [UInt8] = []
        var name: [UInt8]
        var value: [UInt8]
    }

    struct Namespace {
        var prefix: [UInt8]?  // nil: the default namespace (Java's null prefix)
        var uri: [UInt8]
    }

    enum TokenType {
        case endDocument, startTag, endTag, text, cdsect, entityRef, processingInstruction, comment, docdecl
        case elementDecl, entityDecl, attlistDecl, notationDecl, parameterEntityRef, xmlDeclaration
    }

    enum ValueContext { case attribute, text, entityDeclaration }

    let s: [UInt8]
    let cancellation: ParityCancellation
    var p = 0  // the byte offset of KXmlParser's position
    var systemID = false  // a DOCTYPE external ID was read: unknown entities then resolve to nothing
    var defaults: [[UInt8]: [[UInt8]: [UInt8]]] = [:]  // ATTLIST default values by element, then attribute
    var nsp: [Namespace] = []
    var name: [UInt8]?  // the start tag's local name
    var attrs: [Attribute] = []
    var isWhitespace = true

    init(s: [UInt8], cancellation: ParityCancellation) {
        self.s = s
        self.cancellation = cancellation
    }

    /// getAttributeValue(namespace, name): the last attribute with that name, in that namespace or (nil) in any.
    func attribute(_ ns: [UInt8]?, _ name: StaticString) -> [UInt8]? {
        for a in attrs.reversed() where a.name.is(name) && (ns == nil || a.ns == ns!) { return a.value }
        return nil
    }

    private func attribute(named key: [UInt8]) -> Bool { attrs.contains { $0.name == key } }

    var eof: Bool { p >= s.count }

    /// peekCharacter(): the character at the position, or nil at the end.
    func peek() -> UInt32? {
        guard p < s.count else { return nil }
        if s[p] < 0x80 { return UInt32(s[p]) }
        return GoStrings.decodeRune(s[...], p).0
    }

    mutating func advance() {
        if s[p] < 0x80 { p += 1; return }
        p += GoStrings.decodeRune(s[...], p).1
    }

    /// Whether at least n UTF-16 code units remain (fillBuffer(n)).
    func units(_ n: Int) -> Bool {
        var i = p
        var have = 0
        while have < n {
            guard i < s.count else { return false }
            let (r, size) = GoStrings.decodeRune(s[...], i)
            i += size
            have += r >= 0x10000 ? 2 : 1
        }
        return true
    }

    /// buffer[position + i] for an ASCII comparison (callers stop at the first mismatch).
    func at(_ i: Int) -> UInt8 { p + i < s.count ? s[p + i] : 0 }

    func ascii(_ c: UInt32?, _ a: Character) -> Bool { c == a.asciiValue.map(UInt32.init) }

    /// next(false) from the start of the document, to its first start tag; at the end of the document name stays nil.
    mutating func firstStartTag() throws {
        var t = try peekType(false)
        if t == .xmlDeclaration {
            try readXMLDeclaration()
            t = try peekType(false)
        }
        while true {
            try cancellation.tick(1)
            switch t {
            case .startTag:
                try parseStartTag(xmldecl: false)
                return
            case .endDocument:
                return
            case .endTag:
                throw ParityTypeGetter.Stop.pull  // readEndTag: an end tag with no tags open
            case .entityRef, .text:
                isWhitespace = true
                _ = try readValue(UInt32(UInt8(ascii: "<")), .text)
                if !isWhitespace { throw ParityTypeGetter.Stop.pull }  // text at depth 0
            case .cdsect:
                throw ParityTypeGetter.Stop.pull  // a CDATA section at depth 0, whatever it holds
            case .comment:
                try readComment()
            case .processingInstruction:
                try readLiteral("<?")
                try readUntil("?>")
            case .docdecl:
                try readDoctype()
            default:  // a second XML declaration, a markup declaration outside the DTD
                throw ParityTypeGetter.Stop.pull
            }
            t = try peekType(false)
        }
    }

    func peekType(_ inDeclaration: Bool) throws -> TokenType {
        guard p < s.count else { return .endDocument }
        switch s[p] {
        case UInt8(ascii: "&"):
            return .entityRef
        case UInt8(ascii: "<"):
            if !units(4) { throw ParityTypeGetter.Stop.pull }  // "Dangling <"
            switch at(1) {
            case UInt8(ascii: "/"):
                return .endTag
            case UInt8(ascii: "?"):
                if units(6) && at(2) | 0x20 == UInt8(ascii: "x") && at(3) | 0x20 == UInt8(ascii: "m")
                    && at(4) | 0x20 == UInt8(ascii: "l") && at(5) == UInt8(ascii: " ") {
                    return .xmlDeclaration
                }
                return .processingInstruction
            case UInt8(ascii: "!"):
                switch at(2) {
                case UInt8(ascii: "D"): return .docdecl
                case UInt8(ascii: "["): return .cdsect
                case UInt8(ascii: "-"): return .comment
                case UInt8(ascii: "E"):
                    if at(3) == UInt8(ascii: "L") { return .elementDecl }
                    if at(3) == UInt8(ascii: "N") { return .entityDecl }
                case UInt8(ascii: "A"): return .attlistDecl
                case UInt8(ascii: "N"): return .notationDecl
                default: break
                }
                throw ParityTypeGetter.Stop.pull  // "Unexpected <!"
            default:
                return .startTag
            }
        case UInt8(ascii: "%"):
            return inDeclaration ? .parameterEntityRef : .text
        default:
            return .text
        }
    }

    /// Only at the very start; version first, then optional encoding and standalone (yes or no), nothing else. Values
    /// are not checked.
    mutating func readXMLDeclaration() throws {
        if p != 0 { throw ParityTypeGetter.Stop.pull }
        try readLiteral("<?")
        try parseStartTag(xmldecl: true)
        let a = attrs
        guard !a.isEmpty, a[0].name.is("version") else { throw ParityTypeGetter.Stop.pull }
        var pos = 1
        if pos < a.count && a[pos].name.is("encoding") { pos += 1 }
        if pos < a.count && a[pos].name.is("standalone") {
            if !a[pos].value.is("yes") && !a[pos].value.is("no") { throw ParityTypeGetter.Stop.pull }
            pos += 1
        }
        if pos != a.count { throw ParityTypeGetter.Stop.pull }
        attrs = []
    }

    /// "<!--", anything, then "--" which must end the comment.
    mutating func readComment() throws {
        try readLiteral("<!--")
        try readUntil("--")
        if !ascii(peek(), ">") { throw ParityTypeGetter.Stop.pull }  // "Comments may not contain --"
        p += 1
    }

    /// "<!DOCTYPE", a name, an optional external ID, an optional internal subset, '>'.
    mutating func readDoctype() throws {
        try readLiteral("<!DOCTYPE")
        skip()
        _ = try readName()
        _ = try readExternalID(requireSystemName: true, assignFields: true)
        skip()
        if ascii(peek(), "[") { try readInternalSubset() }
        skip()
        try readChar(">")
        skip()
    }

    /// SYSTEM "system" or PUBLIC "public" ["system"].
    mutating func readExternalID(requireSystemName: Bool, assignFields: Bool) throws -> Bool {
        skip()
        let c = peek()
        if ascii(c, "S") {
            try readLiteral("SYSTEM")
        } else if ascii(c, "P") {
            try readLiteral("PUBLIC")
            skip()
            try readQuoted()
        } else {
            return false
        }
        skip()
        if !requireSystemName && !ascii(peek(), "\"") && !ascii(peek(), "'") { return true }
        try readQuoted()
        if assignFields { systemID = true }
        return true
    }

    mutating func readQuoted() throws {
        guard let q = peek(), q == 0x22 || q == 0x27 else { throw ParityTypeGetter.Stop.pull }
        p += 1
        try readUntil(q == 0x22 ? "\"" : "'")
    }

    mutating func readInternalSubset() throws {
        try readChar("[")
        while true {
            try cancellation.tick(1)
            skip()
            if ascii(peek(), "]") {
                p += 1
                return
            }
            switch try peekType(true) {
            case .elementDecl: try readElementDeclaration()
            case .attlistDecl: try readAttributeListDeclaration()
            case .entityDecl: try readEntityDeclaration()
            case .notationDecl: try readNotationDeclaration()
            case .processingInstruction:
                try readLiteral("<?")
                try readUntil("?>")
            case .comment: try readComment()
            default: throw ParityTypeGetter.Stop.pull  // a parameter entity reference, anything else
            }
        }
    }

    mutating func readElementDeclaration() throws {
        try readLiteral("<!ELEMENT")
        skip()
        _ = try readName()
        // readContentSpec: balanced parentheses (with a repetition mark), EMPTY or ANY.
        skip()
        var c = peek()
        if ascii(c, "(") {
            var depth = 0
            repeat {
                try cancellation.tick(1)
                guard let ch = c else { throw ParityTypeGetter.Stop.pull }
                if ch == 0x28 { depth += 1 } else if ch == 0x29 { depth -= 1 }
                advance()
                c = peek()
            } while depth > 0
            if ascii(c, "*") || ascii(c, "?") || ascii(c, "+") { p += 1 }
        } else if ascii(c, "E") {
            try readLiteral("EMPTY")
        } else if ascii(c, "A") {
            try readLiteral("ANY")
        } else {
            throw ParityTypeGetter.Stop.pull
        }
        skip()
        try readChar(">")
    }

    mutating func readAttributeListDeclaration() throws {
        try readLiteral("<!ATTLIST")
        skip()
        let element = try readName()
        while true {
            try cancellation.tick(1)
            skip()
            if ascii(peek(), ">") {
                p += 1
                return
            }
            let attribute = try readName()
            skip()
            if !units(2) { throw ParityTypeGetter.Stop.pull }  // "Malformed attribute list"
            if at(0) == UInt8(ascii: "N") && at(1) == UInt8(ascii: "O") {
                try readLiteral("NOTATION")
                skip()
            }
            if ascii(peek(), "(") {
                p += 1
                while true {
                    try cancellation.tick(1)
                    skip()
                    _ = try readName()
                    skip()
                    let c = peek()
                    if ascii(c, ")") {
                        p += 1
                        break
                    }
                    if !ascii(c, "|") { throw ParityTypeGetter.Stop.pull }
                    p += 1
                }
            } else {
                _ = try readName()
            }
            skip()
            var c = peek()
            if ascii(c, "#") {
                p += 1
                let next = peek()
                if ascii(next, "R") {
                    try readLiteral("REQUIRED")
                } else if ascii(next, "I") {
                    try readLiteral("IMPLIED")
                } else if ascii(next, "F") {
                    try readLiteral("FIXED")
                } else {
                    throw ParityTypeGetter.Stop.pull
                }
                skip()
                c = peek()
            }
            if let q = c, q == 0x22 || q == 0x27 {
                p += 1
                let value = try readValue(q, .attribute)
                if peek() == q { p += 1 }
                defaults[element, default: [:]][attribute] = value
            }
        }
    }

    /// Reads a declaration; without DTD processing, TypeGetter's parser keeps no entity.
    mutating func readEntityDeclaration() throws {
        try readLiteral("<!ENTITY")
        skip()
        if ascii(peek(), "%") {
            p += 1
            skip()
        }
        _ = try readName()
        skip()
        if let q = peek(), q == 0x22 || q == 0x27 {
            p += 1
            _ = try readValue(q, .entityDeclaration)
            if peek() == q { p += 1 }
        } else if try readExternalID(requireSystemName: true, assignFields: false) {
            skip()
            if ascii(peek(), "N") {
                try readLiteral("NDATA")
                skip()
                _ = try readName()
            }
        } else {
            throw ParityTypeGetter.Stop.pull
        }
        skip()
        try readChar(">")
    }

    mutating func readNotationDeclaration() throws {
        try readLiteral("<!NOTATION")
        skip()
        _ = try readName()
        if try !readExternalID(requireSystemName: false, assignFields: false) { throw ParityTypeGetter.Stop.pull }
        skip()
        try readChar(">")
    }

    /// A start tag (or, xmldecl, the XML declaration's pseudo-attributes after "<?"); for a start tag, the namespace
    /// pass and the DTD's default attributes.
    mutating func parseStartTag(xmldecl: Bool) throws {
        if !xmldecl { try readChar("<") }
        let tagName = try readName()
        attrs = []
        while true {
            try cancellation.tick(1)
            skip()
            if eof { throw ParityTypeGetter.Stop.pull }  // "Unexpected EOF"
            let c = s[p]
            if xmldecl {
                if c == UInt8(ascii: "?") {
                    p += 1
                    try readChar(">")
                    return
                }
            } else if c == UInt8(ascii: "/") {
                p += 1
                skip()
                try readChar(">")
                break
            } else if c == UInt8(ascii: ">") {
                p += 1
                break
            }
            let attrName = try readName()
            skip()
            if eof { throw ParityTypeGetter.Stop.pull }
            if s[p] != UInt8(ascii: "=") { throw ParityTypeGetter.Stop.pull }  // "Attr.value missing"
            p += 1
            skip()
            if eof { throw ParityTypeGetter.Stop.pull }
            let delimiter = s[p]
            if delimiter != 0x22 && delimiter != 0x27 { throw ParityTypeGetter.Stop.pull }  // "attr value delimiter missing!"
            p += 1
            let value = try readValue(UInt32(delimiter), .attribute)
            if peek() == UInt32(delimiter) { p += 1 }
            attrs.append(Attribute(name: attrName, value: value))
        }
        name = tagName
        try adjustNsp()
        if let elementDefaults = defaults[name!] {
            for (key, value) in elementDefaults where !attribute(named: key) {
                attrs.append(Attribute(name: key, value: value))
            }
        }
    }

    /// The namespace pass: xmlns attributes are declarations (and removed), prefixed attributes and the tag name are
    /// resolved.
    mutating func adjustNsp() throws {
        var anyPrefixed = false
        var kept: [Attribute] = []
        for a in attrs {
            try cancellation.tick(1)
            let prefix: [UInt8]
            let local: [UInt8]?
            if let cut = a.name.firstIndex(of: UInt8(ascii: ":")) {
                prefix = Array(a.name[..<cut])
                local = Array(a.name[(cut + 1)...])
            } else if a.name.is("xmlns") {
                prefix = Array("xmlns".utf8)
                local = nil
            } else {
                kept.append(a)
                continue
            }
            if !prefix.is("xmlns") {
                anyPrefixed = true
                kept.append(a)
                continue
            }
            nsp.append(Namespace(prefix: local, uri: a.value))
            if local != nil && a.value.isEmpty { throw ParityTypeGetter.Stop.pull }  // "illegal empty namespace"
        }
        attrs = kept
        if anyPrefixed {
            for i in stride(from: attrs.count - 1, through: 0, by: -1) {
                let attrName = attrs[i].name
                guard let cut = attrName.firstIndex(of: UInt8(ascii: ":")) else { continue }
                if cut == 0 { throw ParityTypeGetter.Stop.runtime }  // "illegal attribute name"
                guard let ns = namespace(Array(attrName[..<cut])) else {
                    throw ParityTypeGetter.Stop.runtime  // "Undefined Prefix"
                }
                attrs[i].ns = ns
                attrs[i].name = Array(attrName[(cut + 1)...])
            }
        }
        if let cut = name!.firstIndex(of: UInt8(ascii: ":")) {
            if cut == 0 { throw ParityTypeGetter.Stop.pull }  // "illegal tag name"
            let prefix = Array(name![..<cut])
            name = Array(name![(cut + 1)...])
            if namespace(prefix) == nil { throw ParityTypeGetter.Stop.pull }  // "undefined prefix"
        }
    }

    /// getNamespace(prefix) for a prefix (never Java's null here).
    func namespace(_ prefix: [UInt8]) -> [UInt8]? {
        if prefix.is("xml") { return ParitySAX.nsXML }
        if prefix.is("xmlns") { return ParitySAX.nsXMLNS }
        for n in nsp.reversed() where n.prefix == prefix { return n.uri }
        return nil
    }

    /// A first character among a-z, A-Z, '_', ':' or at least U+00C0, then a-z, A-Z, 0-9, '_', '-', ':', '.' or at
    /// least U+00B7.
    mutating func readName() throws -> [UInt8] {
        guard let c = peek() else { throw ParityTypeGetter.Stop.pull }
        let lower = c | 0x20
        if !(lower >= 0x61 && lower <= 0x7A && c < 0x80 || c == 0x5F || c == 0x3A || c >= 0xC0) {
            throw ParityTypeGetter.Stop.pull  // "name expected"
        }
        let start = p
        advance()
        while let c = peek() {
            try cancellation.tick(1)
            let lower = c | 0x20
            if lower >= 0x61 && lower <= 0x7A && c < 0x80 || c >= 0x30 && c <= 0x39 || c == 0x5F || c == 0x2D || c == 0x3A
                || c == 0x2E || c >= 0xB7 {
                advance()
                continue
            }
            break
        }
        return Array(s[start..<p])
    }

    /// Skips every character at or below ' '.
    mutating func skip() {
        while p < s.count && s[p] <= 0x20 { p += 1 }
    }

    mutating func readChar(_ c: Character) throws {
        guard p < s.count, s[p] == c.asciiValue! else { throw ParityTypeGetter.Stop.pull }
        p += 1
    }

    mutating func readLiteral(_ literal: String) throws {
        let bytes = Array(literal.utf8)
        guard p + bytes.count <= s.count, s[p..<(p + bytes.count)].elementsEqual(bytes) else {
            throw ParityTypeGetter.Stop.pull
        }
        p += bytes.count
    }

    /// Consumes through the delimiter; the end of the document first is "Unexpected EOF".
    mutating func readUntil(_ delimiter: String) throws {
        let d = Array(delimiter.utf8)
        var i = p
        while i + d.count <= s.count {
            try cancellation.tick(1)
            if s[i] == d[0] && s[i..<(i + d.count)].elementsEqual(d) {
                p = i + d.count
                return
            }
            i += 1
        }
        throw ParityTypeGetter.Stop.pull
    }

    /// Text or a quoted value up to its delimiter, references resolved (entities fail when unresolved); clears
    /// isWhitespace at a character above ' '.
    mutating func readValue(_ delimiter: UInt32, _ context: ValueContext) throws -> [UInt8] {
        var out: [UInt8] = []
        while let c = peek() {
            try cancellation.tick(1)
            if c == delimiter { break }
            switch c {
            case 0x0D:
                p += 1
                if ascii(peek(), "\n") { p += 1 }
                out.append(context == .attribute ? 0x20 : 0x0A)
                continue
            case 0x0A where context == .attribute:
                p += 1
                out.append(0x20)
                continue
            case 0x26:
                isWhitespace = false
                try readEntity(&out, context)
                continue
            case 0x3C:
                if context == .attribute { throw ParityTypeGetter.Stop.pull }  // '<' inside an attribute value
                isWhitespace = false
            case 0x5D where context == .text:
                if at(1) == UInt8(ascii: "]") && at(2) == UInt8(ascii: ">") { throw ParityTypeGetter.Stop.pull }
                isWhitespace = false
            case 0x25 where context == .entityDeclaration:
                throw ParityTypeGetter.Stop.pull  // parameter entities
            default:
                if c > 0x20 { isWhitespace = false }
            }
            let start = p
            advance()
            out.append(contentsOf: s[start..<p])
        }
        return out
    }

    /// A character reference (Integer.parseInt, any code point), a predefined entity, nothing after an external DTD;
    /// in an entity declaration a named reference stays as written. Unterminated, invalid or unresolved references
    /// fail.
    mutating func readEntity(_ out: inout [UInt8], _ context: ValueContext) throws {
        p += 1  // '&'
        let start = p
        while true {
            try cancellation.tick(1)
            guard let c = peek() else { throw ParityTypeGetter.Stop.pull }
            if c == 0x3B { break }
            let lower = c | 0x20
            if c >= 128 || c >= 0x30 && c <= 0x39 || lower >= 0x61 && lower <= 0x7A || c == 0x5F || c == 0x2D || c == 0x23 {
                advance()
                continue
            }
            throw ParityTypeGetter.Stop.pull  // "unterminated entity ref"
        }
        let code = Array(s[start..<p])
        p += 1  // ';'
        if code.first == UInt8(ascii: "#") {
            let hex = code.count >= 2 && code[1] == UInt8(ascii: "x")
            let digits = String(decoding: code[(hex ? 2 : 1)...], as: UTF8.self)
            guard let v = try TagSoupJava.parseInt(Array(digits.utf16)[...], hex ? 16 : 10, cancellation), v >= 0,
                  v <= 0x10FFFF else {
                throw ParityTypeGetter.Stop.pull  // "Invalid character reference"
            }
            GoStrings.appendRune(&out, UInt32(v))  // a lone surrogate, which the text cannot hold, is U+FFFD
            return
        }
        if context == .entityDeclaration {
            out.append(UInt8(ascii: "&"))
            out.append(contentsOf: code)
            out.append(UInt8(ascii: ";"))
            return
        }
        switch String(decoding: code, as: UTF8.self) {
        case "lt": out.append(UInt8(ascii: "<"))
        case "gt": out.append(UInt8(ascii: ">"))
        case "amp": out.append(UInt8(ascii: "&"))
        case "apos": out.append(UInt8(ascii: "'"))
        case "quot": out.append(UInt8(ascii: "\""))
        default:
            if systemID { return }  // an entity the skipped external DTD may declare: empty
            throw ParityTypeGetter.Stop.pull  // "unresolved"
        }
    }
}
