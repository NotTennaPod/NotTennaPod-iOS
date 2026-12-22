import XCTest

/// The player widget and the Control Center control where the system runs them: on the real Home Screen and in the real
/// Control Center. Labels of the iOS 27 Home Screen were recorded from the Simulator. Every opacity, cover and size is
/// `PlayerWidgetViewTests`'.
@MainActor final class PlayerWidgetJourneyTests: XCTestCase {
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let title = "Inbox cleanup survivor"

    override func setUp() { continueAfterFailure = false }

    private func until(_ what: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                       _ condition: () -> Bool) {
        XCTAssertTrue(Settling.poll(timeout: timeout, condition: condition), what, file: file, line: line)
    }

    private func seconds(_ text: String) -> Int? {
        let fields = text.prefix(8).split(separator: ":").compactMap { Int($0) }
        guard fields.count == 3 else { return nil }
        return fields.reduce(0) { $0 * 60 + $1 }
    }

    /// A downloaded episode, played and paused by the person (the fixture leaves it at 12 s of two minutes).
    private func preparePausedEpisode() {
        app.launch(library: UUID().uuidString, ["-test-list-inbox-cleanup"])
        app.open("Queue")
        app.action(title).tapWhenSettled()
        app.buttons["miniPlayerPlay"].expect(label: "Pause")
        app.tap("miniPlayerOpen")
        app.waitPlayerPosition("played") { $0 >= 14 }
        app.tap("playerPlay"); app.buttons["playerPlay"].expect(label: "Play")
    }

    /// The Home Screen in edit mode, as a person also gets there: a long press on an empty part of the Home Screen
    /// (the app stays alive in the background). A long press on NotTennaPod's own icon while the app runs leaves
    /// Springboard busy past XCTest's 60 s idle limit, twice (measured: 62.8 s against 1.9 s here). The empty place is
    /// found among the icons on screen, not assumed.
    private func editHomeScreen(file: StaticString = #filePath, line: UInt = #line) {
        XCUIDevice.shared.press(.home)
        // NotTennaPod's app icon, not its widget (also a "NotTennaPod" icon, valued "Widget"): the Home Screen is up.
        let icon = springboard.icons.matching(NSPredicate(format: "identifier == %@ AND NOT (value CONTAINS[c] %@)",
                                                          "NotTennaPod", "Widget")).firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 10), springboard.debugDescription, file: file, line: line)
        guard let empty = emptyHomeScreenPoint() else {
            XCTFail("No empty place on the Home Screen to long-press\n\(springboard.debugDescription)", file: file, line: line)
            return
        }
        springboard.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: empty.x, dy: empty.y)).press(forDuration: 1.5)
        XCTAssertTrue(springboard.buttons["Done"].waitForExistence(timeout: 5), "edit mode\n\(springboard.debugDescription)",
                      file: file, line: line)
    }

    /// A point of the Home Screen at least 24 pt from every icon, widget and the dock, away from the status bar and
    /// the home indicator, read from one snapshot of Springboard.
    private func emptyHomeScreenPoint() -> CGPoint? {
        guard let snapshot = try? springboard.snapshot() else { return nil }
        var taken: [CGRect] = []
        func walk(_ node: XCUIElementSnapshot) {
            if node.elementType == .icon || node.identifier == "Dock" { taken.append(node.frame.insetBy(dx: -24, dy: -24)) }
            node.children.forEach(walk)
        }
        walk(snapshot)
        let screen = snapshot.frame
        for y in stride(from: 0.2, through: 0.8, by: 0.05) {
            for x in stride(from: 0.2, through: 0.8, by: 0.15) {
                let point = CGPoint(x: screen.width * x, y: screen.height * y)
                if !taken.contains(where: { $0.contains(point) }) { return point }
            }
        }
        return nil
    }

    /// Edit → Add Widget → search "NotTennaPod" → the size → Add Widget; iOS then shows "Widget settings" (Android's
    /// configuration on add).
    private func addWidget(size: String, file: StaticString = #filePath, line: UInt = #line) {
        editHomeScreen(file: file, line: line)
        let edit = springboard.buttons["Edit"]
        XCTAssertTrue(edit.waitUntilExists(timeout: 5), springboard.debugDescription, file: file, line: line)
        edit.tapWhenSettled()
        let menuItem = springboard.buttons["Add Widget"]
        XCTAssertTrue(menuItem.waitUntilExists(timeout: 5), springboard.debugDescription, file: file, line: line)
        menuItem.tapWhenSettled()
        let search = springboard.searchFields["Search Widgets"]
        XCTAssertTrue(search.waitUntilExists(timeout: 10), springboard.debugDescription, file: file, line: line)
        search.tapWhenSettled(); search.typeTextSettled("NotTennaPod")
        let result = springboard.cells["NotTennaPod"]
        XCTAssertTrue(result.waitUntilExists(timeout: 10), springboard.debugDescription, file: file, line: line)
        result.tapWhenSettled()
        let chosenSize = springboard.buttons.matching(NSPredicate(format: "value CONTAINS %@", size)).firstMatch
        var swipes = 0
        while !(chosenSize.exists && chosenSize.isHittable) && swipes < 3 { springboard.swipeLeft(); swipes += 1 }
        XCTAssertTrue(chosenSize.isHittable, springboard.debugDescription, file: file, line: line)
        // The size page's button reads " Add Widget" (a symbol, then the words).
        let add = springboard.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "Add Widget")).firstMatch
        XCTAssertTrue(add.waitUntilExists(timeout: 5), springboard.debugDescription, file: file, line: line)
        add.tapWhenSettled()
        addTeardownBlock { @MainActor in self.removeWidget() }
    }

    /// Scrolls "Widget settings" by about a row and a half, dragging on the rows' names (not their switches).
    private func scrollSettings(down: Bool) {
        let rows = springboard.switches.allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
        guard let edge = down ? rows.max(by: { $0.frame.midY < $1.frame.midY })
                              : rows.min(by: { $0.frame.midY < $1.frame.midY }) else { return }
        let origin = springboard.coordinate(withNormalizedOffset: .zero)
        let x = springboard.frame.width * 0.35
        origin.withOffset(CGVector(dx: x, dy: edge.frame.midY))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: edge.frame.midY + (down ? -140 : 140))))
    }

    /// A row of "Widget settings". The sheet shows about five of its six rows; scroll it for the rest.
    private func setting(_ name: String) -> XCUIElement {
        let toggle = springboard.switches[name]
        _ = toggle.waitForExistence(timeout: 3)
        for down in [true, true, true, false, false, false, false, false, false] where !(toggle.exists && toggle.isHittable) {
            scrollSettings(down: down)
        }
        XCTAssertTrue(toggle.exists && toggle.isHittable, "\(name)\n\(springboard.debugDescription)")
        return toggle
    }

    private func turnOn(_ names: [String]) {
        for name in names {
            let toggle = setting(name)
            // The switch element spans the whole row; its switch is at the trailing end.
            if (toggle.value as? String) != "1" {
                _ = settledFrame(of: toggle)
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            }
            until("\(name) on", timeout: 5) { (toggle.value as? String) == "1" }
        }
    }

    /// The journeys leave the Simulator's Home Screen as they found it: remove the widget they added.
    private func removeWidget() {
        // A failed step can leave "Widget settings" open and the Home Screen in edit mode.
        if springboard.sliders.firstMatch.exists || springboard.switches.firstMatch.exists {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09)).tap()
            _ = springboard.switches.firstMatch.waitUntilGone(timeout: 5)
        }
        if springboard.buttons["Done"].exists { springboard.buttons["Done"].tapWhenSettled() }
        XCUIDevice.shared.press(.home)
        let widgets = springboard.icons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS[c] %@",
                                                             "NotTennaPod", "Widget"))
        var removed = 0
        while widgets.firstMatch.waitForExistence(timeout: 5) && removed < 3 {
            let widget = widgets.firstMatch
            var pages = 0
            while !widget.isHittable && pages < 6 { springboard.swipeLeft(); pages += 1 }
            // A short press opens the widget's menu; a long one goes straight to editing the Home Screen.
            _ = settledFrame(of: widget)
            widget.press(forDuration: 0.8)
            let remove = springboard.buttons["com.apple.springboardhome.application-shortcut-item.remove-widget"]
            XCTAssertTrue(remove.waitUntilExists(timeout: 5), springboard.debugDescription)
            remove.tapWhenSettled()
            let confirm = springboard.alerts.buttons["Remove"]
            if confirm.waitUntilExists(timeout: 5) { confirm.tapWhenSettled() }
            if springboard.buttons["Done"].waitUntilExists(timeout: 2) { springboard.buttons["Done"].tapWhenSettled() }
            removed += 1
        }
        XCTAssertFalse(widgets.firstMatch.exists, "NotTennaPod widget left on the Home Screen\n\(springboard.debugDescription)")
    }

    private func closeSettingsAndEditing() {
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.09)).tap()
        XCTAssertTrue(springboard.switches.firstMatch.waitUntilGone(timeout: 5), springboard.debugDescription)
        XCTAssertFalse(springboard.sliders.firstMatch.exists, springboard.debugDescription)
        let done = springboard.buttons["Done"]
        if done.waitUntilExists(timeout: 5) { done.tapWhenSettled() }
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), springboard.debugDescription)
    }

    /// Wait for the element's layout, including system sheets, before a coordinate gesture or screenshot.
    /// Match the existing settled-tap helper's 1.2 s unchanged-frame condition; no fixed sleeps.
    private func settledFrame(of element: XCUIElement) -> CGRect {
        var previous = element.frame, stableSince = Date()
        until("\(element.identifier) frame settled", timeout: 5) {
            guard element.exists && element.isHittable else { return false }
            let current = element.frame
            if current != previous || current.isEmpty { previous = current; stableSince = Date(); return false }
            return Date().timeIntervalSince(stableSince) >= 1.2
        }
        return element.frame
    }

    /// Text and controls stand out from what is really behind them on the screen.
    private func expectReadable(_ regions: [(String, CGRect)]) throws {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot); attachment.name = "widget"; attachment.lifetime = .keepAlways; add(attachment)
        for (label, rect) in regions {
            let evidence = try readableInk(screenshot.image, in: rect, minimumContrast: 3)
            XCTAssertGreaterThanOrEqual(evidence.area, max(6, Double(rect.width * rect.height) * 0.01), "\(label) is not readable: \(evidence)")
        }
    }

    private func readableInk(_ image: UIImage, in rect: CGRect, minimumContrast: Double) throws -> (background: Double, area: Double) {
        let source = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(source.width) / image.size.width
        let crop = try XCTUnwrap(source.cropping(to: CGRect(x: rect.minX * scale, y: rect.minY * scale,
            width: rect.width * scale, height: rect.height * scale).integral))
        let width = crop.width, height = crop.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        func linear(_ byte: UInt8) -> Double {
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        let luminances = stride(from: 0, to: bytes.count, by: 4).map { index in
            0.2126 * linear(bytes[index]) + 0.7152 * linear(bytes[index + 1]) + 0.0722 * linear(bytes[index + 2])
        }
        let background = try XCTUnwrap(luminances.sorted().dropFirst(luminances.count / 2).first)
        let ink = luminances.filter { (max($0, background) + 0.05) / (min($0, background) + 0.05) >= minimumContrast }.count
        return (background, Double(ink) / Double(scale * scale))
    }

    private func openControlCenter() {
        let corner = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.005))
        corner.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.6)))
    }

    /// Closes Control Center: its gallery, then its edit mode (a tap low on the screen; one at the top does not), then
    /// Control Center itself (Home).
    private func closeControlCenter() {
        let addControl = springboard.buttons["Add a Control"]
        if springboard.collectionViews["add-sheet-collection-view"].exists { springboard.buttons["Close"].tap() }
        if addControl.exists {
            springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.86)).tap()
            _ = addControl.waitUntilGone(timeout: 5)
        }
        if springboard.buttons["Add Controls"].exists { XCUIDevice.shared.press(.home) }
        XCTAssertTrue(springboard.buttons["Add Controls"].waitForNonExistence(timeout: 5), springboard.debugDescription)
    }

    /// The journeys leave Control Center as they found it: remove every AntennaPod control.
    private func removeControl() {
        XCUIDevice.shared.press(.home)
        openControlCenter()
        // A placed control is an icon valued "Control"; in edit mode it leaves the accessibility tree and only its
        // remove badge ("DeleteButton", on its leading edge) remains, so note where the controls are first.
        let controls = springboard.icons.matching(NSPredicate(format: "identifier == %@ AND value CONTAINS[c] %@",
                                                              "NotTennaPod", "Control"))
        guard controls.firstMatch.waitForExistence(timeout: 5) else { closeControlCenter(); return }
        let xs = controls.allElementsBoundByIndex.filter(\.exists).map(\.frame.minX)
        let addControls = springboard.buttons["Add Controls"]
        XCTAssertTrue(addControls.waitForExistence(timeout: 10), springboard.debugDescription)
        addControls.tap()
        XCTAssertTrue(springboard.buttons["Add a Control"].waitForExistence(timeout: 10), springboard.debugDescription)
        for x in xs {
            let badge = springboard.buttons.matching(identifier: "DeleteButton").allElementsBoundByIndex.filter(\.exists)
                .min { abs($0.frame.midX - x) < abs($1.frame.midX - x) }
            guard let badge, abs(badge.frame.midX - x) < 20 else {
                XCTFail("No remove badge for the control at x \(x)\n\(springboard.debugDescription)"); break
            }
            badge.tap()
        }
        closeControlCenter()
        openControlCenter()
        XCTAssertFalse(controls.firstMatch.waitForExistence(timeout: 3), "NotTennaPod control left in Control Center")
        closeControlCenter()
    }

    /// Added with "Widget settings", the widget shows the paused episode with the chosen buttons in Android's order;
    /// Play, Rewind and Pause act on the player in the background and the widget follows; Playback speed opens the app on
    /// its speed dialog.
    func testTheWidgetShowsTheEpisodeAndItsButtonsControlThePlayer() throws {
        removeWidget()
        preparePausedEpisode()
        addWidget(size: "Medium")
        XCTAssertTrue(springboard.sliders.firstMatch.waitForExistence(timeout: 10), springboard.debugDescription)
        turnOn(["Playback speed", "Rewind", "Fast-forward", "Skip episode"])
        closeSettingsAndEditing()

        let episode = springboard.staticTexts[title], play = springboard.buttons["Play"], pause = springboard.buttons["Pause"]
        XCTAssertTrue(episode.waitUntilExists(timeout: 15) && play.waitUntilExists(timeout: 5), springboard.debugDescription)
        let row = ["Playback speed", "Rewind", "Play", "Fast-forward", "Skip episode"].map { springboard.buttons[$0] }
        XCTAssertTrue(row.allSatisfy(\.exists), springboard.debugDescription)
        XCTAssertEqual(row.map(\.frame.midX), row.map(\.frame.midX).sorted(), "Android's order")
        let progress = springboard.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "^\\d\\d:\\d\\d:\\d\\d / \\d\\d:\\d\\d:\\d\\d$")).firstMatch
        let paused = seconds(progress.label) ?? -1
        XCTAssertTrue((13...30).contains(paused), progress.label)
        try expectReadable([("title", episode.frame), ("progress", progress.frame)]
                           + row.map { ($0.label, CGRect(x: $0.frame.midX - 18, y: $0.frame.midY - 18, width: 36, height: 36)) })

        // While the widget's clock runs, each step here waits XCTest's 60 s idle limit: two of them.
        play.tapWhenSettled()
        XCTAssertTrue(pause.waitUntilExists(timeout: 15), springboard.debugDescription)
        until("the time runs") { (seconds(progress.label) ?? 0) >= paused + 3 }
        let before = seconds(progress.label) ?? 0
        springboard.buttons["Rewind"].tap()
        until("rewound from \(before)", timeout: 10) { (seconds(progress.label) ?? 999) <= before - 6 }
        pause.tapWhenSettled()
        XCTAssertTrue(play.waitUntilExists(timeout: 15), springboard.debugDescription)
        let stopped = seconds(progress.label) ?? -1

        springboard.buttons["Playback speed"].tapWhenSettled()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        XCTAssertTrue(app.descendants(matching: .any)["speedDialog"].waitUntilExists(timeout: 10), app.debugDescription)
        app.tap("speedPreset-0")
        app.buttons["playerPlay"].expect(label: "Play")
        XCTAssertLessThanOrEqual(abs(app.playerSeconds - stopped), 1, "the app and the widget agree")
    }

    /// The Control Center control: added from Control Center's gallery, off while paused; a tap
    /// plays the episode in the app and turns it on, another pauses it.
    func testTheControlCenterControlTogglesPlayback() {
        removeControl()
        preparePausedEpisode()
        XCUIDevice.shared.press(.home)
        openControlCenter()
        let control = springboard.buttons.matching(identifier: "org.nottennapod.app.player-control").firstMatch
        let addControls = springboard.buttons["Add Controls"]
        XCTAssertTrue(addControls.waitForExistence(timeout: 10), springboard.debugDescription)
        addControls.tap()
        let addControl = springboard.buttons["Add a Control"]
        XCTAssertTrue(addControl.waitForExistence(timeout: 10), springboard.debugDescription)
        addControl.tap()
        // The gallery lists every app's controls, alphabetically by app. Its search does not find AntennaPod's on
        // the iOS 27.0 Simulator, so scroll to it; right after installation the list may not have it yet, so close
        // the gallery and open it again (about two minutes in all).
        let gallery = springboard.collectionViews["add-sheet-collection-view"]
        XCTAssertTrue(gallery.waitUntilExists(timeout: 10), springboard.debugDescription)
        var attempts = 0
        while !(control.waitForExistence(timeout: 2) && control.isHittable) && attempts < 40 {
            if attempts % 4 == 3 {
                springboard.buttons["Close"].tap()
                XCTAssertTrue(addControl.waitForExistence(timeout: 10), springboard.debugDescription)
                addControl.tap()
                XCTAssertTrue(gallery.waitForExistence(timeout: 10), springboard.debugDescription)
            } else {
                gallery.swipeUp()
            }
            attempts += 1
        }
        XCTAssertTrue(control.exists && control.isHittable, springboard.debugDescription)
        XCTAssertEqual(control.label, "NotTennaPod")
        control.tapWhenSettled()
        addTeardownBlock { @MainActor in self.removeControl() }
        // Leave Control Center's edit mode with a tap low on the screen.
        XCTAssertTrue(gallery.waitForNonExistence(timeout: 10), springboard.debugDescription)
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.86)).tap()
        XCTAssertTrue(addControl.waitUntilGone(timeout: 5), springboard.debugDescription)
        XCTAssertTrue(control.waitForExistence(timeout: 10), springboard.debugDescription)
        until("off while paused") { (control.value as? String) == "Off" }
        control.tap()
        until("on while playing") { (control.value as? String) == "On" }
        // The app's player is playing.
        app.activate()
        app.buttons["playerPlay"].expect(label: "Pause")
        XCUIDevice.shared.press(.home)
        openControlCenter()
        XCTAssertTrue(control.waitForExistence(timeout: 10), springboard.debugDescription)
        until("still on") { (control.value as? String) == "On" }
        control.tap()
        until("off after pausing") { (control.value as? String) == "Off" }
        app.activate()
        app.buttons["playerPlay"].expect(label: "Play")
    }
}
