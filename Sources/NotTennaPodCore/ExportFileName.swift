import Foundation

/// The names the exports suggest (source `dateStampFilename`: `ImportExportPreferencesFragment`, `AutomaticDatabaseExportWorker`):
/// a prefix, the day the export starts as `yyyy-MM-dd` (US locale, Gregorian calendar, the given time zone) and the extension.
public enum ExportFileName {
    /// The database backup, manual and automatic (Android `AntennaPodBackup-%s.db`).
    public static func database(at date: Date, timeZone: TimeZone) -> String { dated("NotTennaPodBackup", "db", date, timeZone) }
    /// OPML export (Android `antennapod-feeds-%s.opml`).
    public static func opml(at date: Date, timeZone: TimeZone) -> String { dated("nottennapod-feeds", "opml", date, timeZone) }
    /// HTML export of the subscriptions or the favorites (Android `antennapod-feeds-%s.html`, `antennapod-favorites-%s.html`).
    public static func html(favorites: Bool, at date: Date, timeZone: TimeZone) -> String {
        dated(favorites ? "nottennapod-favorites" : "nottennapod-feeds", "html", date, timeZone)
    }

    private static func dated(_ prefix: String, _ fileExtension: String, _ date: Date, _ timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd"
        return "\(prefix)-\(formatter.string(from: date)).\(fileExtension)"
    }
}

/// Source `DatabaseExporter`'s check after writing a backup: the document holds another number of bytes than were written
/// (the source's text, hard-coded English on Android as well).
public struct IncompleteDatabaseWrite: Error, Equatable, Sendable, LocalizedError {
    public let expected: Int64, actual: Int64
    public init(expected: Int64, actual: Int64) { self.expected = expected; self.actual = actual }
    public var errorDescription: String? {
        let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        return "Unable to write entire database. Expected to write \(format(expected)), but wrote \(format(max(0, actual)))."
    }
}
