import Darwin
import Foundation
import ObjectiveC
import XCTest

/// Xcode ignores the scheme pre-action's exit status, so without this check a journey run would go on after `Tools/test-fixtures.sh`
/// refused to start (a port held by another checkout's server, no Files storage), against whatever answered on the
/// fixture ports. The command that runs xcodebuild names the run, a new value for each invocation
/// (`TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) xcodebuild test …`): the pre-action inherits it, and xcodebuild hands it
/// to this runner as `NTP_FIXTURE_RUN`, so the bundle knows its own run without reading any file. The launcher
/// publishes a receipt naming that run only after every server listens and the Files storage is seeded
/// (`.work/test-fixtures/runs/<Simulator>.receipt.json`). Before any test runs, the bundle checks that the receipt is
/// this checkout's, this Simulator's and this run's, and that the process it names as running the invocation (the
/// pre-action's parent, xcodebuild) still runs with the start time the receipt recorded. A receipt left by another run,
/// whether that run has ended or still runs, names another run, and is refused; a run that names none (xcodebuild
/// without the value, or Xcode's Test action) is refused too. If the check fails, every test fails at once with the
/// reason and the pre-action's log, and no test body runs.
enum FixtureRunGate {
    /// The checkout this bundle was built from (this file is `<checkout>/AppUITests/FixtureRunGate.swift`).
    static let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private static let state: URL = {
        let lane = ProcessInfo.processInfo.environment["NTP_FIXTURE_LANE"] ?? "1"
        let root = checkout.appendingPathComponent(".work/test-fixtures")
        return lane == "1" ? root : root.appendingPathComponent("lane-\(lane)")
    }()
    private static let device = ProcessInfo.processInfo.environment["SIMULATOR_UDID"]
    private static let receipt = device.flatMap { try? Data(contentsOf: state.appendingPathComponent("runs/\($0).receipt.json")) }
    static let ports: [String: Int] = {
        guard let receipt, let fields = try? JSONSerialization.jsonObject(with: receipt) as? [String: Any],
              let ports = fields["ports"] as? [String: Int] else { return [:] }
        return ports
    }()

    /// Why this run must not start, or nil.
    static let problem: String? = {
        let run = ProcessInfo.processInfo.environment["NTP_FIXTURE_RUN"]
        guard let reason = verdict(receipt: receipt, run: run, device: device, checkout: checkout.path,
                                   startOfProcess: startOfProcess) else {
            return nil
        }
        let log = (try? String(contentsOf: state.appendingPathComponent("pre-action.log"), encoding: .utf8)) ?? ""
        let lines = log.split(separator: "\n").filter { !$0.hasPrefix("Warning: unknown environment variable") }.suffix(8)
        return reason + (lines.isEmpty ? "" : "\nThe pre-action's log ends:\n" + lines.joined(separator: "\n"))
    }()

    /// When the host process `pid` started (whole seconds since 1970), or nil when no such process runs. The UI test
    /// runner is a process of the Mac, so it reads the Mac's process table.
    static func startOfProcess(_ pid: Int32) -> Int? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard pid > 0, sysctl(&name, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid else { return nil }
        return Int(info.kp_proc.p_un.__p_starttime.tv_sec)
    }

    /// The receipt's verdict for this Simulator and checkout, given the run this runner was started for (its
    /// `NTP_FIXTURE_RUN`): nil when it is this run's verified start, made by a test invocation that is still running.
    static func verdict(receipt: Data?, run: String?, device: String?, checkout: String,
                        startOfProcess: (Int32) -> Int?) -> String? {
        guard let device, !device.isEmpty else { return "the UI tests run only on a Simulator (no SIMULATOR_UDID)" }
        guard let invocation = run?.trimmingCharacters(in: .whitespacesAndNewlines), !invocation.isEmpty else {
            return "this test invocation names no run (NTP_FIXTURE_RUN): start it as TEST_RUNNER_NTP_FIXTURE_RUN=$(uuidgen) "
                + "xcodebuild test … (docs/TESTING.md); a run from Xcode's Test action names none"
        }
        guard let receipt else { return "the fixtures did not start for this run: no receipt for Simulator \(device)" }
        guard let fields = try? JSONSerialization.jsonObject(with: receipt) as? [String: Any] else {
            return "the fixtures' receipt for Simulator \(device) cannot be read"
        }
        if fields["invocation"] as? String != invocation {
            return "the fixtures' receipt is from another run (\(fields["invocation"] as? String ?? "none"), this run is \(invocation))"
        }
        guard let invoker = fields["invoker"] as? [String: Any], let pid = (invoker["pid"] as? NSNumber)?.int32Value,
              let started = (invoker["started"] as? NSNumber)?.intValue else {
            return "the fixtures' receipt names no test invocation that started them"
        }
        let named = "\(invoker["name"] as? String ?? "process") \(pid), started \(started)"
        guard let running = startOfProcess(pid), running == started else {
            return "the fixtures' receipt is from an earlier run: the test invocation that started them (\(named)) has ended"
        }
        if fields["device"] as? String != device {
            return "the fixtures' receipt is for Simulator \(fields["device"] as? String ?? "none"), not \(device)"
        }
        let standardized = { (path: String) in URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path }
        guard let started = fields["checkout"] as? String, standardized(started) == standardized(checkout) else {
            return "the fixtures were started by checkout \(fields["checkout"] as? String ?? "none"), not this one (\(checkout))"
        }
        guard fields["seeded"] as? Bool == true else { return "the fixtures started without seeding the Simulator's Files storage" }
        return nil
    }

    /// Called once when the bundle loads (`UITestOrientationGuard`). A failed check makes every test record it and
    /// return before its set-up or body.
    static func install() {
        guard problem != nil,
              let original = class_getInstanceMethod(XCTestCase.self, #selector(XCTestCase.invokeTest)),
              let gated = class_getInstanceMethod(XCTestCase.self, #selector(XCTestCase.ntpFixtureGatedInvokeTest)) else { return }
        method_exchangeImplementations(original, gated)
    }
}

extension XCTestCase {
    /// Exchanged with `invokeTest` only when the fixtures did not start for this run.
    @objc dynamic func ntpFixtureGatedInvokeTest() {
        guard let problem = FixtureRunGate.problem else { return ntpFixtureGatedInvokeTest() }
        record(XCTIssue(type: .system, compactDescription: "No journey runs: " + problem))
    }
}

/// The launcher publishes only the endpoints it started for this lane. A missing receipt gates
/// the run before any test body executes, including tests whose initializers construct URLs.
func fixturePort(_ name: String) -> Int {
    guard let port = FixtureRunGate.ports[name] else {
        XCTFail("No fixture port for \(name)")
        return 0
    }
    return port
}

func fixtureURL(_ name: String) -> String { "http://127.0.0.1:\(fixturePort(name))" }
