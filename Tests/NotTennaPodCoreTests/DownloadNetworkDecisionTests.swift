import Foundation
import Network
import Testing
@testable import NotTennaPodCore

/// Every network admission of the app's Mobile updates rules over every state the monitor can report (`nativeState`):
/// satisfied or not, expensive or not, using cellular or not, Low Data Mode or not, on Wi-Fi, Ethernet or another
/// interface. The columns: R the network is restricted (the download dialog, refresh admission, pictures, streaming);
/// U an UNMETERED (Wi-Fi-only) download or refresh may run; C a CONNECTED one may run; A0/A1 automatic downloads are
/// admitted with "Automatic download" off/on for mobile updates (charging); X transcripts and chapter JSON are refused
/// with "Cover images" off.
@Suite @MainActor struct DownloadNetworkDecisionTests {
    private static let table: [(state: String, decisions: String)] = [
        ("sat - - - wifi", "011110"),
        ("sat - - - ethernet", "011110"),
        ("sat - - - other", "011110"),
        ("sat - - low wifi", "101001"),
        ("sat - - low ethernet", "101001"),
        ("sat - - low other", "101011"),
        ("sat - cell - wifi", "101001"),
        ("sat - cell - ethernet", "101111"),
        ("sat - cell - other", "101011"),
        ("sat - cell low wifi", "101001"),
        ("sat - cell low ethernet", "101001"),
        ("sat - cell low other", "101011"),
        ("sat exp - - wifi", "101001"),
        ("sat exp - - ethernet", "101111"),
        ("sat exp - - other", "101011"),
        ("sat exp - low wifi", "101001"),
        ("sat exp - low ethernet", "101001"),
        ("sat exp - low other", "101011"),
        ("sat exp cell - wifi", "101001"),
        ("sat exp cell - ethernet", "101111"),
        ("sat exp cell - other", "101011"),
        ("sat exp cell low wifi", "101001"),
        ("sat exp cell low ethernet", "101001"),
        ("sat exp cell low other", "101011"),
        ("off - - - wifi", "100001"),
        ("off - - - ethernet", "100001"),
        ("off - - - other", "100001"),
        ("off - - low wifi", "100001"),
        ("off - - low ethernet", "100001"),
        ("off - - low other", "100001"),
        ("off - cell - wifi", "100001"),
        ("off - cell - ethernet", "100001"),
        ("off - cell - other", "100001"),
        ("off - cell low wifi", "100001"),
        ("off - cell low ethernet", "100001"),
        ("off - cell low other", "100001"),
        ("off exp - - wifi", "100001"),
        ("off exp - - ethernet", "100001"),
        ("off exp - - other", "100001"),
        ("off exp - low wifi", "100001"),
        ("off exp - low ethernet", "100001"),
        ("off exp - low other", "100001"),
        ("off exp cell - wifi", "100001"),
        ("off exp cell - ethernet", "100001"),
        ("off exp cell - other", "100001"),
        ("off exp cell low wifi", "100001"),
        ("off exp cell low ethernet", "100001"),
        ("off exp cell low other", "100001"),
    ]

    private static func state(_ description: String) -> DownloadNetworkState {
        let words = description.split(separator: " ").map(String.init)
        return DownloadNetworkMonitor.nativeState(status: words[0] == "sat" ? .satisfied : .unsatisfied, isExpensive: words[1] == "exp",
            usesCellular: words[2] == "cell", usesWiFi: words[4] == "wifi", usesEthernet: words[4] == "ethernet",
            isConstrained: words[3] == "low")
    }

    @Test func everyStateIsDecidedAsTheTableSays() async throws {
        #expect(Self.table.count == 48)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NetworkDecisions-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = try MobileNetworkPreferenceStore(file: root.appendingPathComponent("mobile.json"))
        try preferences.updateAllowed([])
        let monitor = DownloadNetworkMonitor(startMonitoring: false)
        let admission = AuxiliaryNetworkAdmission(network: monitor, preferences: preferences)
        for row in Self.table {
            let state = Self.state(row.state)
            monitor.update(state)
            func automatic(_ mobile: Bool) -> Bool {
                AutomaticDownloadPolicy.permitted(connection: state.automaticDownloadConnection, allowMobile: mobile, charging: true,
                                                  preferences: .init())
            }
            let refused = try await admission.allowance(.smallMetadata) == nil
            let actual = [state.restricted, DownloadNetworkConstraint.unmetered.permits(state), DownloadNetworkConstraint.connected.permits(state),
                          automatic(false), automatic(true), refused].map { $0 ? "1" : "0" }.joined()
            #expect(actual == row.decisions, "\(row.state): R U C A0 A1 X")
        }
    }
}
