import XCTest

/// The fixture receipt's verdict (`FixtureRunGate`), without the app: the cases a run can meet.
final class FixtureRunGateTests: XCTestCase {
    private let checkout = "/work/checkout"
    /// The processes running on the fake Mac: xcodebuild 4242, started at 1,800,000,000.
    private var running: [Int32: Int] = [4242: 1_800_000_000]
    private func receipt(invocation: String = "run-2", device: String = "SIM-A", checkout: String = "/work/checkout",
                         seeded: Bool = true, invoker: [String: Any]? = ["pid": 4242, "started": 1_800_000_000, "name": "xcodebuild"]) -> Data {
        var fields: [String: Any] = ["invocation": invocation, "device": device, "checkout": checkout, "servers": 23, "seeded": seeded]
        fields["invoker"] = invoker
        return try! JSONSerialization.data(withJSONObject: fields)
    }
    /// The run this runner was started for (its `NTP_FIXTURE_RUN`) is "run-2".
    private func verdict(_ receipt: Data?, run: String? = "run-2", device: String? = "SIM-A") -> String? {
        FixtureRunGate.verdict(receipt: receipt, run: run, device: device, checkout: checkout,
                               startOfProcess: { self.running[$0] })
    }

    func testThisRunsVerifiedStartPasses() {
        XCTAssertNil(verdict(receipt()))
    }

    func testAMissingReceiptFails() {
        XCTAssertEqual(verdict(nil), "the fixtures did not start for this run: no receipt for Simulator SIM-A")
    }

    /// Another run's receipt whose invocation still runs (an earlier xcodebuild collecting its
    /// diagnostics, or a run going on), with no fresh pre-action. The bundle knows its own run from its environment,
    /// not from a file that run wrote, so the receipt names another run and is refused.
    func testALiveEarlierRunsReceiptFails() {
        running[5151] = 1_800_000_500
        let earlier = receipt(invocation: "run-1", invoker: ["pid": 5151, "started": 1_800_000_500, "name": "xcodebuild"])
        XCTAssertEqual(verdict(earlier), "the fixtures' receipt is from another run (run-1, this run is run-2)")
        XCTAssertNil(verdict(earlier, run: "run-1"), "the same receipt admits the run it names")
    }

    func testAnEarlierRunsReceiptFails() {
        XCTAssertEqual(verdict(receipt(invocation: "run-1")), "the fixtures' receipt is from another run (run-1, this run is run-2)")
    }

    func testAnotherSimulatorsOrCheckoutsReceiptFails() {
        XCTAssertEqual(verdict(receipt(device: "SIM-B")), "the fixtures' receipt is for Simulator SIM-B, not SIM-A")
        XCTAssertEqual(verdict(receipt(checkout: "/work/other")),
                       "the fixtures were started by checkout /work/other, not this one (/work/checkout)")
    }

    func testAnUnseededOrUnreadableReceiptFails() {
        XCTAssertEqual(verdict(receipt(seeded: false)), "the fixtures started without seeding the Simulator's Files storage")
        XCTAssertEqual(verdict(Data("{".utf8)), "the fixtures' receipt for Simulator SIM-A cannot be read")
    }

    /// A receipt naming this very run, but whose invocation has ended or whose process ID now belongs to a later
    /// process (a run value given to a second invocation): refused, so a reused value cannot outlive its invocation.
    func testAReceiptOfThisRunFailsOnceItsInvocationHasEnded() {
        running = [:]
        XCTAssertEqual(verdict(receipt()), "the fixtures' receipt is from an earlier run: the test invocation that started them (xcodebuild 4242, started 1800000000) has ended")
        running = [4242: 1_800_000_900]  // the process ID now belongs to a later process
        XCTAssertEqual(verdict(receipt()), "the fixtures' receipt is from an earlier run: the test invocation that started them (xcodebuild 4242, started 1800000000) has ended")
        XCTAssertEqual(verdict(receipt(invoker: nil)), "the fixtures' receipt names no test invocation that started them")
    }

    /// The process table the gate reads is the Mac's: this runner's own process is in it with its start time, and a
    /// process ID nothing uses is not.
    func testTheRunnerReadsTheHostsProcessTable() throws {
        let start = try XCTUnwrap(FixtureRunGate.startOfProcess(getpid()))
        XCTAssertLessThanOrEqual(start, Int(Date().timeIntervalSince1970))
        XCTAssertNotNil(FixtureRunGate.startOfProcess(getppid()))
        XCTAssertNil(FixtureRunGate.startOfProcess(Int32.max))
    }

    func testNoRunIdentityOrNoSimulatorFails() {
        let unnamed = "this test invocation names no run (NTP_FIXTURE_RUN): start it as TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) "
            + "xcodebuild test … (docs/TESTING.md); a run from Xcode's Test action names none"
        XCTAssertEqual(verdict(receipt(), run: nil), unnamed)
        XCTAssertEqual(verdict(receipt(), run: " \n"), unnamed)
        XCTAssertEqual(verdict(receipt(), device: nil), "the UI tests run only on a Simulator (no SIMULATOR_UDID)")
    }
}
