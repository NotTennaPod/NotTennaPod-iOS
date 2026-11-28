import Foundation

public enum InboxSwipePreferenceError: Error, Equatable, Sendable {
    case unknownScreen(String)
    case actionNotAllowed(screen: SwipeScreen, action: SwipeAction)
}

/// The swipe settings file: the list screens' configurations except Downloads' (kept in the download settings file,
/// `DownloadPreferences.swipe`). No entry means the first gesture opens configuration; confirmed defaults remain a
/// distinct state.
public struct SwipePreferences: Codable, Equatable, Sendable {
    private var screens: [String: SwipeConfiguration] = [:]
    public init() {}
    public func configuration(for screen: SwipeScreen) -> SwipeConfiguration? { screens[screen.rawValue] }

    public mutating func set(_ configuration: SwipeConfiguration, for screen: SwipeScreen) throws {
        guard screen != .downloads else { throw InboxSwipePreferenceError.unknownScreen(screen.rawValue) }
        try Self.validate(configuration, screen: screen)
        screens[screen.rawValue] = configuration
    }
    static func validate(_ configuration: SwipeConfiguration, screen: SwipeScreen) throws {
        for action in [configuration.left, configuration.right] where !screen.actions.contains(action) {
            throw InboxSwipePreferenceError.actionNotAllowed(screen: screen, action: action)
        }
    }
    private enum CodingKeys: String, CodingKey { case screens }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        screens = try values.decode([String: SwipeConfiguration].self, forKey: .screens)
        for (key, configuration) in screens {
            guard let screen = SwipeScreen(rawValue: key), screen != .downloads else { throw InboxSwipePreferenceError.unknownScreen(key) }
            try Self.validate(configuration, screen: screen)
        }
    }
}

/// Every list screen's swipe configuration: the swipe settings file, and Downloads' in the download settings file
/// (`downloads`; without it, as in tests that give none, Downloads stays unconfigured and cannot be confirmed).
@MainActor public final class SwipePreferenceStore {
    public private(set) var value: SwipePreferences
    private let file: URL
    private let downloads: DownloadPreferenceStore?

    public init(file: URL, downloads: DownloadPreferenceStore? = nil) throws {
        self.file = file; self.downloads = downloads
        value = try SavedState.contents(of: file).map { try JSONDecoder().decode(SwipePreferences.self, from: $0) } ?? .init()
    }
    /// The screen's saved configuration; nil until its first Confirm.
    public func configuration(for screen: SwipeScreen) -> SwipeConfiguration? {
        screen == .downloads ? downloads?.value.swipe : value.configuration(for: screen)
    }
    public func draft(for screen: SwipeScreen) -> SwipeDraft {
        .init(screen: screen, configuration: configuration(for: screen) ?? screen.defaultConfiguration)
    }
    /// Validate and atomically replace durable bytes before publishing any in-memory change.
    public func confirm(_ draft: SwipeDraft) throws {
        if draft.screen == .downloads {
            guard let downloads else { throw InboxSwipePreferenceError.unknownScreen(draft.screen.rawValue) }
            try SwipePreferences.validate(draft.configuration, screen: .downloads)
            var updated = downloads.value; updated.swipe = draft.configuration
            try downloads.update(updated)
            return
        }
        var updated = value
        try updated.set(draft.configuration, for: draft.screen)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        value = updated
    }

    public enum Gesture: Equatable, Sendable {
        case disabled
        case configure
        case action(SwipeAction)
    }
    public func gesture(on screen: SwipeScreen, direction: EpisodeSwipeDirection) -> Gesture {
        guard let configuration = configuration(for: screen) else { return .configure }
        return configuration.enabled ? .action(configuration.action(direction)) : .disabled
    }
}
