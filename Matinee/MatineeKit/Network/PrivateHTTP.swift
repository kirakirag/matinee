import Foundation
#if DEBUG
import Network
#endif

/// HTTP for third-party services (YouTube's RSS, Google's suggestions, DeArrow, SponsorBlock, thumbnails) without
/// cookies or stored credentials. `URLSession.shared` stores any cookie a server sets and sends it back, which would
/// give every feed refresh and every typed search one stable identifier.
public enum PrivateHTTP {
    public static let session = URLSession(configuration: configuration(cache: nil))

    /// Ephemeral, without cookies or credentials; `cache` keeps responses (e.g. thumbnails), nil keeps none on disk.
    public static func configuration(cache: URLCache?) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        disableCookiesAndCredentials(in: config)
        if let cache { config.urlCache = cache }
        return config
    }

    /// A background download session cannot be ephemeral. Give it the same privacy settings.
    public static func disableCookiesAndCredentials(in config: URLSessionConfiguration) {
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        #if DEBUG
        // Testing only: `MATINEE_DEBUG_PROXY=<port>` sends this traffic through an HTTP CONNECT proxy on loopback.
        if let port = ProcessInfo.processInfo.environment["MATINEE_DEBUG_PROXY"].flatMap(UInt16.init).flatMap(NWEndpoint.Port.init) {
            config.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))]
        }
        #endif
    }
}
