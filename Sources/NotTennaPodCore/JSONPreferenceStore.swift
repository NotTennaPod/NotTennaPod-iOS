import Foundation

/// One settings group saved as a JSON file, like one of Android's SharedPreferences groups.
///
/// - A missing file (confirmed absent, never a file that cannot be examined) means the defaults.
/// - An unreadable file is reported and left untouched; the app decides what to do with it.
/// - A write that fails publishes nothing: `value` and observers keep the saved state.
@MainActor public class JSONPreferenceStore<Value: Codable & Equatable & Sendable> {
    public private(set) var value: Value
    let file: URL
    private var observers: [UUID: AsyncStream<Value>.Continuation] = [:]

    init(file: URL, defaultValue: Value) throws {
        self.file = file
        value = try Self.saved(in: file) ?? defaultValue
    }

    /// The value saved in `file`, nil when there is none; damaged content and content that cannot be read now throw.
    nonisolated static func saved(in file: URL) throws -> Value? {
        try SavedState.contents(of: file).map { try JSONDecoder().decode(Value.self, from: $0) }
    }

    public func update(_ value: Value) throws {
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
        self.value = value
        for observer in observers.values { observer.yield(value) }
    }

    /// The current value, then every saved change.
    public func events() -> AsyncStream<Value> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Value>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.yield(value)
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.observers[id] = nil } }
        return stream
    }

    isolated deinit { for observer in observers.values { observer.finish() } }
}

/// App start: a settings file whose content is damaged is renamed aside (its bytes kept beside it, with an
/// `unreadable-<seconds>` extension) and its group reopens from the defaults, as Android starts from the
/// defaults when a SharedPreferences file cannot be parsed. One damaged file no longer stops the library opening.
/// A file that cannot be read now (before the first unlock, a permission or I/O error) is not damaged: it is left
/// in place and the error is thrown, so the start is tried again once the file can be read.
public enum UnreadableSettingsFile {
    /// Opens `file`; if its content is damaged, reports the error, sets the file aside and opens again.
    @MainActor public static func open<Store>(_ file: URL, now: Date = Date(), _ open: (URL) throws -> Store,
                                              setAside: (any Error) throws -> Void) throws -> Store {
        try recover(file, now: now, open, setAside: setAside)
    }

    /// The same rule for work that reads a settings file without opening its store (a Keep at logout moving a
    /// library's values): `read` is the store's own read. Damaged content is reported, set aside and read as nil
    /// (the defaults); content that cannot be read now is thrown, never taken for the defaults.
    public static func read<Value>(_ file: URL, now: Date = Date(), _ read: (URL) throws -> Value?,
                                   setAside: (any Error) throws -> Void) throws -> Value? {
        try recover(file, now: now, read, setAside: setAside)
    }

    /// The one recovery: damaged content is reported, then renamed aside, then `attempt` runs again. The report comes
    /// first, so a process that ends at any moment never leaves a file set aside without its report; a report that
    /// cannot be made (`setAside` throws) leaves the bytes where they were and throws. A process that ends after the
    /// report and before the rename reports the same file again at the next start: `setAside` must be repeatable for
    /// one file (`PendingNotices.addSettingsSetAside(of:)` keeps one occurrence per file until it is presented).
    private static func recover<Result>(_ file: URL, now: Date, _ attempt: (URL) throws -> Result,
                                        setAside: (any Error) throws -> Void) throws -> Result {
        do { return try attempt(file) } catch {
            guard SavedState.isCorrupt(error) else { throw error }
            try setAside(error)
            let aside = file.appendingPathExtension("unreadable-\(Int(now.timeIntervalSince1970))")
            guard (try? FileManager.default.moveItem(at: file, to: aside)) != nil else { throw error }
            return try attempt(file)
        }
    }
}
