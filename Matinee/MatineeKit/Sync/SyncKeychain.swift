import Foundation
import Security
import Synchronization

/// A paired remote device and its permanent 256-bit pre-shared key.
public struct SyncDevice: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var key: Data
    public var lastHost: String?
    public var lastPort: UInt16?
    public var lastSyncedAt: Date?

    public init(id: String, name: String, key: Data, lastHost: String? = nil, lastPort: UInt16? = nil,
                lastSyncedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.key = key
        self.lastHost = lastHost
        self.lastPort = lastPort
        self.lastSyncedAt = lastSyncedAt
    }
}

/// Abstracts storage of this device's identity and paired device keys so tests never touch the user's Keychain.
public protocol SyncPeerStore: Sendable {
    func deviceIdentity() -> (id: String, name: String)
    func loadPeers() -> [SyncDevice]
    func savePeers(_ peers: [SyncDevice])
}

/// In-memory peer store for unit tests and loopback harnesses.
public final class MemoryPeerStore: SyncPeerStore, Sendable {
    private let identity: (id: String, name: String)
    private let peers: Mutex<[SyncDevice]>

    public init(id: String, name: String, peers: [SyncDevice] = []) {
        self.identity = (id, name)
        self.peers = Mutex(peers)
    }

    public func deviceIdentity() -> (id: String, name: String) { identity }
    public func loadPeers() -> [SyncDevice] { peers.withLock { $0 } }
    public func savePeers(_ newPeers: [SyncDevice]) { peers.withLock { $0 = newPeers } }
}

/// Stores paired device keys in the system Keychain and this device's random ID in UserDefaults.
public final class KeychainPeerStore: SyncPeerStore, Sendable {
    private static let service = "local.kirakirag.matinee.sync"
    private static let account = "paired-devices-v1"
    private static let deviceIdKey = "syncDeviceId"

    public init() {}

    public func deviceIdentity() -> (id: String, name: String) {
        let defaults = UserDefaults.standard
        let id: String
        if let existing = defaults.string(forKey: Self.deviceIdKey), !existing.isEmpty {
            id = existing
        } else {
            id = UUID().uuidString.lowercased()
            defaults.set(id, forKey: Self.deviceIdKey)
        }
        return (id, Self.defaultDeviceName())
    }

    public func loadPeers() -> [SyncDevice] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: Self.account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return [] }
        return (try? JSONDecoder().decode([SyncDevice].self, from: data)) ?? []
    }

    public func savePeers(_ peers: [SyncDevice]) {
        guard let data = try? JSONEncoder().encode(peers) else { return }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: Self.account,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery.merge(attributes) { _, new in new }
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private static func defaultDeviceName() -> String {
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return "iPhone"
        #endif
    }
}
