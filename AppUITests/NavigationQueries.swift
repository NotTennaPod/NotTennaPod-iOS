import XCTest
import SQLite3

extension XCUIApplication {
    /// A navigation control by its label, excluding Home's section "more" buttons, which reuse the
    /// destination names ("Queue", "Inbox", …) as on Android. Same match as `buttons[label]` otherwise.
    func navigation(_ label: String) -> XCUIElement {
        buttons.matching(NSPredicate(format: "label == %@ AND NOT (identifier BEGINSWITH 'homeMore-')", label)).firstMatch
    }
}

extension XCUIElement {
    /// For a row of the shell's content list: hittable and wholly inside the visible list. A row just below the list,
    /// in the bottom strip's band (`ShellLayout.bottomStripMaximum`), or wholly below it, is clipped from view yet can
    /// still report `isHittable`; a tap at its centre lands on the strip.
    func isRevealed(in app: XCUIApplication) -> Bool {
        guard exists, isHittable else { return false }
        let content = app.scrollViews["libraryContent"]
        guard content.exists else { return true }
        return frame.minY >= content.frame.minY - 0.5 && frame.maxY <= content.frame.maxY + 0.5
    }

    /// Taps once the element's frame has stopped moving (a menu, sheet or page still sliding in takes the tap where
    /// the element was). An element that does not settle within `timeout` fails the test with its frames instead of
    /// being tapped unsettled. After typing, `typeTextSettled` has already waited for the keyboard.
    func tapWhenSettled(timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line) {
        let outcome = Settling.wait(timeout: timeout) { self.exists ? self.frame : .zero }
        guard outcome.settled else {
            XCTFail("\(self) did not settle within \(timeout) s; it was not tapped. \(outcome.evidence)", file: file, line: line)
            return
        }
        tap()
    }

    /// Checks at once, then every 0.1 s, until the element exists or `timeout` passes. XCTest's own
    /// `waitForExistence` first looks after about a second; use this one only where no unsettled tap, typing,
    /// press or drag follows before the next wait (a settled helper or another wait comes first).
    func waitUntilExists(timeout: TimeInterval) -> Bool { Settling.poll(timeout: timeout) { self.exists } }

    /// The same for the element's disappearance (`waitForNonExistence`).
    func waitUntilGone(timeout: TimeInterval) -> Bool { Settling.poll(timeout: timeout) { !self.exists } }
}

/// The settle rule of the journeys (`AGENTS.md`): a frame that has not changed for `stable` seconds, sampled every 0.1 s.
enum Settling {
    struct Outcome { var settled: Bool; var evidence: String }

    static func wait(timeout: TimeInterval, stable: TimeInterval = 0.25, allowEmpty: Bool = false, sample: () -> CGRect) -> Outcome {
        let deadline = Date().addingTimeInterval(timeout)
        var previous = sample(), stableSince = Date(), seen = [previous]
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            let current = sample()
            if current != previous || (current.isEmpty && !allowEmpty) {
                if current != previous { seen.append(current) }
                previous = current; stableSince = Date()
            } else if Date().timeIntervalSince(stableSince) >= stable {
                return Outcome(settled: true, evidence: "")
            }
        }
        let frames = seen.suffix(6).map { NSCoder.string(for: $0) }.joined(separator: ", ")
        return Outcome(settled: false, evidence: "Frames seen (last six): \(frames); last: \(NSCoder.string(for: previous)).")
    }

    static func poll(timeout: TimeInterval, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if condition() { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}

extension XCUIElement {
    /// Types, then waits until the keyboard's frame has been unchanged for 1.2 s. Measured on iOS 27.1:
    /// XCUITest's typing makes the software keyboard drop and return for about
    /// 0.9 s, so alerts and keyboard-avoiding dialogs move twice; a tap in that window uses a position
    /// that is about to change and misses its target. A keyboard that does not settle within 5 s fails the test
    /// with its frames instead of letting the next step act on it.
    func typeTextSettled(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        typeText(text)
        let keyboard = XCUIApplication().keyboards.firstMatch
        let outcome = Settling.wait(timeout: 5, stable: 1.2, allowEmpty: true) { keyboard.exists ? keyboard.frame : .zero }
        if !outcome.settled {
            XCTFail("The keyboard did not settle within 5 s after typing. \(outcome.evidence)", file: file, line: line)
        }
    }
}

/// The steps every journey repeats.
extension XCUIApplication {
    /// Starts the app on an isolated test library, muted. A relaunch may open a page of Settings: iOS reopens the place
    /// it saved when the app last left the foreground.
    func launch(library: String, _ extra: [String] = []) {
        launchArguments = ["-test-library-id", library, "-test-muted-playback"] + extra
        launch()
        XCTAssertTrue(Settling.poll(timeout: 30) { buttons["navigationMore"].exists || buttons["toolbarBack"].exists }, debugDescription)
    }

    /// Taps the button `id` once it is there, on screen and still, scrolling the page or dialog it is in when needed.
    func tap(_ id: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        let button = buttons[id]
        XCTAssertTrue(button.waitUntilExists(timeout: timeout), id + "\n" + debugDescription, file: file, line: line)
        if !button.waitUntil("hittable == true", timeout: 1) {
            if buttons["Not Now"].exists { dismissSavePasswordPrompt(timeout: 0) }
            for _ in 0..<8 where !button.isHittable {
                let body = scrollViews["sourceMessageBody"]
                (body.exists ? body : scrollViews["libraryContent"]).swipeUp()
            }
        }
        button.tapWhenSettled(file: file, line: line)
    }

    /// Opens a main page from the bottom bar, or from More when it isn't there.
    func open(_ page: String, file: StaticString = #filePath, line: UInt = #line) {
        let more = buttons["navigationMore"], back = buttons["toolbarBack"]
        // Another library, or a restored one, builds the screens again.
        _ = Settling.poll(timeout: 10) { [more, back].contains { $0.exists && !$0.frame.isEmpty } }
        while back.exists && !more.exists { back.tapWhenSettled() }
        let direct = navigation(page)
        if direct.exists && !direct.frame.isEmpty && direct.isHittable { direct.tapWhenSettled(file: file, line: line); return }
        tap("navigationMore", file: file, line: line)
        let item = otherElements["morePopup"].buttons[page]
        XCTAssertTrue(item.waitUntilExists(timeout: 10), page + "\n" + debugDescription, file: file, line: line)
        item.tapWhenSettled(file: file, line: line)
    }

    /// Opens Settings, then each row by its identifier.
    func openSettings(_ rows: String...) {
        open("Settings")
        for row in rows { tap(row) }
    }

    /// The episode row with this title, and its action button.
    func episode(_ title: String) -> XCUIElement {
        buttons.matching(NSPredicate(format: "identifier MATCHES 'episode-[0-9]+' AND label BEGINSWITH %@", title)).firstMatch
    }
    func action(_ title: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let row = episode(title)
        XCTAssertTrue(row.waitUntilExists(timeout: 30), title + "\n" + debugDescription, file: file, line: line)
        return buttons["episode-action-" + row.identifier.dropFirst("episode-".count)]
    }

    /// Clears a text field, or a password field, and types into it.
    func fill(_ id: String, _ text: String, secure: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let field = secure ? secureTextFields[id] : textFields[id]
        XCTAssertTrue(field.waitUntilExists(timeout: 20), id + "\n" + debugDescription, file: file, line: line)
        for _ in 0..<4 where !field.isHittable { scrollViews["sourceMessageBody"].swipeUp() }
        field.tapWhenSettled(file: file, line: line)
        if !secure, let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeTextSettled(text, file: file, line: line)
    }

    /// The position the expanded player shows, in seconds.
    var playerSeconds: Int {
        let position = staticTexts["playerPosition"]
        return position.exists ? position.label.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) } : -1
    }
    func waitPlayerPosition(_ what: String, timeout: TimeInterval = 40, file: StaticString = #filePath, line: UInt = #line,
                            _ condition: (Int) -> Bool) {
        XCTAssertTrue(Settling.poll(timeout: timeout) { condition(playerSeconds) }, "\(what): \(playerSeconds) s", file: file, line: line)
    }

    /// Closes the system share sheet.
    func closeShareSheet(file: StaticString = #filePath, line: UInt = #line) {
        let sheet = otherElements["ActivityListView"]
        let close = buttons.matching(NSPredicate(format: "label IN %@", ["Close", "Cancel"])).firstMatch
        if close.exists && close.isHittable { close.tap() }
        else { coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.12)).tap() }
        XCTAssertTrue(sheet.waitUntilGone(timeout: 10), "the share sheet closes", file: file, line: line)
    }
}

extension XCUIElement {
    /// Polls until `format` holds for this element.
    func waitUntil(_ format: String, _ arguments: CVarArg..., timeout: TimeInterval) -> Bool {
        let predicate = NSPredicate(format: format, argumentArray: arguments)
        return Settling.poll(timeout: timeout) { self.exists && predicate.evaluate(with: self) }
    }
    func expect(label: String, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitUntil("label == %@", label, timeout: timeout),
                      "\(self) reads \(exists ? self.label : "nothing"), expected \(label)", file: file, line: line)
    }
    func expect(value text: String, timeout: TimeInterval = 40, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(waitUntil("value CONTAINS %@", text, timeout: timeout),
                      "\(self) has \(exists ? String(describing: value) : "nothing"), expected \(text)", file: file, line: line)
    }
}

/// The app's saved library, read by the runner itself (the app's data container is a sibling on the Simulator).
enum SavedLibrary {
    static func file(_ library: String) -> URL? {
        let applications = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent("Library/Application Support/UITests-\(library)/library.sqlite") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
    static func integers(_ library: String, _ sql: String) -> [Int] {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard let path = file(library)?.path, sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        var result: [Int] = []
        while sqlite3_step(statement) == SQLITE_ROW { result.append(Int(sqlite3_column_int64(statement, 0))) }
        return result
    }
}

extension XCUIApplication {
    /// The ordinary subscription a person makes: More → Add podcast → "Add podcast by URL", the address typed and
    /// confirmed, then Subscribe on the preview, every tap once its control has settled (`AGENTS.md`). For journeys whose obligations come after the subscription; the
    /// journeys that check the add screen, authentication, cancellation, the preview or a failed fetch write their
    /// steps out. The limits allow for a slow fixture fetch on a loaded Mac.
    func subscribe(to address: String, file: StaticString = #filePath, line: UInt = #line) {
        for control in [buttons["navigationMore"], buttons["Add podcast"], buttons["addRSS"]] {
            control.tapWhenSettled(timeout: 10, file: file, line: line)
        }
        let field = textFields["rssAddress"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the address field", file: file, line: line)
        field.tapWhenSettled(file: file, line: line); field.typeTextSettled(address, file: file, line: line)
        buttons["Confirm"].tapWhenSettled(file: file, line: line)
        let subscribe = buttons["subscribeFeed"]
        XCTAssertTrue(subscribe.waitForExistence(timeout: 35), "Subscribe on the preview of \(address)", file: file, line: line)
        subscribe.tapWhenSettled(file: file, line: line)
    }
}

extension XCUIApplication {
    /// The system document picker (or the Files app) reopens wherever it was last used, which can be a
    /// subfolder or another location. Walks back, or through Browse/Locations, to "On My iPhone/iPad"
    /// until `target` exists there. Returns whether it did.
    ///
    /// "On My iPhone/iPad" holds only the seeded documents (`LocalFilesStorage`): tests that save exports
    /// there remove them again, so the seeded folders and files are on the first screen and no scrolling
    /// is needed to reach them.
    @discardableResult func revealInLocalFiles(_ target: XCUIElement, timeout: TimeInterval = 30) -> Bool {
        let local = cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "DOC.sidebar.item.On My ")).firstMatch
        let back = navigationBars.buttons.matching(identifier: "BackButton").firstMatch
        let titleMenu = navigationBars.buttons.matching(NSPredicate(format: "label ENDSWITH %@ AND NOT (label BEGINSWITH %@)", ", Actions Menu", "On My ")).firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while !target.exists, Date() < deadline {
            if local.exists && local.isHittable { local.tap() }
            else if back.exists && back.isHittable { back.tap() }
            else if titleMenu.exists && titleMenu.isHittable {
                // The Duo's picker has no Back button; the folder title's menu lists the enclosing folders.
                titleMenu.tap()
                let parent = descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "On My ")).firstMatch
                if parent.waitForExistence(timeout: 2) { parent.tap() } else { typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
            }
            else if buttons["Browse"].firstMatch.exists { buttons["Browse"].firstMatch.tap() }
            else if cells["DOC.sidebar.header.Locations"].exists { cells["DOC.sidebar.header.Locations"].tap() }
            _ = target.waitForExistence(timeout: 2)
        }
        // On a phone the item can sit below the screen edge; scroll the list until it can be tapped.
        for _ in 0..<5 where target.exists && !target.isHittable && collectionViews.firstMatch.exists {
            collectionViews.firstMatch.swipeUp(velocity: .slow)
        }
        return target.exists
    }

    /// Brings the system Save picker to the local root ("On My iPhone/iPad").
    func openLocalFilesRoot(file: StaticString = #filePath, line: UInt = #line) {
        let bar = navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let title = bar.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "On My ")).firstMatch
        XCTAssertTrue(revealInLocalFiles(title), debugDescription, file: file, line: line)
    }
}

/// The Simulator's "On My iPhone/iPad" storage (`group.com.apple.FileProvider.LocalStorage`). The runner
/// seeds it from `TestSupport/Media/files-provider` (`Tools/test-fixtures.py`). On the
/// Simulator the runner reaches the device's shared containers directly, as other journeys read the app's library.
enum LocalFilesStorage {
    /// Its "File Provider Storage" folder, the root the picker shows as "On My iPhone/iPad".
    static let root: URL? = {
        // The runner's home is <device>/data/Containers/Data/Application/<runner>.
        let groups = URL(fileURLWithPath: NSHomeDirectory()).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Shared/AppGroup", isDirectory: true)
        for group in (try? FileManager.default.contentsOfDirectory(at: groups, includingPropertiesForKeys: nil)) ?? [] {
            let metadata = group.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let data = try? Data(contentsOf: metadata),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  plist["MCMMetadataIdentifier"] as? String == "group.com.apple.FileProvider.LocalStorage" else { continue }
            return group.appendingPathComponent("File Provider Storage", isDirectory: true)
        }
        return nil
    }()

    /// The items in `folder` (the root by default) named `<prefix>…<suffix>`, the way the app names its exports
    /// (`nottennapod-feeds-2026-10-01.opml`; the system may add " 2" before the extension), oldest first.
    static func items(prefix: String, suffix: String, in folder: String? = nil) -> [URL] {
        guard var directory = root else { return [] }
        if let folder { directory.appendPathComponent(folder, isDirectory: true) }
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let all = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast }
        return all.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.lastPathComponent.hasSuffix(suffix) }
            .sorted { modified($0) < modified($1) }
    }

    /// One kind of export a test saves into the storage.
    struct Export: CustomStringConvertible, Sendable {
        let prefix: String, suffix: String
        var description: String { prefix + "*" + suffix }
    }
    static let opmlExport = Export(prefix: "nottennapod-feeds-", suffix: ".opml")
    static let databaseExport = Export(prefix: "NotTennaPodBackup-", suffix: ".db")
    static let htmlExport = Export(prefix: "nottennapod-feeds-", suffix: ".html")
    static let favoritesExport = Export(prefix: "nottennapod-favorites-", suffix: ".html")

    /// Removes these exports from the root and, if given, leaves `emptyFolder` as seeded: present and empty.
    static func restoreSeeded(removing exports: [Export], emptyFolder: String?) {
        for export in exports {
            for item in items(prefix: export.prefix, suffix: export.suffix) { try? FileManager.default.removeItem(at: item) }
        }
        if let emptyFolder, let root {
            let folder = root.appendingPathComponent(emptyFolder, isDirectory: true)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue {
                for item in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                    try? FileManager.default.removeItem(at: item)
                }
            } else {
                try? FileManager.default.removeItem(at: folder)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
        }
    }

    /// What Android's Database import reads from a saved backup: its schema version, integrity and subscriptions.
    struct BackupSummary: Equatable {
        let userVersion: [String], integrity: [String], feeds: [String]
    }
    /// Reads a private copy, so SQLite never touches the storage.
    static func backupSummary(_ item: URL) throws -> BackupSummary {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + item.lastPathComponent)
        try FileManager.default.copyItem(at: item, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(copy.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        func rows(_ sql: String) -> [String] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return ["error: " + String(cString: sqlite3_errmsg(db))] }
            defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "") }
            return result
        }
        return BackupSummary(userVersion: rows("PRAGMA user_version"), integrity: rows("PRAGMA integrity_check"),
                             feeds: rows("SELECT title FROM Feeds ORDER BY title"))
    }
}

extension XCTestCase {
    /// Exports saved into "On My iPhone/iPad" used to pile up there during a run and push the seeded folders and
    /// files that later picker tests need out of view. A test that saves exports calls this in `setUp`:
    /// it removes that kind of export now (leftovers of an interrupted test) and again when the test ends, pass or
    /// fail, so the storage stays as seeded for every picker test. The seed step removes the same kinds.
    ///
    /// For an independent check of a saved export, which reads the newest
    /// export from the storage, run that one journey with `TEST_RUNNER_KEEP_LOCAL_EXPORTS=1 xcodebuild test …`: the
    /// exports then stay after the test, and the next run's seed step removes them.
    func keepLocalFilesSeeded(removing exports: [LocalFilesStorage.Export], emptyFolder: String? = nil) {
        XCTAssertNotNil(LocalFilesStorage.root, "The Simulator's local Files storage (seeded by the runner)")
        LocalFilesStorage.restoreSeeded(removing: exports, emptyFolder: emptyFolder)
        guard ProcessInfo.processInfo.environment["KEEP_LOCAL_EXPORTS"] != "1" else { return }
        addTeardownBlock {
            LocalFilesStorage.restoreSeeded(removing: exports, emptyFolder: emptyFolder)
            for export in exports {
                XCTAssertEqual(LocalFilesStorage.items(prefix: export.prefix, suffix: export.suffix).map(\.lastPathComponent), [],
                               "Removed after the test: \(export)")
            }
            if let emptyFolder, let root = LocalFilesStorage.root {
                let left = try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(emptyFolder).path)
                XCTAssertEqual(left, [], "\(emptyFolder) is present and empty after the test")
            }
        }
    }
}

extension XCUIApplication {
    /// After credentials are confirmed, iOS may offer to save the (synthetic) password in a sheet that
    /// takes the next tap. The iPhone Simulator shows it; the iPad does not. Decline it when it appears.
    func dismissSavePasswordPrompt(timeout: TimeInterval = 8) { // The sheet can take about 5 s to appear.
        let notNow = buttons["Not Now"]
        if notNow.waitForExistence(timeout: timeout) { notNow.tap(); _ = notNow.waitForNonExistence(timeout: 3) }
    }
}
