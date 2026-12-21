import Foundation

/// A server library kept on this device, as the Synchronization page shows it (PROTOCOL §15.5).
public struct ServerLibrarySummary: Equatable, Sendable {
    public var entry: LibraryRegistry.ServerLibrary
    /// Facts not yet acknowledged by the server: unreceipted outbox entries and drafts.
    public var unsentChanges: Int
    public var lastSynchronization: ServerLibraryStatus?
    /// The current installation has a token the server has not refused.
    /// Nil until the Keychain has been read.
    public var hasUsableToken: Bool?
    /// The library's server speaks protocol 2 (PROTOCOL §17.1): Use the server's library is offered.
    public var speaksProtocol2 = false

    public init(entry: LibraryRegistry.ServerLibrary, unsentChanges: Int = 0, lastSynchronization: ServerLibraryStatus? = nil,
                hasUsableToken: Bool? = nil) {
        self.entry = entry; self.unsentChanges = unsentChanges
        self.lastSynchronization = lastSynchronization; self.hasUsableToken = hasUsableToken
    }

    public var address: ServerAddress? { ServerAddress(stored: entry.serverURL) }
}

/// What the exchange tells the page about the open server library. Without an exchange there is no
/// exchange: everything here stays at its default.
public struct ServerSynchronizationSignals: Equatable, Sendable {
    public enum Pause: Equatable, Sendable {
        case serverNeedsUpdate, appNeedsUpdate, lineageUnknown
        /// Pauses the recovery resolves (recovery, a new installation); until then sync says it is
        /// paused and why (PROTOCOL §15.5).
        /// `lineage_mismatch`: the server was restored from a backup.
        case serverRestored
        /// `installation_conflict` or `installation_superseded`: another copy of this library uses its login.
        case sharedInstallation
        /// `dependency_missing` naming a change this library holds: the server lost changes it had accepted.
        case serverLostChanges
        /// A change made here is larger than the server accepts, or the server refused it three times (PROTOCOL §6.13): it is
        /// kept, later changes wait behind it, and changes from the server keep arriving.
        case changeTooLarge, changeRefused
    }
    public enum Recovery: Equatable, Sendable {
        case running
        /// Caught up; some changes wait for another device to restore what they depend on.
        case waiting
        case incomplete
    }
    public var checking = false
    public var serverVersion: String?
    public var synchronizing = false
    public var pause: Pause?
    public var recovery: Recovery?
    /// The last request found no server (network, DNS, refused).
    public var unreachable = false
    /// The last exchange's request reached the server and got no answer in time.
    public var timedOut = false
    /// Items of the "Needs attention" list.
    public var attentionItems = 0
    /// Large changes from the server wait for the app to leave the foreground.
    public var waitingForBackground = false
    /// No exchange can run now: no network, or mobile data that sync may not use. From the network itself, not from an
    /// exchange's result.
    public var networkWait: ServerNetworkWait?
    /// A snapshot download or its staging waits for free space.
    public var insufficientSpace = false
    /// A requested Force full synchronization holds other devices' changes until it is published.
    public var fullSynchronizing = false
    /// A requested Force full synchronization waits for a network its download may use.
    public var fullSynchronizationWaits: ServerNetworkWait?
    /// A full recovery's download of the server's library waits for a network it may use (Low Data Mode, mobile data).
    public var recoveryNetworkWait: ServerNetworkWait?
    /// Changes merging after a restore couldn't recover (PROTOCOL §17.14, "Merging after a restore"), until the person has
    /// seen their log entry: the status row's short note, which blocks nothing.
    public var unrecoveredChanges = 0
    /// Paused `lineage_unknown` because Replace library replaced the account's library at this time (PROTOCOL §17.16).
    public var libraryReplacedAt: Date?
    public init(pause: Pause? = nil, recovery: Recovery? = nil, unreachable: Bool = false, timedOut: Bool = false, attentionItems: Int = 0,
                waitingForBackground: Bool = false, networkWait: ServerNetworkWait? = nil) {
        self.pause = pause; self.recovery = recovery; self.unreachable = unreachable; self.timedOut = timedOut
        self.attentionItems = attentionItems; self.waitingForBackground = waitingForBackground; self.networkWait = networkWait
    }
}

/// The Synchronization page's server-mode state (PROTOCOL §15.5): which rows show, the toolbar subtitle and the status row.
/// A pure function of the registry, the library the graph opened and what the account service and later stages
/// know, so every state can be checked without a server.
public struct ServerSynchronizationPage: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        /// No NotTennaPod server: the page's ordinary rows (gpodder.net, Nextcloud or no provider).
        case none
        /// A first attachment is being prepared.
        case attaching
        /// The server library is ready and waits for the activation rule (a pause or stop).
        case ready
        /// The open library is the server library.
        case server
    }

    /// Something the status row explains (PROTOCOL §15.5 status table); nil: nothing to explain.
    public enum Condition: Equatable, Sendable {
        case attaching(items: Int)
        /// The attachment's download waits for a network it may use, or for free space.
        case attachingWaits(ServerAttachWait)
        case ready
        /// Ready, while a Cast session is connecting or has media loaded (PROTOCOL §15.4).
        case readyCast
        case loggedOut
        /// Logged out, switch pending, while a Cast session is connecting or has media loaded.
        case loggedOutCast
        /// Logged out keeping this library (PROTOCOL §15.4): the Keep waits for the activation rule.
        case keeping
        /// The same, while a Cast session is connecting or has media loaded.
        case keepingCast
        /// Keeping this library has not finished (a failure in phases 2–6), with its reason.
        case keepStalled(KeepFailure)
        case recovering
        /// A recovery's changes wait for another device to restore what they depend on.
        case recoveryWaiting
        case recoveryIncomplete
        case needsSignIn
        case serverNeedsUpdate
        case appNeedsUpdate
        case lineageUnknown
        /// `lineage_unknown` because the account's library was replaced on this date (PROTOCOL §17.16): as `lineageUnknown`,
        /// saying when.
        case libraryReplaced(Date)
        /// The recovery's pauses (PROTOCOL §15.5 "Synchronization paused"), each with the cause it can honestly
        /// name.
        case serverRestored
        case sharedInstallation
        case serverLostChanges
        /// Pushing waits for an explicit retry: a change is too large for the server, or the server refused it.
        case changeTooLarge
        case changeRefused
        /// No connection to the server (no route, the host unknown, refused).
        case unreachable
        /// The server took the last request and did not answer in time.
        case noAnswer
        /// Large changes from the server are applied when the app is in the background.
        case waitingForBackground
        /// No network, or only mobile data sync may not use: changes are kept and sent when it may.
        case waitingForNetwork(ServerNetworkWait)
        /// A snapshot download or its staging stopped short of the space the app keeps; it continues once space is free.
        case waitingForSpace
        /// A requested Force full synchronization is in progress: other devices' changes appear when it finishes.
        case fullSynchronizing
        /// A requested Force full synchronization waits for Wi-Fi (or Wi-Fi without Low Data Mode); other changes go on.
        case fullSynchronizationWaitsForNetwork(ServerNetworkWait)
        /// "3 changes couldn't be recovered": after a restore, until its log entry has been seen. It opens the log.
        case unrecovered(Int)
        /// A running recovery has sent what it could and waits for Wi-Fi (or Wi-Fi without Low Data Mode) to download the
        /// server's library.
        case recoveryWaitsForNetwork(ServerNetworkWait)
    }

    public enum Row: Equatable, Sendable {
        /// The provider row: "NotTennaPod server" with the app icon, not actionable.
        case provider
        case status
        case startOver
        case changeLogin
        case synchronize
        case fullSynchronization
        /// "Use the server's library" (PROTOCOL §17.9), beside Force full synchronization, with a protocol-2 server.
        case useServerLibrary
        case log
        case attention
        case logout
        /// "Server libraries on this device", after the page's ordinary rows when no provider is chosen, and after Logout in
        /// server mode.
        case keptLibraries
        /// "Library from before %1$@": a library kept aside at logout (PROTOCOL §15.4), in any state.
        case previousLibrary(String)
        /// "Stop playback and continue", below the status row while a switch or a Keep waits for playback.
        case stopPlayback
    }

    /// The subtitle under the toolbar title: short and quiet (PROTOCOL §15).
    public enum Subtitle: Equatable, Sendable {
        case preparing, ready, restoring, signInAgain, paused, waitingForServer
        case waitingForNetwork(ServerNetworkWait)
        /// Today's "Successful (…)" or "Failed (…)".
        case report(ServerLibraryStatus)
    }

    public var mode: Mode
    public var condition: Condition?
    /// The server library the rows are about (attaching, ready or open).
    public var library: ServerLibrarySummary?
    /// Kept libraries offered under "Server libraries on this device" (no provider chosen, or in server mode).
    public var keptLibraries: [ServerLibrarySummary]
    public var exchange: ServerSynchronizationSignals
    /// Libraries kept aside at logout, oldest first (PROTOCOL §15.4).
    public var previousLibraries: [LibraryRegistry.PreviousLibrary] = []
    /// While a Keep at logout has not finished, the provider choice does not open (PROTOCOL §15.5).
    public var providerChoiceBlocked = false
    /// The playback a waiting switch or Keep waits for (ready, logged out, keeping or a stalled Keep, not Cast), which
    /// the status row names and "Stop playback and continue" ends; nil when playback does not hold it.
    public var playbackHold: LibraryPlaybackHold?

    public init(mode: Mode, condition: Condition? = nil, library: ServerLibrarySummary? = nil,
                keptLibraries: [ServerLibrarySummary] = [], exchange: ServerSynchronizationSignals = .init(),
                previousLibraries: [LibraryRegistry.PreviousLibrary] = [], providerChoiceBlocked: Bool = false,
                playbackHold: LibraryPlaybackHold? = nil) {
        self.mode = mode; self.condition = condition; self.library = library
        self.keptLibraries = keptLibraries; self.exchange = exchange
        self.previousLibraries = previousLibraries; self.providerChoiceBlocked = providerChoiceBlocked
        self.playbackHold = playbackHold
    }

    /// The page for the registry and the library the current graph opened. `otherProvider` is a gpodder.net or
    /// Nextcloud account in the open library (one provider at a time: the server rows never mix with it).
    /// `playbackHold`: what of this device's playback holds a waiting switch or Keep (`LibraryActivationState`).
    public static func make(registry: LibraryRegistry, open: LibraryReference, otherProvider: Bool,
                            summaries: [String: ServerLibrarySummary], attachProgress: [String: Int] = [:],
                            attachWaits: [String: ServerAttachWait] = [:],
                            exchange: ServerSynchronizationSignals = .init(), castBlocks: Bool = false,
                            keepFailure: KeepFailure? = nil, playbackHold: LibraryPlaybackHold? = nil) -> ServerSynchronizationPage {
        var page = makeState(registry: registry, open: open, otherProvider: otherProvider, summaries: summaries,
                             attachProgress: attachProgress, attachWaits: attachWaits, exchange: exchange, castBlocks: castBlocks,
                             keepFailure: keepFailure)
        page.previousLibraries = registry.previous.filter { $0.state == .ready }.sorted { ($0.keptAt, $0.id) < ($1.keptAt, $1.id) }
        // Only a switch or Keep that waits for the activation rule waits for playback; Cast names its own wait. A
        // Keep that stalled keeps its explanation and, while playback holds its next attempt, the action too.
        switch page.condition {
        case .ready?, .loggedOut?, .keeping?, .keepStalled?: page.playbackHold = playbackHold
        default: page.playbackHold = nil
        }
        return page
    }

    private static func makeState(registry: LibraryRegistry, open: LibraryReference, otherProvider: Bool,
                                  summaries: [String: ServerLibrarySummary], attachProgress: [String: Int],
                                  attachWaits: [String: ServerAttachWait],
                                  exchange: ServerSynchronizationSignals, castBlocks: Bool,
                                  keepFailure: KeepFailure?) -> ServerSynchronizationPage {
        func summary(_ entry: LibraryRegistry.ServerLibrary) -> ServerLibrarySummary {
            var value = summaries[entry.id] ?? ServerLibrarySummary(entry: entry)
            value.entry = entry
            return value
        }
        let kept = registry.libraries.filter { $0.state == .inactive }.map(summary)
        func attaching(_ id: String) -> Condition { attachWaits[id].map(Condition.attachingWaits) ?? .attaching(items: attachProgress[id] ?? 0) }
        if registry.keeping != nil {
            // Logged out, keeping this library (PROTOCOL §15.4): as "No provider", with the status row; the provider choice opens
            // only once the Keep has finished.
            let condition: Condition = keepFailure.map { .keepStalled($0) } ?? (castBlocks ? .keepingCast : .keeping)
            return ServerSynchronizationPage(mode: .none, condition: condition, keptLibraries: otherProvider ? [] : kept,
                                             exchange: exchange, providerChoiceBlocked: true)
        }
        if case .server(let id) = open, let entry = registry.library(id) {
            // Started over with the server's library (PROTOCOL §6.11 `lineage_unknown`): the new library is prepared, then waits
            // for the switch, while this one stays open.
            if entry.state == .inactive, !otherProvider, let next = registry.libraries.first(where: { $0.state == .attaching || $0.state == .ready }) {
                return next.state == .attaching
                    ? ServerSynchronizationPage(mode: .attaching, condition: attaching(next.id), library: summary(next), exchange: exchange)
                    : ServerSynchronizationPage(mode: .ready, condition: castBlocks ? .readyCast : .ready, library: summary(next), exchange: exchange)
            }
            if entry.state == .inactive {
                // Logged out while playing: this device's library follows at the next pause or stop.
                return ServerSynchronizationPage(mode: .none, condition: castBlocks ? .loggedOutCast : .loggedOut,
                                                 keptLibraries: otherProvider ? [] : kept, exchange: exchange)
            }
            let library = summary(entry)
            let server: Condition? = exchange.unreachable ? .unreachable : exchange.timedOut ? .noAnswer : nil
            // A server that no longer has this library's history explains itself first: signing in again cannot help.
            let condition: Condition? = if exchange.pause == .lineageUnknown { exchange.libraryReplacedAt.map(Condition.libraryReplaced) ?? .lineageUnknown }
                else if library.hasUsableToken == false { .needsSignIn }
                // What only freeing space unblocks comes first: nothing else moves until then.
                else if exchange.insufficientSpace { .waitingForSpace }
                // A running recovery resolves its own pauses ("Restoring…"); otherwise the pause that waits for it explains itself.
                else if exchange.recovery != .running, let stopped = exchange.pause?.stopped { stopped }
                else if exchange.pause == .serverNeedsUpdate { .serverNeedsUpdate }
                else if exchange.pause == .appNeedsUpdate { .appNeedsUpdate }
                // What holds sync back comes before "Restoring…", which alone would hide it. Pushing waits for an
                // explicit retry; changes from the server keep arriving.
                else if exchange.pause == .changeTooLarge { .changeTooLarge }
                else if exchange.pause == .changeRefused { .changeRefused }
                // Nothing can be sent or received now: that comes before what the last exchange found.
                else if let wait = exchange.networkWait { .waitingForNetwork(wait) }
                else if exchange.recovery == .running, let wait = exchange.recoveryNetworkWait { .recoveryWaitsForNetwork(wait) }
                else if exchange.recovery == .running, let server { server }
                else if exchange.recovery == .running { .recovering }
                else if let wait = exchange.fullSynchronizationWaits { .fullSynchronizationWaitsForNetwork(wait) }
                else if exchange.recovery == .waiting { .recoveryWaiting }
                else if exchange.recovery == .incomplete { .recoveryIncomplete }
                else if let server { server }
                else if exchange.waitingForBackground { .waitingForBackground }
                else if exchange.fullSynchronizing { .fullSynchronizing }
                // The note of changes a restore couldn't bring back never hides what holds sync back.
                else if exchange.unrecoveredChanges > 0 { .unrecovered(exchange.unrecoveredChanges) }
                else { nil }
            return ServerSynchronizationPage(mode: .server, condition: condition, library: library, keptLibraries: kept, exchange: exchange)
        }
        if !otherProvider {
            if let entry = registry.libraries.first(where: { $0.state == .attaching }) {
                return ServerSynchronizationPage(mode: .attaching, condition: attaching(entry.id), library: summary(entry), exchange: exchange)
            }
            if let entry = registry.libraries.first(where: { $0.state == .ready || $0.state == .active }) {
                return ServerSynchronizationPage(mode: .ready, condition: castBlocks ? .readyCast : .ready, library: summary(entry), exchange: exchange)
            }
        }
        return ServerSynchronizationPage(mode: .none, keptLibraries: otherProvider ? [] : kept, exchange: exchange)
    }

    /// The rows in order. With mode `.none` these are shown after the page's ordinary rows (and the status row
    /// below its provider row).
    public var rows: [Row] {
        let previous = previousLibraries.map { Row.previousLibrary($0.id) }
        let stop: [Row] = playbackHold == nil ? [] : [.stopPlayback]
        switch mode {
        case .none:
            return (condition == nil ? [] : [.status]) + stop + (keptLibraries.isEmpty ? [] : [.keptLibraries]) + previous
        case .attaching, .ready:
            return [.provider, .status] + stop + [.logout] + previous
        case .server:
            var rows: [Row] = [.provider, .status]
            if condition?.startsOver == true { rows.append(.startOver) }
            rows += [.changeLogin, .synchronize, .fullSynchronization]
            if library?.speaksProtocol2 == true { rows.append(.useServerLibrary) }
            rows.append(.log)
            if exchange.attentionItems > 0 { rows.append(.attention) }
            rows.append(.logout)
            // An earlier library of this account (Start over, Replace library) or another account's, with Export and Remove.
            if !keptLibraries.isEmpty { rows.append(.keptLibraries) }
            return rows + previous
        }
    }

    /// Whether the page shows its own provider rows (gpodder.net, Nextcloud or "Choose synchronization provider").
    public var showsOrdinaryRows: Bool { mode == .none }

    public var subtitle: Subtitle? {
        switch condition {
        case .attaching: return .preparing
        case .attachingWaits(.network(let wait)): return .waitingForNetwork(wait)
        case .attachingWaits(.space): return .preparing
        case .ready, .readyCast: return .ready
        case .loggedOut, .loggedOutCast, .keeping, .keepingCast, .keepStalled: return nil
        case .recovering, .recoveryWaitsForNetwork: return .restoring
        // A recovery that waits for space is still restoring; the status row says what unblocks it.
        case .waitingForSpace where exchange.recovery == .running: return .restoring
        case .needsSignIn: return .signInAgain
        case .serverNeedsUpdate, .appNeedsUpdate, .lineageUnknown, .libraryReplaced, .serverRestored, .sharedInstallation, .serverLostChanges,
             .changeTooLarge, .changeRefused: return .paused
        case .unreachable, .noAnswer: return .waitingForServer
        case .waitingForNetwork(let wait): return .waitingForNetwork(wait)
        case .recoveryWaiting, .recoveryIncomplete, .waitingForBackground, .waitingForSpace, .fullSynchronizing,
             .fullSynchronizationWaitsForNetwork, .unrecovered, nil:
            guard mode == .server else { return nil }
            return library?.lastSynchronization.map(Subtitle.report)
        }
    }

    public enum Headline: Sendable { case checking, synced, behind }

    public var lastFullySynced: Date? { library?.lastSynchronization?.lastFullySynced }

    static let grace: TimeInterval = 15 * 60
    public func headline(at now: Date) -> Headline {
        if condition?.requiresAction == true { return .behind }
        if let lastFullySynced, (0..<Self.grace).contains(now.timeIntervalSince(lastFullySynced)) { return .synced }
        return exchange.checking ? .checking : .behind
    }

    /// The unsent changes "Synchronize now" mentions.
    public var unsentChanges: Int { library?.unsentChanges ?? 0 }
}

extension ServerSynchronizationPage.Condition {
    public var requiresAction: Bool {
        switch self {
        case .needsSignIn, .serverNeedsUpdate, .appNeedsUpdate, .lineageUnknown, .libraryReplaced,
             .serverRestored, .sharedInstallation, .serverLostChanges, .changeTooLarge, .changeRefused: true
        default: false
        }
    }

    /// The server no longer has this library's history (PROTOCOL §6.11, §17.16): "Start over with the server's library" is offered.
    public var startsOver: Bool {
        switch self {
        case .lineageUnknown, .libraryReplaced: true
        default: false
        }
    }
}

extension ServerSynchronizationSignals.Pause {
    /// The status-row condition of a pause the recovery resolves.
    var stopped: ServerSynchronizationPage.Condition? {
        switch self {
        case .serverRestored: .serverRestored
        case .sharedInstallation: .sharedInstallation
        case .serverLostChanges: .serverLostChanges
        case .serverNeedsUpdate, .appNeedsUpdate, .lineageUnknown, .changeTooLarge, .changeRefused: nil
        }
    }
}
