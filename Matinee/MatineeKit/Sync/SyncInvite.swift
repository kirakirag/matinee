import Darwin
import Foundation

/// What a pairing QR code carries: a one-time secret, the pairing port, and every address the showing device can be
/// reached at (local network and Tailscale), so the scanning device connects without discovery or typing.
public struct SyncInvite: Equatable, Sendable {
    public static let scheme = "matinee-pair"

    /// Random, unlike the 6-digit code, so it can't be guessed.
    public let secret: String
    /// The showing device's sync ID, so a device that's already paired with it can say so instead of pairing again.
    public let deviceId: String?
    public let name: String
    public let port: UInt16
    public let hosts: [String]

    public init(secret: String, deviceId: String? = nil, name: String, port: UInt16, hosts: [String]) {
        self.secret = secret
        self.deviceId = deviceId
        self.name = name
        self.port = port
        self.hosts = hosts
    }

    public var url: URL {
        var parts = URLComponents()
        parts.scheme = Self.scheme
        parts.queryItems = [
            URLQueryItem(name: "s", value: secret),
            URLQueryItem(name: "i", value: deviceId),
            URLQueryItem(name: "n", value: name),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "h", value: hosts.joined(separator: ",")),
        ]
        return parts.url!
    }

    /// Nil for anything that isn't a complete invite (another QR code, a mangled scan).
    public init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == Self.scheme else {
            return nil
        }
        func item(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
        guard let secret = item("s"), Data(base64Encoded: secret)?.count == 32,
              let port = item("p").flatMap(UInt16.init), port > 0,
              let hosts = item("h")?.split(separator: ",").map(String.init).filter({ !$0.isEmpty }), !hosts.isEmpty
        else { return nil }
        self.init(secret: secret, deviceId: item("i").flatMap { $0.isEmpty ? nil : $0 }, name: item("n") ?? "Device",
                  port: port, hosts: hosts)
    }

    /// This device's IPv4 addresses that another device could reach: Tailscale (100.64.0.0/10) first, as it works
    /// anywhere, then private local-network addresses. Loopback and link-local addresses are left out.
    public static func reachableAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var tailscale: [String] = [], local: [String] = []
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0,
                              NI_NUMERICHOST) == 0 else { continue }
            let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let octets = ip.split(separator: ".").compactMap { Int($0) }
            guard octets.count == 4, !(octets[0] == 169 && octets[1] == 254) else { continue }
            if octets[0] == 100 && (64...127).contains(octets[1]) {
                tailscale.append(ip)
            } else if octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
                        || (octets[0] == 192 && octets[1] == 168) {
                local.append(ip)
            }
        }
        return Array(NSOrderedSet(array: tailscale + local)) as? [String] ?? tailscale + local
    }
}

#if canImport(CoreImage)
import CoreImage
import CoreImage.CIFilterBuiltins

extension SyncInvite {
    /// The invite as a QR code, `pixelsPerModule` pixels for each of its squares (crisp at any display scale).
    public func qrCode(pixelsPerModule: CGFloat = 12) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.absoluteString.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: pixelsPerModule, y: pixelsPerModule))
        else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
#endif
