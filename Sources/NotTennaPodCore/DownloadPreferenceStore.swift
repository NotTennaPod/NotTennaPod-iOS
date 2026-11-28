import Foundation

@MainActor
public final class DownloadPreferenceStore {
    public private(set) var value: DownloadPreferences
    private let file: URL
    public var onRefreshIntervalChange: (() -> Void)?

    /// A saved-data identifier, never renamed.
    public nonisolated static let fileName = "download-preferences.json"

    public init(file: URL) throws {
        self.file = file
        value = try Self.value(in: file) ?? DownloadPreferences()
    }

    /// The values saved in `file`, as the store reads them; nil when there is none.
    public nonisolated static func value(in file: URL) throws -> DownloadPreferences? {
        try SavedState.contents(of: file).map { try JSONDecoder().decode(DownloadPreferences.self, from: $0) }
    }

    public func update(_ value: DownloadPreferences) throws {
        let changed = self.value.refreshIntervalMinutes != value.refreshIntervalMinutes
        let data = try JSONEncoder().encode(value)
        try data.write(to: file, options: .atomic)
        self.value = value
        if changed { onRefreshIntervalChange?() }
    }
}
