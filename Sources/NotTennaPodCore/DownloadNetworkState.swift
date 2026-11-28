import Foundation

public enum DownloadNetworkConstraint: String, Codable, Equatable, Sendable {
    case connected, unmetered

    public init(ignoreConstraints: Bool, allowMobile: Bool) {
        self = ignoreConstraints || allowMobile ? .connected : .unmetered
    }

    /// UNMETERED: an unrestricted network (`DownloadNetworkState.restricted`). WorkManager's NET_CAPABILITY_NOT_METERED
    /// on Android, where a cellular network the carrier calls unmetered also passes; iOS reports none, and Android's
    /// periodic refresh refuses one anyway, so a network using cellular never passes here.
    public func permits(_ network: DownloadNetworkState) -> Bool {
        network.connected && (self == .connected || !network.restricted)
    }
}

public struct DownloadNetworkState: Equatable, Sendable {
    public let connected: Bool
    public let metered: Bool
    public let cellular: Bool
    public let vpnOverWiFi: Bool
    /// Low Data Mode (`NWPath.isConstrained`): Android's metered network for what the Mobile updates settings govern
    /// (pictures, refresh, streaming, downloads, automatic downloads), on every interface. Ordinary server sync ignores it.
    public let constrained: Bool
    public enum Transport: Sendable { case wifi, ethernet, other }
    public let transport: Transport
    /// Automatic download's admission by interface (Android's `isAutoDownloadAllowed`): Wi-Fi is admitted unless restricted
    /// (metered, or in Low Data Mode) and Ethernet unless in Low Data Mode (Android admits Ethernet even when metered),
    /// whatever the mobile option; other networks follow it.
    public var automaticDownloadConnection: AutomaticDownloadPolicy.Connection {
        guard connected else { return .unavailable }
        switch transport {
        case .wifi: return .wifi(metered: restricted)
        case .ethernet: return .ethernet(restricted: constrained)
        case .other: return .other(restricted: restricted)
        }
    }

    public init(connected: Bool, metered: Bool, cellular: Bool, vpnOverWiFi: Bool = false, transport: Transport = .other,
                constrained: Bool = false) {
        self.connected = connected
        self.metered = metered
        self.cellular = cellular
        self.vpnOverWiFi = vpnOverWiFi
        self.transport = transport
        self.constrained = constrained
    }

    /// The one restricted network of the Mobile updates options (Android's `isNetworkRestricted`, with Low Data Mode as
    /// metered): offline or unknown to the path, metered (an expensive path: cellular, a hotspot), using cellular, or in
    /// Low Data Mode. Every admission reads it: downloads' UNMETERED, refresh, pictures, transcripts and chapters,
    /// streaming, and automatic download (by interface: `automaticDownloadConnection`).
    public var restricted: Bool { !connected || metered || cellular || constrained }
}
