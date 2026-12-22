import XCTest

/// Touches only a real finger makes: dragging and swiping queue rows, and holding a link in the show notes.
@MainActor final class ListGestureJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let library = UUID().uuidString

    override func setUp() { continueAfterFailure = false }

    private func savedQueue() -> [Int] { SavedLibrary.integers(library, "SELECT episode_id FROM queue ORDER BY position") }
    private func expectQueue(_ ids: [Int], _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        let rows = app.buttons.matching(NSPredicate(format: "identifier MATCHES 'episode-[0-9]+'"))
        func shown() -> [Int] {
            rows.allElementsBoundByIndex.map { ($0.frame.minY, $0.identifier) }.sorted { $0.0 < $1.0 }.compactMap { Int($0.1.dropFirst(8)) }
        }
        XCTAssertTrue(Settling.poll(timeout: 10) { savedQueue() == ids && shown() == ids },
                      "\(what): shown \(shown()), saved \(savedQueue()), expected \(ids)", file: file, line: line)
    }
    private func drag(_ id: Int, to target: Int, from x: CGFloat) {
        let row = app.buttons["episode-\(id)"], destination = app.buttons["episode-\(target)"]
        let start = row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: row.frame.height / 2))
        let distance = destination.frame.midY - row.frame.midY
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance + (distance > 0 ? 10 : -10))),
                    withVelocity: .slow, thenHoldForDuration: 0)
    }

    /// The queue's rows are dragged by their handle only, not when the queue is locked; a swipe removes a row and Undo
    /// puts it back. What is shown is what is saved, also after a relaunch.
    func testTheQueueIsReorderedAndSwipedByTouch() {
        let database = Fixtures.checkout.appendingPathComponent("TestSupport/Data/swipe-settings/swipe-journey.db").path
        app.launch(library: library, ["-test-seed-android-database", database])
        app.open("Queue")
        expectQueue([21, 22, 23, 24, 25], "as imported")
        drag(21, to: 23, from: 18)
        expectQueue([22, 23, 21, 24, 25], "dragged down by its handle")
        drag(21, to: 22, from: app.buttons["episode-21"].frame.width / 2)
        expectQueue([22, 23, 21, 24, 25], "a drag on the row's text moves nothing")
        // The first swipe asks what swiping does here.
        app.buttons["episode-23"].swipeLeft(velocity: .fast)
        app.tap("inboxSwipeConfirm")
        XCTAssertTrue(app.buttons["inboxSwipeConfirm"].waitUntilGone(timeout: 5))
        expectQueue([22, 23, 21, 24, 25], "configuring removes nothing")
        app.buttons["episode-23"].swipeLeft(velocity: .fast)
        app.tap("inboxSwipeUndo", timeout: 5)
        expectQueue([22, 23, 21, 24, 25], "undone")
        app.tap("queueMore"); app.tap("queueLock"); app.tap("queueLockConfirm")
        XCTAssertTrue(app.buttons["queueLockConfirm"].waitUntilGone(timeout: 5))
        drag(22, to: 21, from: 18)
        expectQueue([22, 23, 21, 24, 25], "locked")
        app.buttons["episode-24"].swipeLeft(velocity: .fast)
        expectQueue([22, 23, 21, 25], "swiped away")

        app.terminate(); app.launch(library: library)
        app.open("Queue")
        expectQueue([22, 23, 21, 25], "after a relaunch")
    }

    /// Holding a link in the show notes offers its actions, a tap on a link opens the browser, and a time jumps there.
    func testAHeldShowNotesLinkOffersItsActions() {
        app.launch(library: library)
        app.subscribe(to: fixtureURL("listening") + "/shownotes-actions.xml")
        app.tap("episode-1")
        let notes = app.webViews["episodeShownotes"], link = notes.links["Website action"]
        XCTAssertTrue(link.waitUntilExists(timeout: 15))
        link.press(forDuration: 1)
        XCTAssertTrue(app.buttons["shownotesLink-open_in_browser_label"].waitUntilExists(timeout: 5))
        XCTAssertTrue(app.buttons["shownotesLink-copy_url_label"].exists)
        app.tap("shownotesLink-share_url_label")
        let sheet = app.otherElements["ActivityListView"]
        XCTAssertTrue(sheet.waitUntilExists(timeout: 15), app.debugDescription)
        app.closeShareSheet()
        app.tap("episodePrimaryAction"); app.buttons["episodePrimaryAction"].expect(label: "Pause")
        notes.links["Position action"].press(forDuration: 1)
        app.tap("shownotesLink-go_to_position_label")
        app.tap("episodePrimaryAction"); app.buttons["episodePrimaryAction"].expect(label: "Stream")
        app.tap("miniPlayerOpen")
        app.waitPlayerPosition("the link's time") { $0 >= 15 && $0 < 30 }
        app.tap("playerCollapse")
        link.tapWhenSettled()
        XCTAssertTrue(XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").wait(for: .runningForeground, timeout: 20))
    }

    /// A slow finger across most of the row, once the list is still.
    private func swipe(_ row: XCUIElement) {
        XCTAssertTrue(Settling.wait(timeout: 5) { row.exists ? row.frame : .zero }.settled)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)))
    }

    /// A person tidies an imported library: an Inbox row is swiped away and brought back with Undo, then swiped for good;
    /// Remove all empties the Inbox and Clear history the history, each after a confirmation. A relaunch keeps all of it.
    func testTheInboxAndTheHistoryAreCleared() {
        let database = Fixtures.checkout.appendingPathComponent("TestSupport/Data/episode-list-menus/lists.db").path
        app.launch(library: library, ["-test-seed-android-database", database])
        app.open("Inbox")
        let first = app.buttons.matching(NSPredicate(format: "identifier MATCHES 'episode-[0-9]+'")).firstMatch
        XCTAssertTrue(first.waitUntilExists(timeout: 20))
        // A row in the middle: put back at the top, one would be above what the list shows.
        let rows = app.buttons.matching(NSPredicate(format: "identifier MATCHES 'episode-[0-9]+'")).allElementsBoundByIndex
        let row = app.buttons[rows.filter { $0.isRevealed(in: app) }.dropFirst(2).first?.identifier ?? "episode-none"]
        swipe(row)
        app.tap("inboxSwipeConfirm"); XCTAssertTrue(app.buttons["inboxSwipeConfirm"].waitUntilGone(timeout: 5))
        swipe(row)
        app.tap("inboxSwipeUndo", timeout: 5)
        XCTAssertTrue(row.waitUntilExists(timeout: 5), "undone")
        swipe(row)
        XCTAssertTrue(row.waitUntilGone(timeout: 5), "swiped away\n" + app.debugDescription)
        XCTAssertTrue(app.buttons["inboxSwipeUndo"].waitUntilGone(timeout: 10), "Undo is offered for a few seconds")
        app.terminate(); app.launch(library: library)
        app.open("Inbox")
        XCTAssertTrue(first.waitUntilExists(timeout: 20))
        XCTAssertFalse(row.exists, "swiped away for good")
        app.tap("inboxMore"); app.tap("inboxRemoveAll"); app.tap("inboxRemoveAllCancel")
        XCTAssertTrue(first.waitUntilExists(timeout: 5), "Cancel keeps the Inbox")
        app.tap("inboxMore"); app.tap("inboxRemoveAll"); app.tap("inboxRemoveAllConfirm")
        XCTAssertTrue(app.staticTexts["inboxEmptyTitle"].waitUntilExists(timeout: 10))
        app.open("Playback history")
        XCTAssertTrue(first.waitUntilExists(timeout: 10))
        app.tap("historyClear"); app.tap("historyClearConfirm")
        XCTAssertTrue(app.staticTexts["historyEmptyTitle"].waitUntilExists(timeout: 10))
        app.terminate(); app.launch(library: library)
        app.open("Inbox"); XCTAssertTrue(app.staticTexts["inboxEmptyTitle"].waitUntilExists(timeout: 10))
        app.open("Playback history"); XCTAssertTrue(app.staticTexts["historyEmptyTitle"].waitUntilExists(timeout: 10))
    }
}
