import XCTest

/// Backups and podcast lists through the system's own pickers, the share sheet and the Files app. The runner
/// seeds "On My iPhone" (`Tools/test-fixtures.py`). Saved files are read by the runner, not through the app.
@MainActor final class FilesJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    /// The picked file closes the picker; a tap that selects nothing (a cell under the picker's bar) leaves it open.
    private func pick(_ prefix: String, in folder: String? = nil) {
        let file = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix)).firstMatch
        if let folder {
            let cell = app.cells[folder + ", Folder"]
            XCTAssertTrue(app.revealInLocalFiles(cell), app.debugDescription); cell.tapWhenSettled()
            XCTAssertTrue(file.waitUntilExists(timeout: 15), app.debugDescription)
        } else {
            app.openLocalFilesRoot()
            let grid = app.collectionViews["File View"].firstMatch
            for _ in 0..<8 where !(file.exists && file.frame.midY <= grid.frame.midY) { grid.swipeUp(velocity: .slow) }
        }
        file.tapWhenSettled()
        let picker = app.otherElements.matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.browsingRoot")).firstMatch
        XCTAssertTrue(picker.waitUntilGone(timeout: 15), "the picker closes with the chosen file\n" + app.debugDescription)
    }

    /// A real Android 3.12.1 backup, chosen while an episode plays, replaces the library: the app starts again on it,
    /// nothing playing, and a relaunch keeps it.
    func testAnAndroidBackupReplacesTheLibraryWhilePlaying() {
        app.launch(library: library, ["-test-list-inbox-cleanup"])
        app.open("Queue")
        app.action("Inbox cleanup target").tapWhenSettled()
        app.buttons["miniPlayerPlay"].expect(label: "Pause")
        app.openSettings("Backup & restore", "databaseImport", "databaseImportConfirm")
        pick("emulator-parity-library")
        XCTAssertTrue(app.staticTexts["Import successful"].waitUntilExists(timeout: 60), app.debugDescription)
        app.tap("databaseImportRestart")

        for launch in ["restored", "relaunched"] {
            app.open("Queue")
            XCTAssertTrue(app.buttons["episode-20"].waitUntilExists(timeout: 20), launch + app.debugDescription)
            XCTAssertFalse(app.episode("Inbox cleanup target").exists, launch)
            XCTAssertFalse(app.buttons["miniPlayerPlay"].exists && app.buttons["miniPlayerPlay"].label == "Pause", launch)
            app.open("Subscriptions")
            XCTAssertTrue(app.buttons["subscriptionFeed-19"].waitUntilExists(timeout: 15) && app.buttons["subscriptionFeed-10"].exists, launch)
            XCTAssertFalse(app.buttons["subscriptionFeed-8"].exists, "a preview is no subscription")
            if launch == "restored" { app.terminate(); app.launch(library: library) }
        }
    }

    /// Each export goes through the Save picker under Android's name and is offered to the share sheet; the files hold the
    /// library.
    func testEveryExportIsSavedAndShared() throws {
        keepLocalFilesSeeded(removing: [LocalFilesStorage.databaseExport, LocalFilesStorage.opmlExport, LocalFilesStorage.htmlExport,
                                         LocalFilesStorage.favoritesExport])
        app.launch(library: library, ["-test-list-inbox-cleanup"])
        app.openSettings("Backup & restore")
        func export(_ row: String, _ kind: LocalFilesStorage.Export) throws -> URL {
            app.tap(row)
            let save = app.buttons["DOCPicker.actionButton"]
            XCTAssertTrue(save.waitUntilExists(timeout: 20), app.debugDescription)
            app.openLocalFilesRoot()
            save.tapWhenSettled()
            // On a busy Mac iOS holds the HTML file for a minute to draw its icon in the picker, and saves only then.
            XCTAssertTrue(app.staticTexts["Export successful"].waitUntilExists(timeout: 90), app.debugDescription)
            let saved = LocalFilesStorage.items(prefix: kind.prefix, suffix: kind.suffix)
            XCTAssertEqual(saved.count, 1)
            XCTAssertNotNil(saved.first?.lastPathComponent.range(of: #"-\d{4}-\d{2}-\d{2}\."#, options: .regularExpression))
            app.tap("opmlExportShare")
            let sheet = app.otherElements["ActivityListView"]
            XCTAssertTrue(sheet.waitUntilExists(timeout: 15), app.debugDescription)
            app.closeShareSheet()
            return try XCTUnwrap(saved.first)
        }
        let backup = try LocalFilesStorage.backupSummary(export("databaseExport", LocalFilesStorage.databaseExport))
        XCTAssertEqual(backup, .init(userVersion: ["3110000"], integrity: ["ok"], feeds: ["Controlled inbox cleanup"]))
        for (row, kind) in [("opmlExport", LocalFilesStorage.opmlExport), ("htmlExport", LocalFilesStorage.htmlExport)] {
            let text = String(decoding: try Data(contentsOf: export(row, kind)), as: UTF8.self)
            XCTAssertTrue(text.contains("Controlled inbox cleanup"), row)
        }
        let favorites = String(decoding: try Data(contentsOf: export("favoritesExport", LocalFilesStorage.favoritesExport)), as: UTF8.self)
        XCTAssertTrue(favorites.contains("Inbox cleanup target") && favorites.contains("Inbox cleanup survivor"), favorites)
    }

    /// Automatic export writes at once into the folder chosen in the system picker, and after a relaunch again when it is
    /// due (the access to the folder is kept). Leaving the picker chooses nothing.
    func testAutomaticExportKeepsWritingToTheChosenFolder() throws {
        keepLocalFilesSeeded(removing: [], emptyFolder: "DatabaseExport")
        func waitForBackups(_ count: Int) throws {
            let kind = LocalFilesStorage.databaseExport
            func backups() -> [URL] { LocalFilesStorage.items(prefix: kind.prefix, suffix: kind.suffix, in: "DatabaseExport") }
            XCTAssertTrue(Settling.poll(timeout: 60) { backups().count == count && (try? LocalFilesStorage.backupSummary(backups()[count - 1]).integrity) == ["ok"] },
                          "\(count) backups: \(backups().map(\.lastPathComponent))")
            XCTAssertEqual(try LocalFilesStorage.backupSummary(backups()[count - 1]).feeds, ["Controlled inbox cleanup"])
        }
        app.launch(library: library, ["-test-list-inbox-cleanup"])
        app.openSettings("Backup & restore", "automaticDatabaseExport")
        let toggle = app.buttons["automaticDatabaseExport"], choose = app.buttons["Open"].firstMatch
        XCTAssertTrue(choose.waitUntilExists(timeout: 20), app.debugDescription)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        XCTAssertTrue(choose.waitUntilGone(timeout: 10))
        XCTAssertEqual(toggle.value as? String, "Off", "leaving the picker chooses nothing")
        app.tap("automaticDatabaseExport")
        let folder = app.cells.matching(NSPredicate(format: "label BEGINSWITH %@", "DatabaseExport")).firstMatch
        XCTAssertTrue(app.revealInLocalFiles(folder), app.debugDescription); folder.tapWhenSettled()
        choose.tapWhenSettled()
        toggle.expect(value: "On")
        try waitForBackups(1)

        app.terminate(); app.launch(library: library, ["-test-auto-backup-now-offset-days", "4"])
        try waitForBackups(2)
    }

    /// A podcast list chosen in the picker is imported once, and a document another app hands over (the Files app's Share)
    /// starts the app on its list.
    func testAPodcastListIsImportedFromThePickerAndFromFiles() {
        app.launch(library: library, ["-test-keep-library"])
        addTeardownBlock { @MainActor [app] in app.terminate(); app.launchArguments = ["-test-forget-library"]; app.launch(); app.terminate() }
        app.openSettings("Backup & restore", "opmlImportPreference")
        pick("selection", in: "OPML")
        app.tap("opmlOverflow"); app.tap("opmlSelectAll"); app.tap("opmlConfirm")
        XCTAssertTrue(app.buttons["opmlConfirm"].waitUntilGone(timeout: 20))
        app.terminate(); app.launch(library: library)
        app.open("Subscriptions")
        let feeds = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'subscriptionFeed-'"))
        for title in ["OPML First", "OPML Second", "OPML Last"] {
            XCTAssertTrue(feeds.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch.waitUntilExists(timeout: 15), title)
        }
        XCTAssertEqual(feeds.count, 3)

        app.terminate()
        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.activate()
        let done = files.navigationBars.buttons["Done"]
        if done.exists { done.tap() }
        let folder = files.cells["OPML, Folder"]
        let document = files.cells["replacement, opml"]
        if !document.exists { XCTAssertTrue(files.revealInLocalFiles(folder), files.debugDescription); folder.tapWhenSettled() }
        XCTAssertTrue(document.waitUntilExists(timeout: 15), files.debugDescription)
        // Select → the document → Share: a long press on the document costs XCTest two 60 s idle waits.
        let select = files.buttons["Select"]
        if !select.exists { files.navigationBars.buttons["TopOverflowBarButtonItem"].tapWhenSettled() }
        select.tapWhenSettled(); document.tapWhenSettled()
        let share = files.toolbars.buttons["Share"].exists ? files.toolbars.buttons["Share"] : files.buttons["Share"]
        share.tapWhenSettled()
        let recipient = files.cells.matching(NSPredicate(format: "identifier == %@ AND label == %@", "shareCell", "NotTennaPod")).firstMatch
        XCTAssertTrue(recipient.waitUntilExists(timeout: 15), files.debugDescription); recipient.tapWhenSettled()
        app.buttons["opmlRow-0"].expect(label: "OPML Replacement", timeout: 30)
        files.activate()
        if done.waitUntilExists(timeout: 5) { done.tap() }
    }
}
