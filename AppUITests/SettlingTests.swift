import XCTest

/// The settle rule behind `tapWhenSettled` and `typeTextSettled` (`Settling`), on a fake clock: an element that is
/// still settles after 1.2 s, one that moves for a while settles 1.2 s after it stops, one that never stops (or never
/// gets a frame) fails at the deadline with the frames it went through; the existence poll checks at once.
final class SettlingTests: XCTestCase {
    private final class Clock {
        var time = Date(timeIntervalSince1970: 0)
        func now() -> Date { time }
        func pause(_ seconds: TimeInterval) { time.addTimeInterval(seconds) }
        var elapsed: TimeInterval { time.timeIntervalSince1970 }
    }
    private let a = CGRect(x: 10, y: 10, width: 50, height: 20)

    private func wait(_ clock: Clock, allowEmpty: Bool = false, _ sample: @escaping (TimeInterval) -> CGRect) -> Settling.Outcome {
        Settling.wait(timeout: 5, allowEmpty: allowEmpty, now: clock.now, pause: clock.pause) { sample(clock.elapsed) }
    }

    func testAStillElementSettlesAfterTheStableInterval() {
        let clock = Clock()
        XCTAssertTrue(wait(clock) { _ in self.a }.settled)
        XCTAssertEqual(clock.elapsed, 1.2, accuracy: 0.11)
    }

    func testAMovingElementSettlesOnlyOnceItStops() {
        let clock = Clock()
        let outcome = wait(clock) { t in t < 2 ? self.a.offsetBy(dx: 0, dy: CGFloat(t * 100)) : self.a.offsetBy(dx: 0, dy: 200) }
        XCTAssertTrue(outcome.settled)
        XCTAssertEqual(clock.elapsed, 3.2, accuracy: 0.11)
    }

    func testANeverStillElementFailsAtTheDeadlineWithItsFrames() {
        let clock = Clock()
        let outcome = wait(clock) { t in self.a.offsetBy(dx: CGFloat(t * 10), dy: 0) }
        XCTAssertFalse(outcome.settled)
        XCTAssertEqual(clock.elapsed, 5, accuracy: 0.11)
        XCTAssertTrue(outcome.evidence.hasPrefix("Frames seen (last six): "), outcome.evidence)
    }

    func testAnElementWithoutAFrameNeverSettlesButAGoneKeyboardDoes() {
        let missing = Clock()
        XCTAssertFalse(wait(missing) { _ in .zero }.settled)
        XCTAssertEqual(missing.elapsed, 5, accuracy: 0.11)
        let keyboard = Clock()
        XCTAssertTrue(wait(keyboard, allowEmpty: true) { _ in .zero }.settled)
    }

    func testTheExistencePollLooksAtOnceAndEndsAtItsDeadline() {
        let present = Clock()
        XCTAssertTrue(Settling.poll(timeout: 10, now: present.now, pause: present.pause) { true })
        XCTAssertEqual(present.elapsed, 0)
        let later = Clock()
        XCTAssertTrue(Settling.poll(timeout: 10, now: later.now, pause: later.pause) { later.elapsed >= 0.25 })
        XCTAssertEqual(later.elapsed, 0.3, accuracy: 0.001)
        let never = Clock()
        XCTAssertFalse(Settling.poll(timeout: 3, now: never.now, pause: never.pause) { false })
        XCTAssertEqual(never.elapsed, 3, accuracy: 0.11)
    }
}
