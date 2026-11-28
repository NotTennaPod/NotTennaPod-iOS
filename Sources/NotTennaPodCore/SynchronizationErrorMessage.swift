import Foundation

/// The address a person types for gpodder.net or Nextcloud, as the sync client and the Nextcloud login both read it:
/// `https://` unless a scheme is given (`http` for an explicit port 80), a host, no user info, query or fragment, and a
/// port from 1 to 65,535 when one is given.
enum SynchronizationHost {
    static func components(_ host: String) throws -> URLComponents {
        let explicitScheme = host.contains("://")
        guard var components = URLComponents(string: explicitScheme ? host : "https://" + host),
              let name = components.host, !name.isEmpty, ["http", "https"].contains(components.scheme),
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true else { throw SynchronizationError.invalidHost }
        // URLComponents reports nil for a numeric port larger than Int.max; distinguish that malformed explicit port
        // from an omitted port.
        guard components.rangeOfPort == nil || components.port != nil else { throw SynchronizationError.invalidHost }
        if !explicitScheme, components.port == 80 { components.scheme = "http" }
        return components
    }
}

/// The login dialogs' wording that the app's strings hold under Android's keys.
public struct SynchronizationAuthenticationText: Sendable {
    /// `gpodnetsync_username_characters_error`.
    public var usernameCharacters: String
    /// `gpodnetauth_device_name_default`, with `%1$@` for the device model.
    public var deviceName: String
    /// `sync_status_error`: an attempt that ended without an answer.
    public var failed: String
    public init(usernameCharacters: String, deviceName: String, failed: String) {
        self.usernameCharacters = usernameCharacters; self.deviceName = deviceName; self.failed = failed
    }
}

/// What a failed gpodder.net or Nextcloud request tells the person, in the login dialogs and after a failed sync (the
/// in-app message or the "gpodder.net sync error" notification), as Android 3.12.1 words it. gpodder.net:
/// `GpodnetService.checkStatusCode`. Nextcloud's login: `NextcloudLoginFlow` ("Return code"); its sync:
/// `NextcloudSyncService.performRequest` ("Response code"). Android prefixes a wrapped exception's message with the
/// Java class of its cause (the gpodder.net login wraps every failure); only the message is kept here. Network failures
/// show the system's own description of their code, and anything else a generic one: never a server's or the
/// system's full error description, which can hold the request. Display only: whether a failure is retried is decided
/// from the error itself (`SynchronizationWorker`).
public enum SynchronizationErrorMessage {
    public enum Context: Sendable { case login, sync }

    /// The text for `error`; nil for a cancellation, which reports nothing of its own.
    public static func text(for error: any Error, backend: SynchronizationHTTPClient.Backend, host: String,
                            context: Context) -> String? {
        if error is CancellationError { return nil }
        if let error = error as? NextcloudAuthenticationError {
            switch error {
            case .timedOut: return URLError(.timedOut).localizedDescription
            case .browserUnavailable: return URLError(.unsupportedURL).localizedDescription
            }
        }
        if let error = error as? SynchronizationError {
            switch (error, backend) {
            case (.invalidHost, _): return URLError(.badURL).localizedDescription
            case (.invalidResponse, _): return URLError(.cannotParseResponse).localizedDescription
            case (.authentication, .gpodder): return "Wrong username or password"
            case (.httpStatus(let status), .gpodder):
                let name = (try? SynchronizationHost.components(host))?.host ?? "invalid-hostname"
                if status >= 500 { return "\(name) is currently unavailable (code \(status))" }
                // URLSession gives the status code, not HTTP/1's optional reason phrase: the system's description of
                // the code stands in for it.
                return "Unable to connect to \(name) (code \(status): \(HTTPURLResponse.localizedString(forStatusCode: status)))"
            case (.httpStatus(let status), .nextcloud):
                return context == .login ? "Return code \(status)" : "Response code: \(status)"
            default: break
            }
        }
        if let error = error as? URLError { return URLError(error.code).localizedDescription }
        return URLError(.unknown).localizedDescription
    }
}
