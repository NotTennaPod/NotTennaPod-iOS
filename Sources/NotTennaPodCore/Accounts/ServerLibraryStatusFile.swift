import Foundation

/// A server library's last exchange with the server, for display only: the Synchronization page's "Successful (…)"
/// and the kept libraries' "last synchronized". It stays a small file in the library's folder (`server-status.json`),
/// written after every exchange that completed or failed, so the page reads it for every kept library
/// without opening their databases; its reader and writer stay in this one type.
public struct ServerLibraryStatus: Codable, Equatable, Sendable {
    /// Milliseconds since 1970.
    public var lastSynchronizedAt: Int64
    public var successful: Bool
    /// Older files only kept the last attempt. A failed attempt never moves this time forward.
    var fullSyncMilliseconds: Int64?
    public var lastFullySynced: Date? {
        let milliseconds = fullSyncMilliseconds ?? (successful ? lastSynchronizedAt : 0)
        return milliseconds > 0 ? Date(timeIntervalSince1970: Double(milliseconds) / 1_000) : nil
    }

    public init(lastSynchronizedAt: Int64, successful: Bool) {
        self.lastSynchronizedAt = lastSynchronizedAt; self.successful = successful
    }

    public var date: Date { Date(timeIntervalSince1970: Double(lastSynchronizedAt) / 1_000) }

    private enum CodingKeys: String, CodingKey {
        case successful
        case fullSyncMilliseconds = "last_fully_synced_at"
        case lastSynchronizedAt = "last_synchronized_at"
    }
}

public struct ServerLibraryStatusFile: Sendable {
    public static let fileName = "server-status.json"
    public let url: URL

    public init(location: LibraryLocation) { url = location.folder.appendingPathComponent(Self.fileName) }

    /// Nil when there is none yet or it cannot be read: it is only shown, never relied on.
    public func read() -> ServerLibraryStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ServerLibraryStatus.self, from: data)
    }

    public func record(at date: Date, successful: Bool, fullySynced: Bool = true) throws {
        var status = ServerLibraryStatus(lastSynchronizedAt: Int64((date.timeIntervalSince1970 * 1_000).rounded(.down)),
                                         successful: successful)
        if !successful || !fullySynced {
            let previous = read()
            status.fullSyncMilliseconds = previous?.fullSyncMilliseconds ?? (previous?.successful == true ? previous?.lastSynchronizedAt : 0)
        }
        try DurableFile.replace(url, with: JSONEncoder().encode(status))
    }
}
