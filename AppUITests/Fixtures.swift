import XCTest

/// The journeys' local servers, started and named by the command that runs them (`Tools/test-simulators.sh journeys`):
/// each iPhone has its own ports. Started another way (Xcode's Test action), no journey runs.
enum Fixtures {
    /// The checkout this bundle was built from (this file is `<checkout>/AppUITests/Fixtures.swift`).
    static let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    static let ports = (try? JSONDecoder().decode([String: Int].self, from: Data((ProcessInfo.processInfo.environment["NTP_PORTS"] ?? "").utf8))) ?? [:]
}

func fixturePort(_ name: String) -> Int {
    guard let port = Fixtures.ports[name] else { preconditionFailure("no port for \(name): run Tools/test-simulators.sh journeys") }
    return port
}

func fixtureURL(_ name: String) -> String { "http://127.0.0.1:\(fixturePort(name))" }
