import Foundation

/// A sign-in the person has not yet confirmed (PROTOCOL §15.4): the token lives only in memory until the
/// attachment or resume is confirmed; Cancel signs out and forgets it.
public struct ServerPendingSignIn: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The kept library for this account and installation continues (PROTOCOL §15.4, §5).
        case resume(libraryID: String)
        case firstAttachment
    }
    public let kind: Kind
    public let address: ServerAddress
    public let serverID: String
    /// As the server spells it.
    public let username: String
    public let accountID: String
    public let namespace: String
    public let installID: String
    let transportNonce: String
    let token: String
    let device: ServerDevice
}

/// What the person chose at logout (PROTOCOL §15.4).
public enum ServerLogoutChoice: Equatable, Sendable {
    /// "Keep using this library": the Keep transaction makes it this phone's own library.
    case keep
    /// "Go back to the library from before you signed in": today's behaviour.
    case goBack
}

public enum ServerAccountError: Error, Equatable, Sendable {
    /// The action needs a server library in that state.
    case noServerLibrary
    /// Signing in again reached another account than the library's.
    case differentAccount
    /// Only a kept (inactive) library can be removed or logged in from the list.
    case libraryInUse
}

/// Why a first attachment's download waits (PROTOCOL §15.5 status row).
public enum ServerAttachWait: Equatable, Sendable {
    /// Mobile data or Low Data Mode while the mobile-data preference does not allow sync, or no network.
    case network(ServerNetworkWait)
    /// Too little free space: the download never uses the space the app keeps for its own writes.
    case space(shortfall: Int64)
}

/// A question the Synchronization page asks once it is visible.
public enum ServerAccountQuestion: Equatable, Sendable {
    /// The account has no podcasts yet (PROTOCOL §15.5, "Attachment, empty account").
    case emptyAccount(libraryID: String)
}

/// The NotTennaPod server accounts on this device (PROTOCOL §15.4): sign-in, first attachment up to
/// the applier, resume of a kept library, sign in again, logout, removal of kept libraries, and the
/// account check. It never touches the live library: switches go only through the library switcher's activation
/// rule, and a new library is built in its own folder.
@MainActor public final class ServerAccounts {
    public struct Dependencies {
        /// Application Support (or a DEBUG test library's folder): `libraries.json` and `Server Libraries/`.
        public var root: URL
        /// The library the current graph opened.
        public var openLibrary: @MainActor () -> LibraryReference
        /// `LibrarySwitcher.request`; `scene` names the scene whose page asked, when the switch follows a tap there.
        public var requestSwitch: @MainActor (LibraryReference, LibraryRegistry.SwitchReason, _ scene: String?) async throws -> Void
        public var secrets: any ServerSecretStore
        public var makeClient: @MainActor (ServerAddress) -> ServerClient
        public var provisioning: any ServerLibraryProvisioning
        public var applier: any ServerAttachSnapshotApplier
        public var device: ServerDevice
        public var clock: @Sendable () -> Date
        /// The logout cut-off's step 2 (PROTOCOL §15.4): the open library's exchange stops, and a response in flight is discarded.
        public var stopSync: @MainActor () async -> Void = {}
        /// The open library's exchange pauses for `reason` until it is resumed (PROTOCOL §6.11 `lineage_unknown`: signing in again
        /// reached an account that no longer has this library's history).
        public var pauseSync: @MainActor (ServerPauseReason) async -> Void = { _ in }
        /// "Sign in again" found the installation replaced and no transition planned (PROTOCOL §6.10): the exchange plans one and
        /// names the installation to sign in with.
        public var newInstallation: @MainActor () async -> ServerSignInInstallation? = { nil }
        /// A Keep at logout was recorded: it runs when the activation rule holds (PROTOCOL §15.4). The app's runs whichever
        /// waits, a Keep or a switch (`LibrarySwitcher.attempt`).
        public var attemptKeep: @MainActor () async -> Void = {}
        /// A Cast session is connecting or has media loaded on the receiver (PROTOCOL §15.4): the page names it as the wait.
        public var castBlocks: @MainActor () -> Bool = { false }
        /// Why the last attempt to keep the library stopped, when it did (PROTOCOL §15.5 stalled status row).
        public var keepFailure: @MainActor () -> KeepFailure? = { nil }
        /// What of the player holds a waiting switch or Keep (`LibraryActivationState.playbackHold`): the page names it.
        public var playbackHold: @MainActor () -> LibraryPlaybackHold? = { nil }
        /// "Stop playback and continue": the open library's player stops, a resumption an interruption holds included.
        public var stopPlayback: @MainActor () async -> Void = {}
        /// The feed-credential Keychain store, for removing a previous library's credentials.
        public var feedVault: @Sendable () -> any SynchronizationCredentialStore = {
            KeychainSynchronizationCredentials.feeds
        }
        public var gate: LibraryGate = .shared
        /// The network rule of the attach download (the "Synchronization" mobile-data preference, with Low Data Mode
        /// counting as mobile data): it waits for a network it may use, and starts again when the network changes.
        public var bulkNetwork: (any ServerSyncNetworkGate)?
        /// The attach download's disk policy: it never uses the space the app keeps for its own writes.
        public var disk = ServerBulkDiskPolicy()

        public init(root: URL, openLibrary: @escaping @MainActor () -> LibraryReference,
                    requestSwitch: @escaping @MainActor (LibraryReference, LibraryRegistry.SwitchReason, String?) async throws -> Void,
                    secrets: any ServerSecretStore, makeClient: @escaping @MainActor (ServerAddress) -> ServerClient,
                    provisioning: any ServerLibraryProvisioning = StoreServerLibraryProvisioning(),
                    applier: any ServerAttachSnapshotApplier = ServerExchangeAttachApplier(), device: ServerDevice,
                    clock: @escaping @Sendable () -> Date = { Date() }) {
            self.root = root; self.openLibrary = openLibrary; self.requestSwitch = requestSwitch; self.secrets = secrets
            self.makeClient = makeClient; self.provisioning = provisioning; self.applier = applier; self.device = device
            self.clock = clock
        }
    }

    /// The account check runs at most this often.
    public static let checkInterval: TimeInterval = 30

    private let dependencies: Dependencies
    private let registryFile: LibraryRegistryFile
    public private(set) var registry = LibraryRegistry()
    public private(set) var summaries: [String: ServerLibrarySummary] = [:]
    /// Items of the attach snapshot received so far, per attaching library.
    public private(set) var attachProgress: [String: Int] = [:]
    /// Attaching libraries whose download waits (for a network it may use, or for free space), for the page.
    public private(set) var attachWaits: [String: ServerAttachWait] = [:]
    private var bulkNetworkWatcher: Task<Void, Never>?
    /// An attachment that stopped for space tries again only once this much is free (the shortfall plus 100 MB).
    private var spaceNeeded: [String: Int64] = [:]
    /// Attachments asked for while an attempt was running: they run again when it ends.
    private var attachAgain: Set<String> = []
    /// Requests to run an attachment so far (tests).
    private(set) var startAttachmentRequests = 0
#if NTP_TEST_SEAMS
    /// Test hook: runs when an attempt has said it waits for space, before the attempt ends.
    var afterAttachSpaceWaitForTesting: (@MainActor () async -> Void)?
#else
    var afterAttachSpaceWaitForTesting: (@MainActor () async -> Void)? { nil }
#endif
    /// Attaching libraries whose snapshot needs projection.
    public private(set) var waitingForProjection: Set<String> = []
    public private(set) var question: ServerAccountQuestion?
    /// What the page knows about the open library's exchange.
    public private(set) var exchange = ServerSynchronizationSignals()
    /// The switch a page tap started, while it is being applied: the restarted graph reopens the Synchronization
    /// page in that scene. Never persisted, so a switch applied later (at a pause, or at launch) opens nothing.
    public private(set) var interactiveSwitch: (scene: String, reason: LibraryRegistry.SwitchReason)?
    /// That switch or Keep only continues one requested earlier ("Stop playback and continue"): the reopened page
    /// announces nothing again (the logout was announced when it was made).
    public private(set) var interactiveSwitchContinues = false
    /// An attachment that failed while the page that started it was waiting.
    public var onFailure: (@MainActor (any Error) -> Void)?
    /// The person signed in again: the app's exchange continues.
    public var onSignedInAgain: (@MainActor () -> Void)?
    public enum Health: Equatable {
        case synced, waiting(Date?, ServerSynchronizationPage.Condition?), stopped(ServerSynchronizationPage.Condition)
    }
    public var onSyncHealth: ((Health) -> Void)?
    private var health: Health?
    private var checkLimit: Task<Void, Never>?
    /// A launch without a network can report a delay before the login and the last synchronization are read.
    private var delayAwaitsRefresh = false

    /// Tokens the logout cut-off could not remove from their Keychain item (PROTOCOL §15.4), recorded on
    /// disk by digest: a later retry, at the latest at the next launch, removes each only while the item still holds
    /// that same token, so it never deletes a later login.
    private let tokenRemovals: ServerTokenRemovals
    private var pendingTokenRemovals: [ServerTokenRemovals.Removal]
    /// Whether `pendingTokenRemovals` includes the journal on disk. Until it could be read (before the first unlock)
    /// the journal is never written, so a later write cannot forget a removal it holds.
    private var tokenRemovalsLoaded: Bool
    /// Whether `pendingTokenRemovals` holds changes the journal on disk does not have yet (a removal recorded while it
    /// could not be read or written): saved at the next chance, whether or not a Keychain removal succeeds then.
    private var tokenRemovalsUnsaved = false
    /// Background sign-outs started by logouts (tests wait for them).
    public private(set) var signOuts: [Task<Void, Never>] = []

    private var attachTasks: [String: Task<Void, Never>] = [:]
    /// Libraries `beginAttachment` is still creating: a graph start must not take them for interrupted ones.
    private var preparing: Set<String> = []
    /// A hand-over to a kept library is running (`handOver(to:)`).
    private var handingOver = false
    private var pendingSnapshots: [String: ServerAttachSnapshot] = [:]
    private var emptyConfirmed: Set<String> = []
    private var lastCheck: Date?
    private var appliedHead: ServerHead?
    private var checkGeneration = 0
    private var observers: [UUID: @MainActor () -> Void] = [:]

    public init(_ dependencies: Dependencies) {
        self.dependencies = dependencies
        registryFile = LibraryRegistryFile(root: dependencies.root)
        registry = (try? registryFile.read()) ?? LibraryRegistry()
        tokenRemovals = ServerTokenRemovals(root: dependencies.root)
        let saved = try? tokenRemovals.read()
        pendingTokenRemovals = saved ?? []
        tokenRemovalsLoaded = saved != nil
    }

    /// Reads the token-removal journal if it could not be read before, keeping the removals recorded meanwhile. Returns
    /// whether the journal may be written.
    private func loadTokenRemovals() -> Bool {
        guard !tokenRemovalsLoaded else { return true }
        guard let saved = try? tokenRemovals.read() else { return false }
        let merged = saved + pendingTokenRemovals.filter { !saved.contains($0) }
        if merged != saved { tokenRemovalsUnsaved = true }
        pendingTokenRemovals = merged
        tokenRemovalsLoaded = true
        return true
    }

    /// Writes the journal when it holds unsaved changes and could be read; a failed write keeps them unsaved.
    private func saveTokenRemovals() {
        guard loadTokenRemovals(), tokenRemovalsUnsaved else { return }
        if (try? tokenRemovals.write(pendingTokenRemovals)) != nil { tokenRemovalsUnsaved = false }
    }

    public var root: URL { dependencies.root }

    // MARK: - Observation

    @MainActor public final class Observation {
        fileprivate var cancel: (@MainActor () -> Void)?
        isolated deinit { cancel?() }
    }

    /// Calls `handler` after every change; observation ends when the returned object is released.
    public func observe(_ handler: @escaping @MainActor () -> Void) -> Observation {
        let id = UUID()
        observers[id] = handler
        let observation = Observation()
        observation.cancel = { [weak self] in _ = self?.observers.removeValue(forKey: id) }
        return observation
    }

    private func changed() { for handler in observers.values { handler() } }

    // MARK: - The page

    /// The Synchronization page's server-mode state. `otherProvider`: gpodder.net or Nextcloud is chosen.
    public func page(otherProvider: Bool) -> ServerSynchronizationPage {
        ServerSynchronizationPage.make(registry: registry, open: dependencies.openLibrary(), otherProvider: otherProvider,
                                       summaries: summaries, attachProgress: attachProgress, attachWaits: attachWaits, exchange: exchange,
                                       castBlocks: dependencies.castBlocks(), keepFailure: dependencies.keepFailure(),
                                       playbackHold: dependencies.playbackHold())
    }

    /// "Stop playback and continue": a switch or Keep waiting for playback, a resumption after an interruption
    /// included, goes ahead. Playback stops as Stop stops it (a pending resumption is given up, so a late end of the
    /// interruption plays nothing); the waiting operation then runs as soon as the activation rule's other conditions
    /// hold (`attemptKeep` runs whichever waits), checked and applied in one step against a newly admitted Play. A
    /// switch or Keep that runs at once follows this tap: the page reopens in `scene` after the restart.
    public func stopPlaybackAndContinue(scene: String?) async {
        if let saved = try? registryFile.read() { registry = saved }
        // A Keep follows a logout.
        let reason = registry.pendingSwitch?.reason ?? .logout
        interactiveSwitch = scene.map { ($0, reason) }
        interactiveSwitchContinues = true
        defer { interactiveSwitch = nil; interactiveSwitchContinues = false }
        await dependencies.stopPlayback()
        await dependencies.attemptKeep()
        changed()
    }

    /// Something outside the account service changed what the page shows (Cast, a Keep's outcome).
    public func pageChanged() { changed() }

    /// Reads the registry and every library's summary again (unsent changes, last synchronization, token).
    public func refresh() async {
        if let saved = try? registryFile.read() { registry = saved }
        let root = dependencies.root, provisioning = dependencies.provisioning, secrets = dependencies.secrets
        let entries = registry.libraries
        let previous = summaries
        let loaded = await Task.detached(priority: .utility) {
            var result: [String: ServerLibrarySummary] = [:]
            for entry in entries {
                let location = LibraryLocation(root: root, reference: .server(entry.id))
                let install = (try? provisioning.installID(of: location)) ?? (try? secrets.installIDs(of: entry.id))?.first
                let credential = install.flatMap { try? secrets.installation(library: entry.id, install: $0) }
                let summary = ServerLibrarySummary(entry: entry, unsentChanges: (try? provisioning.unsentChanges(of: location)) ?? 0,
                    lastSynchronization: ServerLibraryStatusFile(location: location).read(),
                    hasUsableToken: credential?.usableToken != nil)
                result[entry.id] = summary
            }
            return result
        }.value
        for var summary in loaded.values {
            let id = summary.entry.id
            // A report arrived while the reads were in flight: they add only what it could not know.
            guard summaries[id] == previous[id] else {
                if summaries[id]?.hasUsableToken == nil { summaries[id]?.hasUsableToken = summary.hasUsableToken }
                if summaries[id]?.lastSynchronization == nil { summaries[id]?.lastSynchronization = summary.lastSynchronization }
                continue
            }
            summary.speaksProtocol2 = summaries[id]?.speaksProtocol2 ?? false
            summaries[id] = summary
        }
        summaries = summaries.filter { registry.library($0.key) != nil }
        if delayAwaitsRefresh { reportDelay() }
        changed()
    }

    // MARK: - Sign-in (PROTOCOL §15.4–4)

    /// Step 1: `GET /v1/info` at the entered address.
    public func info(_ address: ServerAddress) async throws -> ServerInfo {
        try await dependencies.makeClient(address).info()
    }

    /// Steps 2–4. A kept library of this address and username lends its installation and transport nonce; signing in
    /// with them resumes it. Otherwise a fresh installation; one `installation_conflict` takes another fresh one.
    /// Several kept libraries may share the address and username (Start over and Replace library keep the older lineage,
    /// PROTOCOL §6.11, §17.16): the one `library` names (its own "Log in"), else the newest, signs in first; the one that resumes
    /// is the kept library of the authenticated server and account, and of the account's current library when the server
    /// names it (protocol 2: kept libraries are told apart by their log), under its own installation, signing in again with
    /// it when another candidate's authenticated. An older lineage stays inactive, and never lends its installation to a
    /// new library.
    public func signIn(_ address: ServerAddress, info: ServerInfo, username: String, password: String,
                       library: String? = nil) async throws -> ServerPendingSignIn {
        await refresh()
        let client = dependencies.makeClient(address)
        let candidates = registry.libraries.filter {
            $0.state == .inactive && $0.serverURL == address.string && $0.username.lowercased() == username.lowercased()
                && (library == nil || $0.id == library)
        }.sorted { $0.createdAt > $1.createdAt }
        func installation(_ kept: LibraryRegistry.ServerLibrary?) -> (install: String, nonce: String) {
            var installID = ContractIdentity.randomUUID(), nonce = ContractIdentity.randomUUID()
            if let kept, let install = try? dependencies.provisioning.installID(of: LibraryLocation(root: dependencies.root, reference: .server(kept.id))) {
                installID = install
                if let saved = try? dependencies.secrets.installation(library: kept.id, install: install) { nonce = saved.transportNonce }
            }
            return (installID, nonce)
        }
        func signIn(_ install: (install: String, nonce: String)) async throws -> (ServerSignIn, String) {
            do {
                return (try await client.signIn(username: username, password: password, installID: install.install,
                                                transportNonce: install.nonce, device: dependencies.device,
                                                protocolVersion: info.protocolVersion), install.nonce)
            } catch ServerClientError.installationConflict {
                // The ID is held by another physical install (a copy): a fresh installation, once (PROTOCOL §5).
                let fresh = ContractIdentity.randomUUID()
                return (try await client.signIn(username: username, password: password, installID: ContractIdentity.randomUUID(),
                                                transportNonce: fresh, device: dependencies.device,
                                                protocolVersion: info.protocolVersion), fresh)
            }
        }
        let first = candidates.first.map(installation)
        var (answer, nonce) = try await signIn(first ?? installation(nil))
        // The kept library of the server and account that signed in, and of its current library when the server names it.
        let account = candidates.filter { $0.serverID == info.serverID && $0.accountID == answer.accountID }
        let kept = account.first { answer.library == nil || logID(of: $0.id) == answer.library?.logID }
        let own = kept.map(installation)
        if let kept, let own, kept.id != candidates.first?.id, own.install != answer.installID {
            // Another candidate's installation authenticated: that sign-in goes, the matching library signs in with its own.
            await signOutQuietly(client, token: answer.token)
            (answer, nonce) = try await signIn(own)
        } else if kept == nil, let first, answer.installID == first.install {
            // A kept library's installation authenticated, and none resumes (another lineage, account or server): the
            // account's library attaches under a fresh one.
            await signOutQuietly(client, token: answer.token)
            (answer, nonce) = try await signIn(installation(nil))
        }
        let resume = kept.flatMap { kept in answer.installID == own?.install ? kept.id : nil }
        return ServerPendingSignIn(kind: resume.map { .resume(libraryID: $0) } ?? .firstAttachment, address: address,
                                   serverID: info.serverID, username: answer.username, accountID: answer.accountID,
                                   namespace: answer.namespace, installID: answer.installID, transportNonce: nonce,
                                   token: answer.token, device: dependencies.device)
    }

    /// Cancel on a confirmation: sign out (best effort) and forget the token.
    public func discard(_ pending: ServerPendingSignIn) async {
        await signOutQuietly(dependencies.makeClient(pending.address), token: pending.token)
    }

    /// Resume: store the token, mark the kept library `ready` and switch to it under the activation rule.
    public func confirmResume(_ pending: ServerPendingSignIn, scene: String?) async throws {
        guard case .resume(let id) = pending.kind else { throw ServerAccountError.noServerLibrary }
        try dependencies.secrets.saveInstallation(.init(transportNonce: pending.transportNonce, token: pending.token,
                                                        device: pending.device), library: id, install: pending.installID)
        try updateRegistry { registry in
            guard let index = registry.libraries.firstIndex(where: { $0.id == id }), registry.libraries[index].state == .inactive else {
                throw ServerAccountError.libraryInUse
            }
            registry.libraries[index].state = .ready
            registry.libraries[index].username = pending.username
        }
        await refresh()
        try await requestSwitch(.server(id), reason: .resume, scene: scene)
    }

    // MARK: - First attachment (PROTOCOL §15.4)

    /// Confirm on "Use the server's library": the library is registered `attaching`, its token stored and its
    /// database created in its own folder; the snapshot follows in the background.
    public func beginAttachment(_ pending: ServerPendingSignIn, scene: String?) async throws {
        guard pending.kind == .firstAttachment else { throw ServerAccountError.noServerLibrary }
        let id = ContractIdentity.randomUUID()
        preparing.insert(id)
        defer { preparing.remove(id) }
        let created = Int64((dependencies.clock().timeIntervalSince1970 * 1_000).rounded(.down))
        try updateRegistry { registry in
            registry.libraries.append(.init(id: id, serverURL: pending.address.string, serverID: pending.serverID,
                                            accountID: pending.accountID, username: pending.username, state: .attaching,
                                            createdAt: created))
        }
        do {
            try dependencies.secrets.saveInstallation(.init(transportNonce: pending.transportNonce, token: pending.token,
                                                            device: pending.device), library: id, install: pending.installID)
            let location = LibraryLocation(root: dependencies.root, reference: .server(id))
            try await dependencies.provisioning.provision(location, ServerLibraryProvision(
                libraryID: id, serverURL: pending.address.string, serverID: pending.serverID, accountID: pending.accountID,
                namespace: pending.namespace, username: pending.username, installID: pending.installID,
                deviceMarker: try dependencies.secrets.deviceMarker()))
        } catch {
            await signOutQuietly(dependencies.makeClient(pending.address), token: pending.token)
            try? await removeLibrary(id)
            throw error
        }
        preparing.remove(id)
        await refresh()
        startAttachment(id, scene: scene)
    }

    /// "Use empty library".
    public func confirmEmptyAccount(scene: String?) async {
        guard case .emptyAccount(let id) = question else { return }
        question = nil
        emptyConfirmed.insert(id)
        changed()
        guard let snapshot = pendingSnapshots.removeValue(forKey: id) else { startAttachment(id, scene: scene); return }
        attachTasks[id] = Task { [weak self] in
            await self?.finishAttachment(id, snapshot: snapshot, scene: scene)
            self?.attachmentEnded(id)
        }
    }

    /// Runs (or resumes) a library's attachment. One already running is not started twice, but the request is not
    /// lost: an attempt that is ending (it has just said it waits for space or a network) may already be past the point
    /// where it would notice, so the attachment runs again once it ends.
    private func startAttachment(_ id: String, scene: String?) {
        guard !preparing.contains(id) else { return }
        startAttachmentRequests += 1
        guard attachTasks[id] == nil else { attachAgain.insert(id); return }
        attachTasks[id] = Task { [weak self] in
            await self?.attach(id, scene: scene)
            self?.attachmentEnded(id)
        }
    }

    /// An attempt ended: one asked for meanwhile runs now (not after a cancellation: logout or expired background time).
    private func attachmentEnded(_ id: String) {
        attachTasks[id] = nil
        guard attachAgain.remove(id) != nil, !Task.isCancelled else { return }
        startAttachment(id, scene: nil)
    }

    private func attach(_ id: String, scene: String?) async {
        guard let entry = registry.library(id), entry.state == .attaching, let address = ServerAddress(stored: entry.serverURL) else { return }
        let location = LibraryLocation(root: dependencies.root, reference: .server(id))
        let install: String?, credential: ServerInstallationCredential?
        do {
            install = try dependencies.provisioning.installID(of: location)
            credential = try install.flatMap { try dependencies.secrets.installation(library: id, install: $0) }
        } catch {
            // Unreadable now (the Keychain before the first unlock, a busy database): kept for the next attempt.
            if scene != nil { onFailure?(error) }
            return
        }
        // Interrupted before its database or token existed: nothing to resume, nothing to keep.
        guard let install, let credential else {
            try? await removeLibrary(id)
            return
        }
        // Stopped for space: not tried again (the download reused, the library built again) until space grew.
        if let needed = spaceNeeded[id] {
            if let free = dependencies.disk.available(location.folder), free < needed { return }
            spaceNeeded[id] = nil
        }
        do {
            guard let token = credential.usableToken, let staging = location.staging else { throw ServerExchangeError.noToken }
            var download = ServerAttachSnapshotDownload(client: dependencies.makeClient(address), token: token,
                installID: install, folder: staging.appendingPathComponent("attach", isDirectory: true))
            download.network = dependencies.bulkNetwork
            download.disk = dependencies.disk
            let snapshot = try await download.run { items in
                await MainActor.run { [weak self] in
                    self?.attachProgress[id] = items
                    self?.attachWaits[id] = nil
                    self?.changed()
                }
            }
            if attachWaits.removeValue(forKey: id) != nil { changed() }
            try Task.checkCancellation()
            if snapshot.isEmptyAccount, !emptyConfirmed.contains(id) {
                pendingSnapshots[id] = snapshot
                question = .emptyAccount(libraryID: id)
                changed()
                return
            }
            // Started by the page's Confirm, the switch follows that tap: the page reopens after it.
            await finishAttachment(id, snapshot: snapshot, scene: scene)
        } catch is CancellationError {
        } catch let wait as ServerBulkNetworkWait {
            // Nothing was asked: it continues from its last page once the network may be used (a network change, the
            // page opening, the next graph start).
            attachWaits[id] = .network(wait.reason)
            watchBulkNetwork()
            changed()
        } catch let space as ServerInsufficientSpace {
            // The pages so far stay; the page opening or the next graph start tries again once space grew.
            waitForSpace(id, space, location: location)
        } catch {
            if let failure = error as? ServerExchangeError, failure == .noToken || [401, 403].contains(failure.status) {
                markRejected(id, install: install)
            }
            if scene != nil { onFailure?(error) }
            await refresh()
        }
    }

    /// The attachment waits for free space: the verified download stays, the library is not activated (nothing partial
    /// shows), and it is tried again once the shortfall plus 100 MB is free.
    private func waitForSpace(_ id: String, _ space: ServerInsufficientSpace, location: LibraryLocation) {
        attachWaits[id] = .space(shortfall: space.shortfall)
        if let free = dependencies.disk.available(location.folder) { spaceNeeded[id] = free + space.shortfall + 100_000_000 }
        changed()
    }

    /// While an attachment waits for a network it may use, every network change tries it again.
    private func watchBulkNetwork() {
        guard bulkNetworkWatcher == nil, let gate = dependencies.bulkNetwork else { return }
        let changes = gate.changes()
        bulkNetworkWatcher = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                let waiting = self.attachWaits.filter { if case .network = $0.value { true } else { false } }.map(\.key)
                if waiting.isEmpty { continue }
                guard await gate.bulkWaitReason() == nil else { continue }
                for id in waiting where self.registry.library(id)?.state == .attaching { self.startAttachment(id, scene: nil) }
            }
        }
    }

    /// Steps 4–8: the applier builds the library from the snapshot, then it is `ready` and the
    /// switch follows.
    private func finishAttachment(_ id: String, snapshot: ServerAttachSnapshot, scene: String?) async {
        guard let entry = registry.library(id), entry.state == .attaching, let address = ServerAddress(stored: entry.serverURL) else { return }
        let location = LibraryLocation(root: dependencies.root, reference: .server(id))
        do {
            guard let install = try dependencies.provisioning.installID(of: location),
                  let token = try dependencies.secrets.installation(library: id, install: install)?.usableToken else {
                throw ServerClientError.unauthorized
            }
            do {
                try await dependencies.applier.apply(snapshot, to: ServerAttachmentTarget(
                    location: location, libraryID: id, installID: install, token: token, client: dependencies.makeClient(address),
                    disk: dependencies.disk))
            } catch ServerAttachmentError.projectionUnavailable {
                waitingForProjection.insert(id)
                await refresh()
                return
            }
            try Task.checkCancellation()
            try ServerLibraryStatusFile(location: location).record(at: dependencies.clock(), successful: true)
            if let staging = location.staging { try? FileManager.default.removeItem(at: staging.appendingPathComponent("attach")) }
            attachProgress[id] = nil
            try updateRegistry { registry in
                guard let index = registry.libraries.firstIndex(where: { $0.id == id && $0.state == .attaching }) else {
                    throw CancellationError()
                }
                registry.libraries[index].state = .ready
            }
            await refresh()
            try await requestSwitch(.server(id), reason: .attach, scene: scene)
        } catch is CancellationError {
        } catch let space as ServerInsufficientSpace {
            waitForSpace(id, space, location: location)
            await refresh()
            await afterAttachSpaceWaitForTesting?()
        } catch {
            if scene != nil { onFailure?(error) }
            await refresh()
        }
    }

    // MARK: - Logout (PROTOCOL §15.4) and sign in again

    /// The changes the server has not confirmed (PROTOCOL §15.4, the logout dialog's count): the open library's unreceipted
    /// outbox entries plus its drafts. Some may have reached the server with the answer lost.
    public func unconfirmedChanges() async -> Int {
        guard let entry = currentLibrary() else { return 0 }
        let location = LibraryLocation(root: dependencies.root, reference: .server(entry.id))
        let provisioning = dependencies.provisioning
        return await Task.detached(priority: .userInitiated) { (try? provisioning.unsentChanges(of: location)) ?? 0 }.value
    }

    /// The page's Logout in server mode. An unfinished attachment is cancelled and its library
    /// removed. Otherwise the logout cut-off (PROTOCOL §15.4), with no step waiting for the network: the choice is
    /// recorded; sync stops; the installation's token is removed here; a background task signs out with that token
    /// only. Go back: this device's library follows under the activation rule, the server library's database,
    /// outbox and installation kept for logging in again. Keep: the Keep transaction runs under the same rule.
    public func logout(_ choice: ServerLogoutChoice = .goBack, scene: String?) async throws {
        await refresh()
        if let entry = registry.libraries.first(where: { $0.state == .attaching }), !opened(entry.id) {
            question = nil
            attachAgain.remove(entry.id)
            if let task = attachTasks.removeValue(forKey: entry.id) { task.cancel(); await task.value }
            if let address = ServerAddress(stored: entry.serverURL) {
                for install in (try? dependencies.secrets.installIDs(of: entry.id)) ?? [] {
                    if let token = try? dependencies.secrets.installation(library: entry.id, install: install)?.usableToken {
                        await signOutQuietly(dependencies.makeClient(address), token: token)
                    }
                }
            }
            try await removeLibrary(entry.id)
            return
        }
        guard let entry = currentLibrary() else { throw ServerAccountError.noServerLibrary }
        // Keep needs a library this device has used; a library still waiting to be switched to goes back.
        let choice: ServerLogoutChoice = entry.state == .active && opened(entry.id) ? choice : .goBack
        let location = LibraryLocation(root: dependencies.root, reference: .server(entry.id))
        // 1. Record the choice: from here on it survives a crash.
        switch choice {
        case .goBack:
            let time = Int64((dependencies.clock().timeIntervalSince1970 * 1_000).rounded(.down))
            try updateRegistry { registry in
                guard let index = registry.libraries.firstIndex(where: { $0.id == entry.id }) else { return }
                registry.libraries[index].state = .inactive
                try registry.recordSwitch(to: .standalone, reason: .logout, at: time)
            }
        case .keep:
            try LibraryKeep(.init(root: dependencies.root, secrets: dependencies.secrets, clock: dependencies.clock)).request(source: entry.id)
            if let saved = try? registryFile.read() { registry = saved }
        }
        // 2. Stop sync: nothing more is sent, and a response in flight is discarded.
        await dependencies.stopSync()
        // 3. Invalidate the token here, before anything could store a new one; the transport nonce stays.
        let token = invalidateToken(library: entry.id, location: location)
        // 4. Sign out, best effort, in the background, with that token and no other.
        if let token, let address = ServerAddress(stored: entry.serverURL) {
            let client = dependencies.makeClient(address)
            signOuts.append(Task { try? await client.signOut(token: token) })
        }
        exchange = ServerSynchronizationSignals()
        endSync()
        await refresh()
        // 5. Until the activation rule holds, the library stays the open one; what is done meanwhile is kept.
        switch choice {
        case .goBack: try await requestSwitch(.standalone, reason: .logout, scene: scene)
        case .keep:
            changed()
            // A Keep that runs at once follows this tap: the page reopens after the restart, as after a switch.
            interactiveSwitch = scene.map { ($0, .logout) }
            defer { interactiveSwitch = nil }
            await dependencies.attemptKeep()
        }
    }

    /// Reads and removes the installation's token from its Keychain item in one step (PROTOCOL §15.4). A failed removal is
    /// retried later only while the item still holds that same token.
    private func invalidateToken(library id: String, location: LibraryLocation) -> String? {
        guard let install = (try? dependencies.provisioning.installID(of: location)) ?? (try? dependencies.secrets.installIDs(of: id))?.first,
              var credential = try? dependencies.secrets.installation(library: id, install: install), let token = credential.token else { return nil }
        credential.token = nil; credential.device = nil; credential.rejected = false
        do { try dependencies.secrets.saveInstallation(credential, library: id, install: install) }
        catch {
            pendingTokenRemovals.append(.init(library: id, install: install, token: ServerTokenRemovals.digest(token)))
            tokenRemovalsUnsaved = true
            // Kept in memory for this run even if the record cannot be written; saved at the next chance.
            saveTokenRemovals()
        }
        return token
    }

    /// Retries the token removals the cut-off could not finish (at every graph start, so at launch), each only while
    /// its item still holds that token. An item that is gone or holds another token (a later login) ends the record
    /// untouched; an item that cannot be read or written keeps it for the next attempt.
    func retryTokenRemovals() {
        // A journal that cannot be read yet is retried at the next graph start, never rewritten without its removals.
        guard loadTokenRemovals() else { return }
        let before = pendingTokenRemovals
        pendingTokenRemovals.removeAll { pending in
            let stored: ServerInstallationCredential?
            do { stored = try dependencies.secrets.installation(library: pending.library, install: pending.install) } catch { return false }
            guard var credential = stored, let token = credential.token, ServerTokenRemovals.digest(token) == pending.token else { return true }
            credential.token = nil; credential.device = nil; credential.rejected = false
            return (try? dependencies.secrets.saveInstallation(credential, library: pending.library, install: pending.install)) != nil
        }
        if pendingTokenRemovals != before { tokenRemovalsUnsaved = true }
        saveTokenRemovals()
    }

    /// "Change login information" and "Sign in again": the library's own installation and transport nonce resume it,
    /// its unsent operations included (PROTOCOL §15.4). While an installation transition is planned (PROTOCOL §6.11) and the
    /// predecessor was replaced, the planned successor `T'` signs in with its own nonce instead, and the transition
    /// commits. An account that no longer has this library's history (the server replaced, the account made again
    /// under the same name: PROTOCOL §11) pauses the library with `lineage_unknown`; its token is not kept.
    public func signInAgain(password: String) async throws {
        guard let entry = currentLibrary(), entry.state == .active, opened(entry.id),
              let address = ServerAddress(stored: entry.serverURL) else { throw ServerAccountError.noServerLibrary }
        let location = LibraryLocation(root: dependencies.root, reference: .server(entry.id))
        var targets = try dependencies.provisioning.signInInstallations(of: location)
        guard !targets.isEmpty else { throw ServerAccountError.noServerLibrary }
        let client = dependencies.makeClient(address)
        let version = try await client.info().protocolVersion
        var signedIn: (answer: ServerSignIn, install: String, nonce: String)?
        var index = 0
        while signedIn == nil, index < targets.count {
            let target = targets[index]
            index += 1
            let nonce = target.transportNonce ?? (try? dependencies.secrets.installation(library: entry.id, install: target.installID))?.transportNonce
                ?? ContractIdentity.randomUUID()
            do {
                let answer = try await client.signIn(username: entry.username, password: password, installID: target.installID,
                                                     transportNonce: nonce, device: dependencies.device, protocolVersion: version)
                signedIn = (answer, target.installID, nonce)
            } catch let error as ServerClientError where error == .installationSuperseded || error == .installationConflict {
                // The installation was replaced (an already-superseded predecessor, PROTOCOL §6.10): its planned successor, or a
                // new installation the exchange plans now, continues.
                if index == targets.count, let fresh = await dependencies.newInstallation(), !targets.contains(fresh) { targets.append(fresh) }
                if index == targets.count { throw error }
            }
        }
        guard let signedIn else { throw ServerAccountError.noServerLibrary }
        let (answer, install, nonce) = signedIn
        guard answer.accountID == entry.accountID else {
            await signOutQuietly(client, token: answer.token)
            await dependencies.pauseSync(.lineageUnknown)
            exchange.pause = .lineageUnknown
            await refresh()
            publish(.synced)
            return
        }
        try dependencies.secrets.saveInstallation(.init(transportNonce: nonce, token: answer.token, device: dependencies.device),
                                                  library: entry.id, install: install)
        exchange.unreachable = false
        exchange.timedOut = false
        lastCheck = dependencies.clock()
        await refresh()
        publish(.synced)
        onSignedInAgain?()
    }

    /// "Start over with the server's library" (PROTOCOL §6.11 `lineage_unknown`), after the person signed in to the server's new
    /// lineage: this library becomes `inactive`, kept with its unsent changes (never discarded, PROTOCOL §5), and a first
    /// attachment begins (PROTOCOL §15.4), reusing downloads; nothing of the old lineage is replayed. The switch to the new
    /// library follows under the activation rule once it is ready.
    /// When the account's library is one this device keeps (signing in resumes it), that library is resumed instead, this one
    /// stepping aside as for any resume.
    public func startOver(_ pending: ServerPendingSignIn, scene: String?) async throws {
        guard let entry = currentLibrary(), entry.state == .active, opened(entry.id) else {
            throw ServerAccountError.noServerLibrary
        }
        try updateRegistry { registry in
            guard let index = registry.libraries.firstIndex(where: { $0.id == entry.id }) else { return }
            registry.libraries[index].state = .inactive
        }
        await dependencies.stopSync()
        exchange = ServerSynchronizationSignals()
        endSync()
        if case .resume = pending.kind { try await confirmResume(pending, scene: scene) }
        else { try await beginAttachment(pending, scene: scene) }
    }

    // MARK: - Handing over to a kept library (PROTOCOL §17.16)

    /// The inactive library this device keeps of `library`: same server and account as `entry`, and the same log.
    private func keptLibrary(of library: ServerAccountLibrary, besides entry: LibraryRegistry.ServerLibrary) -> LibraryRegistry.ServerLibrary? {
        registry.libraries.first {
            $0.id != entry.id && $0.state == .inactive && $0.serverID == entry.serverID && $0.accountID == entry.accountID
                && logID(of: $0.id) == library.logID
        }
    }

    /// The server log library `id` belongs to, read where it lives (its cursor): kept libraries of one account are told apart by
    /// it (PROTOCOL §17.16), at any moment, also before the summaries are read.
    private func logID(of id: String) -> String? {
        try? dependencies.provisioning.logID(of: LibraryLocation(root: dependencies.root, reference: .server(id)))
    }

    /// The open library met `lineage_unknown` naming the account's library, and this device keeps a library of it: Replace
    /// library was undone by restoring the backup taken before it (PROTOCOL §17.16). That library takes the open library's
    /// installation and its credential, and recovers on it before it sends anything (a successor of that installation
    /// carries its outbox, PROTOCOL §6.10, §6.11); the open library is kept, inactive, with what it has not sent; the switch
    /// follows under the activation rule. Nobody signs in. Each step can be repeated: an interruption before the registry
    /// records the switch leaves the open library active, and its next report hands over again.
    func handOver(to library: ServerAccountLibrary) async {
        guard !handingOver else { return }
        handingOver = true
        defer { handingOver = false }
        await refresh()
        guard case .server(let id) = dependencies.openLibrary(), let entry = registry.library(id), entry.state == .active,
              let target = keptLibrary(of: library, besides: entry) else { return }
        do {
            let location = LibraryLocation(root: dependencies.root, reference: .server(id))
            guard let install = try dependencies.provisioning.installID(of: location),
                  let credential = try dependencies.secrets.installation(library: id, install: install), credential.usableToken != nil else { return }
            try dependencies.secrets.saveInstallation(credential, library: target.id, install: install)
            try await dependencies.provisioning.handOver(LibraryLocation(root: dependencies.root, reference: .server(target.id)), installID: install)
            let time = Int64((dependencies.clock().timeIntervalSince1970 * 1_000).rounded(.down))
            try updateRegistry { registry in
                for index in registry.libraries.indices {
                    if registry.libraries[index].id == id { registry.libraries[index].state = .inactive }
                    if registry.libraries[index].id == target.id { registry.libraries[index].state = .ready }
                }
                try registry.recordSwitch(to: .server(target.id), reason: .resume, at: time)
            }
            await dependencies.stopSync()
            exchange = ServerSynchronizationSignals()
            endSync()
            // The installation is the other library's now.
            try? dependencies.secrets.removeInstallation(library: id, install: install)
            await refresh()
            try await requestSwitch(.server(target.id), reason: .resume, scene: nil)
        } catch {
            onFailure?(error)
            await refresh()
        }
    }

    // MARK: - The account check

    /// The visible page and startup share the same credential and head check. Only startup
    /// updates the registered device. Neither presents a cursor or starts an exchange.
    public func checkAccount(force: Bool = false, visible: Bool = false) async {
        guard let id = syncingLibraryID, let entry = registry.library(id),
              let address = ServerAddress(stored: entry.serverURL) else { return }
        let now = dependencies.clock()
        if !force, let lastCheck, now.timeIntervalSince(lastCheck) < Self.checkInterval { return }
        if visible, lastCheck.map({ now.timeIntervalSince($0) >= ServerSynchronizationPage.grace }) ?? true {
            beginChecking()
        }
        lastCheck = now
        checkGeneration += 1
        let generation = checkGeneration
        await refresh()
        guard generation == checkGeneration, syncingLibraryID == id, !Task.isCancelled else { return }
        // The wait may date from before a sleep: the exchange the activation starts, or the limit, ends the check.
        guard exchange.networkWait == nil else { return }
        let location = LibraryLocation(root: dependencies.root, reference: .server(id))
        let client = dependencies.makeClient(address).checkingStatus
        let install = try? dependencies.provisioning.installID(of: location)
        let credential = install.flatMap { try? dependencies.secrets.installation(library: id, install: $0) }
        defer { if generation == checkGeneration { changed() } }
        do {
            let info = try await client.info()
            guard generation == checkGeneration, !Task.isCancelled else { return }
            guard info.serverID == entry.serverID else { throw ServerClientError.notAServer }
            exchange.serverVersion = info.version
            guard let install, let token = credential?.usableToken else { exchange.checking = false; return }
            if !visible, var updated = credential, updated.device != dependencies.device {
                try await client.updateInstallation(token: token, device: dependencies.device)
                guard generation == checkGeneration else { return }
                updated.device = dependencies.device
                try dependencies.secrets.saveInstallation(updated, library: id, install: install)
            }
            let rows = try await client.installations(token: token)
            guard generation == checkGeneration, !Task.isCancelled else { return }
            guard let row = rows.first(where: { $0["current"]?.boolValue == true }) else { throw ServerClientError.notAServer }
            exchange.unreachable = false
            exchange.timedOut = false
            let last = summaries[id]?.lastSynchronization
            let head = row["sync_status"]?["head"]
            let matches = appliedHead.map { head?["log_id"]?.stringValue == $0.logID
                && head?["epoch"]?.integerValue == $0.epoch && head?["seq"]?.integerValue == $0.seq } ?? false
            // An older server has no head to compare. Trust only a clean previous exchange.
            let legacy = row["sync_status"] == nil && last?.lastFullySynced == last?.date && last?.successful == true
                && (health == nil || health == .synced) && !exchange.synchronizing
            guard matches || legacy, exchange.pause == nil, exchange.networkWait == nil,
                  (try? dependencies.provisioning.unsentChanges(of: location)) == 0 else { return }
        } catch {
            guard generation == checkGeneration, !Task.isCancelled else { return }
            switch error as? ServerClientError {
            case .unauthorized, .forbidden:
                if let install { markRejected(id, install: install) }
                summaries[id]?.hasUsableToken = false
            case .serverNeedsUpdate: exchange.pause = .serverNeedsUpdate
            case .appNeedsUpdate: exchange.pause = .appNeedsUpdate
            default: exchange.unreachable = error as? ServerClientError == .unreachable
            }
            reportDelay()
            return
        }
        let file = ServerLibraryStatusFile(location: location)
        try? file.record(at: dependencies.clock(), successful: true)
        summaries[id]?.lastSynchronization = file.read()
        publish(.synced)
    }

    private func beginChecking() {
        exchange.checking = true
        checkLimit?.cancel()
        checkLimit = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let self, exchange.checking else { return }
            exchange.checking = false
            changed()
        }
    }

    /// Later stages (the exchange, recovery, the log) report what the page explains: pauses, recovery, reachability
    /// and the "needs attention" items.
    public func update(signals: ServerSynchronizationSignals) {
        guard signals != exchange else { return }
        exchange = signals
        changed()
    }

    /// The person opened the Synchronization log: the status line's note of changes a restore couldn't recover goes
    /// (PROTOCOL §17.14). The caller has cleared the library's own note (`ServerSyncLog.noteSeen`).
    public func synchronizationLogSeen() {
        guard exchange.unrecoveredChanges > 0 else { return }
        exchange.unrecoveredChanges = 0
        changed()
    }

    /// Why the open library's exchange cannot run now, or nil once it can (`ServerSyncScheduler.networkWait`). Only the
    /// page's waiting status changes: never a pause, the last synchronization or the unsent changes.
    public func networkWaitChanged(_ wait: ServerNetworkWait?, deferred: Bool = false) {
        exchange.networkWait = wait
        if deferred { reportDelay() }
        changed()
    }

    /// What the open library's exchange reported: the page's status (PROTOCOL §15.5), its last synchronization, its
    /// unsent changes, and "Sign in again" when the server refused the token. Updates only the page's state.
    public func exchangeReported(_ report: ServerExchangeReport) {
        guard case .server(let id) = dependencies.openLibrary(), let entry = registry.library(id), entry.state == .active else { return }
        let location = LibraryLocation(root: dependencies.root, reference: .server(id))
        // A cancelled exchange, or one whose network sync may not use, tells nothing about the server: only what is
        // unsent may have changed.
        if !report.cancelled { appliedHead = report.confirmableHead }
        if report.cancelled || report.networkNotPermitted {
            if var summary = summaries[id] { summary.unsentChanges = report.unsentChanges; summaries[id] = summary; changed() }
            return
        }
        var signals = exchange
        // A stored state says nothing about reachability; an exchange does.
        if !report.stateOnly {
            signals.synchronizing = !report.fullySynced
            if report.fullySynced || report.delayed { signals.checking = false }
            signals.unreachable = report.unreachable
            signals.timedOut = report.timedOut && !report.unreachable
            signals.waitingForBackground = report.waitingForBackground
            signals.insufficientSpace = report.insufficientSpace
            signals.fullSynchronizing = report.fullSynchronizationHolds
            signals.fullSynchronizationWaits = report.fullSynchronizationWaitsForNetwork
            signals.recoveryNetworkWait = report.recoveryWaitsForNetwork
        }
        signals.attentionItems = report.attentionItems
        signals.unrecoveredChanges = report.unrecoveredChanges
        signals.recovery = switch report.recovery {
        case .running?: .running
        case .waiting?: .waiting
        case .incomplete?: .incomplete
        case nil: nil
        }
        signals.libraryReplacedAt = report.accountLibrary?.replacedDate
        switch report.pause {
        case .versionUnsupported?: signals.pause = report.appNeedsUpdate ? .appNeedsUpdate : .serverNeedsUpdate
        case .lineageUnknown?: signals.pause = .lineageUnknown
        case .lineageMismatch?: signals.pause = .serverRestored
        case .transportConflict?: signals.pause = .sharedInstallation
        case .dependencyLost?: signals.pause = .serverLostChanges
        case .changeTooLarge?: signals.pause = .changeTooLarge
        case .changeRefused?: signals.pause = .changeRefused
        case .signIn?, nil: signals.pause = nil
        }
        var summary = summaries[id] ?? ServerLibrarySummary(entry: entry)
        summary.unsentChanges = report.unsentChanges
        summary.speaksProtocol2 = report.speaksProtocol2
        if report.pause == .signIn {
            if let install = try? dependencies.provisioning.installID(of: location) { markRejected(id, install: install) }
            summary.hasUsableToken = false
        }
        // "Successful (…)" after an exchange that completed, "Failed (…)" after one the server or the phone failed;
        // an unreachable server, or one that did not answer in time, says "Waiting for the server" instead, a busy server
        // that asked to come back later failed nothing, and a pause explains itself. While a recovery runs, an exchange
        // that leaves it running records nothing: the page says "Restoring synchronization" until one ends it.
        let failed = report.error != nil
            || (report.retryAfter != nil && !report.unreachable && !report.timedOut && !report.serverBusy && report.pause == nil)
        let successful = report.completed && report.recovery != .running
        if successful || failed {
            let file = ServerLibraryStatusFile(location: location)
            try? file.record(at: dependencies.clock(), successful: successful, fullySynced: report.fullySynced)
            summary.lastSynchronization = file.read()
        }
        summaries[id] = summary
        exchange = signals
        changed()
        // The account's library is one this device keeps (Replace library undone): that library takes over, nobody signs in.
        if let library = report.accountLibrary, keptLibrary(of: library, besides: entry) != nil {
            Task { await handOver(to: library) }
            return
        }
        if report.fullySynced { publish(.synced) }
        else if report.delayed { reportDelay() }
    }

    private func reportDelay() {
        let page = page(otherProvider: false)
        delayAwaitsRefresh = page.library?.hasUsableToken == nil
        guard !delayAwaitsRefresh else { return }
        if let condition = page.condition, condition.requiresAction { publish(.stopped(condition)) }
        else { publish(.waiting(page.lastFullySynced, page.condition)) }
    }

    private func publish(_ next: Health) {
        exchange.checking = false
        delayAwaitsRefresh = false
        if next == .synced { exchange.synchronizing = false }
        guard health != next else { return }
        health = next
        onSyncHealth?(next)
    }

    private func endSync() {
        appliedHead = nil
        checkGeneration += 1
        publish(.synced)
    }

    /// Background processing time: an unfinished first attachment continues. Returns whether none is left.
    /// Attachment work this call starts belongs to its background time: when the caller is cancelled (the time
    /// expired) that work is cancelled too, and resumes from its durable state later. An attachment already running
    /// for the page is not this call's and is left alone.
    public func continueAttachments() async -> Bool {
        await refresh()
        var owned: [Task<Void, Never>] = []
        for entry in registry.libraries where entry.state == .attaching && !waitingForProjection.contains(entry.id) && question == nil
            && attachTasks[entry.id] == nil {
            startAttachment(entry.id, scene: nil)
            if let task = attachTasks[entry.id] { owned.append(task) }
        }
        await withTaskCancellationHandler {
            for task in owned { await task.value }
        } onCancel: {
            for task in owned { task.cancel() }
        }
        return !hasUnfinishedAttachment
    }

    /// A first attachment is not finished (processing background tasks are scheduled for it).
    public var hasUnfinishedAttachment: Bool { registry.libraries.contains { $0.state == .attaching } }

    private func markRejected(_ id: String, install: String) {
        guard var credential = try? dependencies.secrets.installation(library: id, install: install) else { return }
        credential.rejected = true
        try? dependencies.secrets.saveInstallation(credential, library: id, install: install)
    }

    // MARK: - Kept libraries (PROTOCOL §15.5)

    /// "Remove library": its folder (database, downloads), tokens and Keychain feed credentials. Only a kept
    /// (inactive) library; an interrupted removal finishes at the next graph start.
    public func removeKeptLibrary(_ id: String) async throws {
        guard let entry = registry.library(id), entry.state == .inactive || entry.state == .removing, !opened(id) else {
            throw ServerAccountError.libraryInUse
        }
        try await removeLibrary(id)
    }

    private func removeLibrary(_ id: String) async throws {
        // Under the library gate (PROTOCOL §11.5): no export reads it while it goes.
        let gate = dependencies.gate
        await gate.acquireExclusive()
        defer { gate.releaseExclusive() }
        try updateRegistry { registry in
            guard let index = registry.libraries.firstIndex(where: { $0.id == id }) else { return }
            registry.libraries[index].state = .removing
        }
        let location = LibraryLocation(root: dependencies.root, reference: .server(id))
        try await dependencies.provisioning.discardFeedCredentials(of: location)
        try dependencies.secrets.removeLibrary(id)
        if !LibraryLocation.isAbsent(location.folder) { try FileManager.default.removeItem(at: location.folder) }
        try updateRegistry { registry in registry.libraries.removeAll { $0.id == id } }
        attachProgress[id] = nil; attachWaits[id] = nil; attachAgain.remove(id); waitingForProjection.remove(id); emptyConfirmed.remove(id); pendingSnapshots[id] = nil
        if question == .emptyAccount(libraryID: id) { question = nil }
        await refresh()
    }

    // MARK: - Previous libraries (PROTOCOL §15.4)

    /// "Remove library" of a previous library: under the library gate, marked `removing` in the registry, its
    /// Keychain feed credentials deleted (their IDs read through the read-only reader), then its folder. It never
    /// follows a path a row names outside its own folder. An interrupted removal finishes at the next graph start.
    public func removePreviousLibrary(_ id: String) async throws {
        let gate = dependencies.gate
        await gate.acquireExclusive()
        defer { gate.releaseExclusive() }
        guard registry.previousLibrary(id) != nil || (try? registryFile.read())?.previousLibrary(id) != nil else { return }
        try updateRegistry { registry in
            guard let index = registry.previous.firstIndex(where: { $0.id == id }) else { return }
            registry.previous[index].state = .removing
        }
        let location = PreviousLibraryLocation(root: dependencies.root, id: id)
        let vault = dependencies.feedVault()
        try await Task.detached(priority: .userInitiated) {
            if !LibraryLocation.isAbsent(location.database) {
                let reader = try LibrarySQLite(readingOnly: location.database)
                let ids = try reader.transaction(write: false) {
                    try reader.rows("SELECT credential_id FROM feed_credentials UNION SELECT credential_id FROM feed_credential_cleanup").compactMap {
                        $0[0].text.flatMap(UUID.init(uuidString:))
                    }
                }
                try? reader.close()
                for credential in ids { try vault.remove(id: credential) }
            }
            if !LibraryLocation.isAbsent(location.folder) { try FileManager.default.removeItem(at: location.folder) }
        }.value
        try updateRegistry { registry in registry.previous.removeAll { $0.id == id } }
        changed()
    }

    // MARK: - Graph start

    /// At every graph start: finishes an interrupted removal, resumes an interrupted attachment, and checks the open
    /// server library's account.
    public func graphStarted() {
        Task { [weak self] in
            guard let self else { return }
            await refresh()
            retryTokenRemovals()
            for previous in registry.previous where previous.state == .removing {
                try? await removePreviousLibrary(previous.id)
            }
            for entry in registry.libraries where entry.state == .removing && !opened(entry.id) && !preparing.contains(entry.id) {
                try? await removeLibrary(entry.id)
            }
            for entry in registry.libraries where entry.state == .attaching && !waitingForProjection.contains(entry.id) {
                startAttachment(entry.id, scene: nil)
            }
            await checkAccount(force: true)
        }
    }

    /// The page opened: resume a stalled attachment. The visible page refreshes the open library.
    public func pageOpened() {
        if syncingLibraryID != nil {
            beginChecking()
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await refresh()
            for entry in registry.libraries where entry.state == .attaching && !waitingForProjection.contains(entry.id) && question == nil {
                startAttachment(entry.id, scene: nil)
            }
            await checkAccount()
        }
    }

    // MARK: - Helpers

    /// The open server library while it is the one that syncs (active): the sync provider Settings → Notifications'
    /// "Synchronization failed" belongs to.
    public var syncingLibraryID: String? {
        guard case .server(let id) = dependencies.openLibrary(), registry.library(id)?.state == .active else { return nil }
        return id
    }

    /// The attaching, ready or active library (at most one, PROTOCOL §11.5).
    func currentLibrary() -> LibraryRegistry.ServerLibrary? {
        if case .server(let id) = dependencies.openLibrary(), let entry = registry.library(id), entry.state == .active { return entry }
        return registry.libraries.first { $0.state == .ready || $0.state == .active }
    }

    private func opened(_ id: String) -> Bool { dependencies.openLibrary() == .server(id) }

    private func updateRegistry(_ change: (inout LibraryRegistry) throws -> Void) throws {
        registry = try registryFile.update(change)
    }

    private func requestSwitch(_ target: LibraryReference, reason: LibraryRegistry.SwitchReason, scene: String?) async throws {
        interactiveSwitch = scene.map { ($0, reason) }
        defer { interactiveSwitch = nil }
        try await dependencies.requestSwitch(target, reason, scene)
        if let saved = try? registryFile.read() { registry = saved }
        changed()
    }

    /// Best effort, bounded: the token is forgotten whatever the server answers.
    private func signOutQuietly(_ client: ServerClient, token: String) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await client.signOut(token: token) }
            group.addTask { try? await Task.sleep(for: .seconds(5)) }
            await group.next()
            group.cancelAll()
        }
    }
}
