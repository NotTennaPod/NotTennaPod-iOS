import Foundation

/// Number rules outside the feed parse: a header's decimal integer (`Content-Length`) and Java's float-to-long conversion.
enum FeedValueParsing {
    static func integer(_ value: String?) -> Int64? {
        guard let value, !value.isEmpty else { return nil }
        var units = Array(value.utf16)
        var normalized = ""
        if units.first == 43 || units.first == 45 {
            normalized = units.removeFirst() == 45 ? "-" : "+"
        }
        guard !units.isEmpty else { return nil }
        for unit in units {
            guard let scalar = Unicode.Scalar(unit), scalar.properties.numericType == .decimal,
                  let number = scalar.properties.numericValue else { return nil }
            normalized += String(Int(number))
        }
        return Int64(normalized)
    }

    static func javaLong(_ value: Float) -> Int64 {
        if value.isNaN { return 0 }
        if value >= Float(Int64.max) { return .max }
        if value <= Float(Int64.min) { return .min }
        return Int64(value)
    }
}
