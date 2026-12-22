import XCTest

/// The phone, the pinned server and another device of the same account (PROTOCOL §15.4, §16), through Settings →
/// Synchronization and the ordinary screens. The fixture (`serve-ntp-server-fixture.py`) runs the server, stands between it
/// and the phone, and plays the other device.
@MainActor final class ServerSynchronizationJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString
    private let password = "journey-password-1"
    private var server: String { fixtureURL("server") }
    private var control: URL { URL(string: fixtureURL("ntp-server"))! }

    override func setUp() { continueAfterFailure = false }

    // MARK: - The server and the other device

    private struct Account { let username: String; let id: String }

    @discardableResult private func call(_ method: String, _ path: String, _ body: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: control.appendingPathComponent(path), timeoutInterval: 300)
        request.httpMethod = method
        if method == "POST" { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await URLSession.shared.data(for: request)
        let answer = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        XCTAssertTrue((200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0), "\(path): \(answer)")
        return answer
    }

    /// A fresh account, with the `mixed` Android library imported as on the server's web page unless it stays empty.
    private func account(empty: Bool = false) async throws -> Account {
        try await call("GET", "ready")
        try await reachable(true)
        let answer = try await call("POST", "accounts", ["password": password, "import": empty ? NSNull() : "TestSupport/Data/subscriptions-screen/databases/mixed.db"])
        return Account(username: try XCTUnwrap(answer["username"] as? String), id: try XCTUnwrap(answer["account_id"] as? String))
    }

    /// The account's other device: it signs in, pulls and listens. `name` tells two of them apart.
    @discardableResult private func other(_ action: String, _ body: [String: Any] = [:], name: String = "") async throws -> [String: Any] {
        try await call("POST", "device/\(library.prefix(8))\(name)/\(action)", body)
    }

    /// Waits until the other device has the episode `title` as `condition` asks.
    private func otherDeviceHas(_ title: String, _ what: String, name: String = "", file: StaticString = #filePath, line: UInt = #line,
                                _ condition: ([String: Any]) -> Bool) async throws {
        let deadline = Date().addingTimeInterval(90)
        var last: [String: Any]?
        while Date() < deadline {
            last = (try await other("pull", name: name)["episodes"] as? [[String: Any]] ?? []).first { $0["title"] as? String == title }
            if let last, condition(last) { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTFail("\(what): \(title) is \(String(describing: last))", file: file, line: line)
    }

    /// Cuts the phone off from the server, or lets it through again. The next test starts let through (`account`).
    private func reachable(_ on: Bool) async throws {
        try await call("POST", "door", ["open": on])
    }

    // MARK: - The phone

    private func openSynchronization() { app.openSettings("prefScreenSynchronization") }

    private func signIn(_ account: Account) {
        for control in ["preference_synchronization_description", "syncProvider-server"] { app.tap(control) }
        app.fill("serverHost", server); app.tap("serverProceed")
        app.fill("serverUsername", account.username); app.fill("serverPassword", password, secure: true)
        app.tap("serverLogin")
        app.dismissSavePasswordPrompt(timeout: 2)
        app.tap("serverAttachConfirm", timeout: 60)
    }

    private func expectLoggedIn(_ account: Account) {
        let row = app.buttons["pref_synchronization_logout"]
        XCTAssertTrue(row.waitUntil("value CONTAINS %@", "Logged in as \(account.username) on \(server).", timeout: 90), app.debugDescription)
    }

    private func expectSynced(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let status = app.descendants(matching: .any)["ntp_server_status"], sync = app.buttons["pref_synchronization_sync"]
        XCTAssertTrue(status.waitUntil("label == %@", "Fully synced", timeout: 120), "\(what)\n\(app.debugDescription)", file: file, line: line)
        XCTAssertTrue(sync.waitUntil("NOT (value CONTAINS %@)", "not yet synchronized", timeout: 60), what, file: file, line: line)
        XCTAssertFalse(app.secureTextFields["feedPassword"].exists, "\(what): nobody is asked for the password", file: file, line: line)
    }

    private func podcast(_ title: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'subscriptionFeed-' AND label CONTAINS %@", title)).firstMatch
    }

    private func expectLibrary(_ shown: String, not hidden: String, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        app.open("Subscriptions")
        XCTAssertTrue(podcast(shown).waitUntilExists(timeout: 60), "\(what)\n\(app.debugDescription)", file: file, line: line)
        XCTAssertFalse(podcast(hidden).exists, "\(what): \(hidden) is the other library's", file: file, line: line)
    }

    /// Adds an episode of the account's podcast "Zebra" to the queue from the podcast's page.
    private func queue(_ title: String) {
        app.open("Subscriptions")
        let feed = podcast("Zebra"), row = app.episode(title), list = app.scrollViews["libraryContent"]
        XCTAssertTrue(feed.waitUntilExists(timeout: 30), app.debugDescription)
        for _ in 0..<8 where !feed.isRevealed(in: app) { list.swipeUp() }
        feed.tapWhenSettled()
        XCTAssertTrue(row.waitUntilExists(timeout: 30), app.debugDescription)
        for _ in 0..<5 where !row.isRevealed(in: app) { list.swipeUp() }
        row.press(forDuration: 0.7); app.tap("addQueue")
    }

    // MARK: - Journeys

    /// What is done here reaches the account's other device and what is done there arrives here: the queue both ways, a
    /// position heard here, and one heard there, which the paused player takes and Play goes on from. The last change
    /// reaches the server although the person leaves the app at once.
    func testChangesAndListeningGoBothWays() async throws {
        let account = try await account()
        app.launch(library: library)
        openSynchronization(); signIn(account)
        expectLoggedIn(account); expectSynced("attached")
        try await other("login", ["username": account.username, "password": password])

        queue("Episode 13")
        try await otherDeviceHas("Episode 13", "queued here") { $0["in_queue"] as? Bool == true }
        let there = try await other("play", ["title": "Episode 13", "position_ms": 0])
        try await other("end", ["session": XCTUnwrap(there["session"]), "position_ms": 60_000, "completed": true])
        app.open("Queue")
        XCTAssertTrue(app.episode("Episode 13").waitUntilGone(timeout: 90), "completed there, it leaves the queue here")

        app.subscribe(to: fixtureURL("app-playback") + "/feed.xml?mode=download&run=\(library)")
        let action = app.action("download episode")
        action.tapWhenSettled(); action.expect(label: "Play", timeout: 90); action.tapWhenSettled()
        app.tap("miniPlayerOpen")
        app.waitPlayerPosition("it plays") { $0 >= 3 }
        app.tap("playerPlay")
        let play = app.buttons["playerPlay"]
        play.expect(label: "Play")
        let paused = app.playerSeconds
        try await otherDeviceHas("download episode", "paused here at \(paused) s") { abs(($0["position"] as? Int ?? 0) / 1_000 - paused) <= 1 }
        let listening = try await other("play", ["title": "download episode", "position_ms": 600_000])
        try await other("checkpoint", ["session": XCTUnwrap(listening["session"]), "position_ms": 900_000])
        app.waitPlayerPosition("the paused player takes the other device's position", timeout: 90) { $0 == 900 }
        XCTAssertEqual(play.label, "Play", "it never plays by itself")
        app.tap("playerPlay")
        app.waitPlayerPosition("plays on from there") { $0 >= 903 && $0 < 960 }
        app.tap("playerPlay")
        try await otherDeviceHas("download episode", "heard on here") { ($0["position"] as? Int ?? 0) >= 903_000 }
        app.tap("playerCollapse")

        queue("Episode 12")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.state == .runningBackgroundSuspended)
        try await otherDeviceHas("Episode 12", "queued just before leaving the app") { $0["in_queue"] as? Bool == true }
    }

    /// Two libraries on one phone. Signing in while an episode plays waits for the pause. An export
    /// asks which library. Logging out goes back to this
    /// phone's own library, unchanged; signing in again resumes the account's. "Keep using this library" at logout makes
    /// the account's library this phone's own, which a relaunch keeps.
    func testSigningInAndOutNeverLosesEitherLibrary() async throws {
        keepLocalFilesSeeded(removing: [LocalFilesStorage.databaseExport])
        let account = try await account(), own = "Controlled inbox cleanup"
        app.launch(library: library, ["-test-list-inbox-cleanup"])
        func ownQueue() -> [String] {
            app.open("Queue")
            XCTAssertTrue(app.episode("Inbox cleanup survivor").waitUntilExists(timeout: 20))
            return app.buttons.matching(NSPredicate(format: "identifier MATCHES 'episode-[0-9]+'")).allElementsBoundByIndex
                .map { "\($0.label): \(($0.value as? String) ?? "")" }
        }
        app.open("Queue")
        app.action("Inbox cleanup survivor").tapWhenSettled()
        let mini = app.buttons["miniPlayerPlay"]
        mini.expect(label: "Pause")
        openSynchronization(); signIn(account)
        let status = app.descendants(matching: .any)["ntp_server_status"]
        status.expect(label: "Server library ready", timeout: 90)
        status.expect(value: "It will be used when playback is paused or stopped.")
        app.tap("toolbarBack"); app.tap("toolbarBack")
        mini.expect(label: "Pause")
        app.open("Subscriptions")
        XCTAssertTrue(podcast(own).exists, "this phone's library is shown while it plays")
        app.tap("miniPlayerPlay")
        expectLibrary("Zebra", not: own, "paused, the account's library is used")
        queue("Episode 12")
        app.openSettings("Backup & restore", "databaseExport", "exportOwnLibrary")
        let save = app.buttons["DOCPicker.actionButton"], kind = LocalFilesStorage.databaseExport
        XCTAssertTrue(save.waitUntilExists(timeout: 20), app.debugDescription)
        app.openLocalFilesRoot(); save.tapWhenSettled()
        XCTAssertTrue(app.staticTexts["Export successful"].waitUntilExists(timeout: 60), app.debugDescription)
        let exported = try LocalFilesStorage.backupSummary(XCTUnwrap(LocalFilesStorage.items(prefix: kind.prefix, suffix: kind.suffix).last))
        XCTAssertEqual(exported.feeds, [own], "asked which library, this phone's own is exported")

        func logOut(_ choice: String) {
            openSynchronization(); expectLoggedIn(account); expectSynced("before the logout")
            app.tap("pref_synchronization_logout"); app.tap(choice)
            XCTAssertTrue(app.buttons["preference_synchronization_description"].waitUntil("label == %@", "Choose synchronization provider", timeout: 90))
        }
        logOut("serverLogoutGoBack")
        expectLibrary(own, not: "Zebra", "this phone's library after the logout")
        let queued = ownQueue()
        XCTAssertEqual(queued.count, 2)
        XCTAssertTrue(queued.allSatisfy { $0.contains("Marked as favorite") }, "\(queued)")

        openSynchronization(); signIn(account); expectLoggedIn(account); expectSynced("signed in again")
        expectLibrary("Zebra", not: own, "the account's library again")
        app.open("Queue")
        XCTAssertTrue(app.episode("Episode 12").waitUntilExists(timeout: 20), "with the change made in it")

        logOut("serverLogoutKeep")
        app.terminate(); app.launch(library: library)
        expectLibrary("Zebra", not: own, "the kept library after a relaunch")
        app.open("Queue")
        XCTAssertTrue(app.episode("Episode 12").waitUntilExists(timeout: 20))
        openSynchronization()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "ntp_server_previous_library-")).firstMatch
            .waitUntilExists(timeout: 20), "the library from before is still on the phone")
    }

    /// Synchronization recovers without the person (PROTOCOL §17): a change made while the server can't be reached waits,
    /// and is merged by itself when the server is back a month later with the account's history compacted; a server restored
    /// from an earlier backup gets back what it lost.
    func testSynchronizationRecoversByItselfAfterAMonthAwayAndARestore() async throws {
        let account = try await account()
        app.launch(library: library)
        openSynchronization(); signIn(account)
        expectLoggedIn(account); expectSynced("attached")
        let backup = "journey-\(library)"
        try await call("POST", "server/backup", ["name": backup])

        try await reachable(false)
        queue("Episode 12")
        openSynchronization()
        app.buttons["pref_synchronization_sync"].expect(value: "1 change not yet synchronized", timeout: 60)
        XCUIDevice.shared.press(.home)
        // The server was off for 31 days by its clock; back, its overdue daily job compacts the account.
        try await call("POST", "server/clock", ["hours": 31 * 24])
        let deadline = Date().addingTimeInterval(120)
        var compacted = false
        while !compacted, Date() < deadline {
            let accounts = (try await call("GET", "server/service")["compaction"] as? [String: Any])?["accounts"] as? [[String: Any]] ?? []
            compacted = accounts.contains { $0["account_id"] as? String == account.id && ($0["last_at"] as? Int ?? 0) > 0 }
            if !compacted { try await Task.sleep(for: .milliseconds(300)) }
        }
        XCTAssertTrue(compacted, "the daily job compacted the account")
        try await reachable(true)
        app.activate()
        expectSynced("merged by itself")
        app.tap("ntp_server_log")
        let merged = "The server was unavailable for 31 of the 31 days since this iPhone last synchronized; its 1 change was merged."
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND value BEGINSWITH %@", "serverSyncLogRow", merged))
            .firstMatch.waitUntilExists(timeout: 30), app.debugDescription)
        app.tap("toolbarBack")

        try await call("POST", "server/restore", ["name": backup])
        app.tap("pref_synchronization_sync")
        try await other("login", ["username": account.username, "password": password], name: "-after")
        try await otherDeviceHas("Episode 12", "the restored server has it again", name: "-after") { $0["in_queue"] as? Bool == true }
        expectSynced("recovered")
        app.open("Queue")
        XCTAssertTrue(app.episode("Episode 12").waitUntilExists(timeout: 20), "the phone keeps it")
    }

    private var status: XCUIElement { app.descendants(matching: .any)["ntp_server_status"] }
    /// The button of the earlier library listed under "Libraries on this device".
    private func earlierLibrary(_ action: String) {
        app.tap("ntp_server_libraries", timeout: 60)
        let button = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "keptLibrary\(action)-")).firstMatch
        XCTAssertTrue(button.waitUntilExists(timeout: 10), app.debugDescription)
        button.tapWhenSettled()
    }

    /// An account without podcasts asks before the phone uses it. The password then changes elsewhere: the phone says so,
    /// takes the new one and goes on, and its log can be shared. After a logout the account's library waits on the phone: logged into again from
    /// there, or removed.
    func testAnEmptyAccountANewPasswordAndTheLibraryLeftBehind() async throws {
        let account = try await account(empty: true)
        app.launch(library: library)
        openSynchronization(); signIn(account)
        app.tap("serverUseEmptyLibrary", timeout: 60)
        expectLoggedIn(account); expectSynced("attached")

        try await call("POST", "accounts/\(account.id)/password", ["password": "journey-password-2"])
        app.terminate(); app.launch(library: library); openSynchronization()
        status.expect(value: "Sign in again")
        XCTAssertEqual(status.label, "Not fully synced")
        status.tapWhenSettled()
        XCTAssertEqual(app.textFields["feedUsername"].value as? String, account.username)
        app.fill("feedPassword", "journey-password-2", secure: true); app.tap("serverPasswordConfirm")
        app.dismissSavePasswordPrompt(timeout: 2)
        status.expect(label: "Fully synced", timeout: 60)
        app.tap("ntp_server_log"); app.tap("serverSyncLogShare")
        XCTAssertTrue(app.otherElements["ActivityListView"].waitUntilExists(timeout: 15), app.debugDescription)
        app.closeShareSheet(); app.tap("toolbarBack")

        app.tap("pref_synchronization_logout"); app.tap("serverLogoutGoBack")
        app.buttons["ntp_server_libraries"].expect(value: "1 library", timeout: 60)
        earlierLibrary("Login")
        XCTAssertEqual(app.textFields["serverUsername"].value as? String, account.username)
        app.fill("serverPassword", "journey-password-2", secure: true); app.tap("serverLogin")
        app.dismissSavePasswordPrompt(timeout: 2)
        app.tap("serverAttachConfirm", timeout: 60)
        expectLoggedIn(account); expectSynced("the same library again")

        app.tap("pref_synchronization_logout"); app.tap("serverLogoutGoBack")
        earlierLibrary("Remove"); app.tap("keptLibraryRemoveConfirm")
        XCTAssertTrue(app.buttons["ntp_server_libraries"].waitUntilGone(timeout: 30), "removed")
    }

    /// The account's library is replaced on the server (Replace library) while this phone has a change the server never got.
    /// The phone stops, keeps its library and offers to start over; started over, it has the new library, and the earlier one
    /// can still be exported. Undone on the server, the earlier library comes back by itself, with the change.
    func testReplaceLibraryAndItsUndoLoseNothing() async throws {
        keepLocalFilesSeeded(removing: [LocalFilesStorage.databaseExport])
        let account = try await account()
        app.launch(library: library)
        openSynchronization(); signIn(account)
        expectLoggedIn(account); expectSynced("attached")
        let backup = "replaced-\(library)"
        try await reachable(false)
        queue("Episode 13")
        try await call("POST", "accounts/replace", ["username": account.username, "password": password, "backup": backup,
                                                    "import": "TestSupport/Data/subscriptions-screen/databases/nulltitle.db"])
        try await reachable(true)

        openSynchronization(); app.tap("pref_synchronization_sync")
        status.expect(value: "Sign in again", timeout: 90); status.tapWhenSettled()
        app.fill("feedPassword", password, secure: true); app.tap("serverPasswordConfirm")
        app.dismissSavePasswordPrompt(timeout: 2)
        status.expect(value: "This library and its changes are kept on this device.", timeout: 90)
        XCTAssertTrue((status.value as? String)?.contains("The library on the server was replaced on ") == true)
        app.tap("ntp_server_start_over")
        app.fill("serverPassword", password, secure: true); app.tap("serverLogin")
        app.dismissSavePasswordPrompt(timeout: 2)
        app.tap("serverAttachConfirm", timeout: 60)
        expectLoggedIn(account); expectSynced("started over")
        app.buttons["ntp_server_libraries"].expect(value: "1 change not yet synchronized")
        expectLibrary("Beta", not: "Zebra", "the replacing library")
        app.open("Queue")
        XCTAssertFalse(app.episode("Episode 13").exists, "nothing of the earlier library is sent to it")

        openSynchronization(); earlierLibrary("Export"); app.tap("previousLibraryExport-database")
        let save = app.buttons["DOCPicker.actionButton"]
        XCTAssertTrue(save.waitUntilExists(timeout: 20), app.debugDescription)
        app.openLocalFilesRoot(); save.tapWhenSettled()
        XCTAssertTrue(app.staticTexts["Export successful"].waitUntilExists(timeout: 60), app.debugDescription)
        let kind = LocalFilesStorage.databaseExport
        let summary = try LocalFilesStorage.backupSummary(XCTUnwrap(LocalFilesStorage.items(prefix: kind.prefix, suffix: kind.suffix).last))
        XCTAssertEqual(summary.integrity, ["ok"])
        XCTAssertTrue(summary.feeds.contains { $0.contains("Zebra") } && !summary.feeds.contains("Beta"), "the earlier library: \(summary.feeds)")

        try await call("POST", "server/restore", ["name": backup])
        app.tap("pref_synchronization_sync")
        XCTAssertTrue(app.buttons["navigationMore"].waitUntilExists(timeout: 90), "the earlier library opens, nobody signing in")
        expectLibrary("Zebra", not: "Beta", "the earlier library is back")
        openSynchronization(); expectLoggedIn(account); expectSynced("undone")
        try await other("login", ["username": account.username, "password": password], name: "-undone")
        try await otherDeviceHas("Episode 13", "the change made before the Replace", name: "-undone") { $0["in_queue"] as? Bool == true }
    }
}
