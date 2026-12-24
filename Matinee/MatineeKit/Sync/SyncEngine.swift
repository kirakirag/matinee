import CryptoKit
import Foundation
import Network
import Security
import Synchronization

/// A device discovered on the local network advertising `_matinee._tcp`.
public struct DiscoveredSyncPeer: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let acceptsPairing: Bool
    public let pairingPort: UInt16?
    public let endpoint: NWEndpoint

    public init(id: String, name: String, acceptsPairing: Bool, pairingPort: UInt16? = nil, endpoint: NWEndpoint) {
        self.id = id
        self.name = name
        self.acceptsPairing = acceptsPairing
        self.pairingPort = pairingPort
        self.endpoint = endpoint
    }
}

/// Immutable snapshot of `SyncEngine`'s observable state pushed to UI wrappers.
public struct SyncEngineState: Sendable, Equatable {
    public var deviceId: String
    public var deviceName: String
    public var listeningPort: UInt16?
    public var pairingCode: String?
    public var pairedDevices: [SyncDevice]
    public var discoveredPeers: [DiscoveredSyncPeer]
    public var isSyncing: Bool
    public var lastSyncedAt: Date?
    public var lastStatus: String?
    public var lastError: String?
    /// The port the pairing listener actually got (for the pairing QR code), while a code is shown.
    public var pairingPort: UInt16?
    /// What the pairing QR code carries instead of `pairingCode`.
    public var pairingSecret: String?

    public init(
        deviceId: String,
        deviceName: String,
        listeningPort: UInt16? = nil,
        pairingCode: String? = nil,
        pairedDevices: [SyncDevice] = [],
        discoveredPeers: [DiscoveredSyncPeer] = [],
        isSyncing: Bool = false,
        lastSyncedAt: Date? = nil,
        lastStatus: String? = nil,
        lastError: String? = nil,
        pairingPort: UInt16? = nil,
        pairingSecret: String? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.listeningPort = listeningPort
        self.pairingCode = pairingCode
        self.pairedDevices = pairedDevices
        self.discoveredPeers = discoveredPeers
        self.isSyncing = isSyncing
        self.lastSyncedAt = lastSyncedAt
        self.lastStatus = lastStatus
        self.lastError = lastError
        self.pairingPort = pairingPort
        self.pairingSecret = pairingSecret
    }
}

/// Bonjour + TLS-PSK device sync server and client (also supports direct host/port for Tailscale).
///
/// Security model:
/// - Paired sync uses a listener carrying only paired devices' 256-bit pre-shared keys (TLS 1.2 PSK).
/// - When pairing mode is open (a 6-digit code shown on screen, 2-minute timeout, max 5 failed attempts), a separate
///   short-lived TLS-PSK listener accepts pairing handshakes authenticated with the code or with the QR code's random
///   secret. It never accepts sync messages and never exposes user data. The devices exchange public keys, each derives
///   the permanent key itself, and it closes: a recording of the pairing is no use, even to someone who finds the code.
///   Someone intercepting the connection as the code is typed could still guess it; a scanned QR code rules that out.
public final class SyncEngine: @unchecked Sendable {
    public static let bonjourType = "_matinee._tcp"
    public static let pairingBonjourType = "_matinee-pair._tcp"
    public static let defaultPort: UInt16 = 47921
    public static let defaultPairingPort: UInt16 = 47922
    public static let maxPairingAttempts = 5
    public static let pairingTTL: TimeInterval = 120

    public let store: Store
    public let peerStore: SyncPeerStore
    public var onStateChange: (@Sendable (SyncEngineState) -> Void)?
    public var onDidMerge: (@Sendable (SyncChangeSummary) -> Void)?

    private let queue = DispatchQueue(label: "local.kirakirag.matinee.sync")
    private let enableBonjour: Bool
    private let preferredPort: UInt16?
    private let preferredPairingPort: UInt16?
    private let identity: (id: String, name: String)

    private var syncListener: NWListener?
    private var pairingListener: NWListener?
    private var browser: NWBrowser?
    private var pairingTimer: DispatchWorkItem?
    private var pairingCode: String?
    private var pairingSecret: String?
    private var pairingFailures = 0
    private var pairingPort: UInt16?
    private var pendingPair: (device: SyncDevice, publicKey: Data, connection: NWConnection)?
    private var discovered: [String: DiscoveredSyncPeer] = [:]
    private var peers: [SyncDevice] = []
    private var lastSyncedAt: Date?
    private var lastAttemptByPeer: [String: Date] = [:]
    private var activeSyncs = 0
    private var lastStatus: String?
    private var lastError: String?
    private var started = false

    public init(
        store: Store,
        peerStore: SyncPeerStore = KeychainPeerStore(),
        enableBonjour: Bool = true,
        preferredPort: UInt16? = defaultPort,
        preferredPairingPort: UInt16? = defaultPairingPort
    ) {
        self.store = store
        self.peerStore = peerStore
        self.enableBonjour = enableBonjour
        self.preferredPort = preferredPort
        self.preferredPairingPort = preferredPairingPort
        self.identity = peerStore.deviceIdentity()
        self.peers = peerStore.loadPeers()
        self.lastSyncedAt = self.peers.compactMap(\.lastSyncedAt).max()
    }

    deinit {
        pairingTimer?.cancel()
        pendingPair?.connection.cancel()
        pairingListener?.cancel()
        syncListener?.cancel()
        browser?.cancel()
    }

    public func currentState() -> SyncEngineState {
        queue.sync { snapshotState() }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.restartSyncListener()
            if self.enableBonjour { self.startBrowser() }
            self.emitState()
        }
    }

    /// Starts the listeners and the browser afresh, e.g. when an iOS app returns to the foreground: iOS shuts them
    /// down in the background, and Bonjour then reports them as defunct.
    public func resume() {
        queue.async { [weak self] in
            guard let self, self.started else { return }
            self.lastError = nil
            self.restartSyncListener()
            if let code = self.pairingCode { self.restartPairingListener(code: code) }
            if self.enableBonjour {
                self.startBrowser()
            }
            self.emitState()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.started = false
            self.stopPairingInternal()
            self.discardPendingPair()
            self.syncListener?.cancel()
            self.syncListener = nil
            self.browser?.cancel()
            self.browser = nil
            self.discovered.removeAll()
            self.emitState()
        }
    }

    /// Opens pairing mode with a fresh 6-digit code (2-minute timeout, max 5 failed attempts).
    public func beginPairing() -> String {
        queue.sync {
            if pendingPair != nil {
                discardPendingPair()
                restartSyncListener()
            }
            let code = SyncCrypto.generatePairingCode()
            pairingCode = code
            pairingSecret = SyncCrypto.generatePairingSecret()
            pairingFailures = 0
            restartPairingListener(code: code)
            if syncListener != nil { updateTXTRecord() }
            schedulePairingExpiry()
            emitState()
            return code
        }
    }

    public func cancelPairing() {
        queue.async { [weak self] in
            self?.stopPairingInternal()
            self?.emitState()
        }
    }

    public func unpair(deviceId: String) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.pendingPair?.device.id == deviceId { self.discardPendingPair() }
            self.peers.removeAll { $0.id == deviceId }
            self.peerStore.savePeers(self.peers)
            self.lastSyncedAt = self.peers.compactMap(\.lastSyncedAt).max()
            self.restartSyncListener()
            self.emitState()
        }
    }

    /// Pairs with a discovered Bonjour peer using the 6-digit code shown on that peer.
    public func pair(with peer: DiscoveredSyncPeer, code: String) async throws -> SyncDevice {
        let pairingEndpoint = NWEndpoint.service(name: peer.id, type: Self.pairingBonjourType, domain: "local.", interface: nil)
        return try await pair(endpoint: pairingEndpoint, secret: Self.validated(code), rememberHost: nil)
    }

    /// Pairs with a peer by direct host/IP and pairing port (e.g. over Tailscale where Bonjour doesn't cross).
    public func pair(host: String, pairingPort: UInt16 = defaultPairingPort, code: String) async throws -> SyncDevice {
        try await pair(host: host, pairingPort: pairingPort, secret: Self.validated(code))
    }

    /// Pairs with the peer showing a QR code, using the secret in it.
    public func pair(host: String, pairingPort: UInt16, secret: String) async throws -> SyncDevice {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, pairingPort != 0, let nwPort = NWEndpoint.Port(rawValue: pairingPort) else {
            throw SyncTransportError.invalidAddress
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
        return try await pair(endpoint: endpoint, secret: secret, rememberHost: trimmed)
    }

    private static func validated(_ code: String) throws -> String {
        let digits = SyncCrypto.normalizePairingCode(code)
        guard digits.count == 6 else { throw SyncTransportError.invalidCode }
        return digits
    }

    private func pair(endpoint: NWEndpoint, secret: String, rememberHost: String?) async throws -> SyncDevice {
        let psk = SyncCrypto.pairingPSK(secret: secret)
        let params = Self.makeTLSParameters(psks: [psk], clientIdentity: psk.identity)
        let own = Curve25519.KeyAgreement.PrivateKey()
        let request = SyncMessage.pairRequest(deviceId: identity.id, deviceName: identity.name,
                                              publicKey: own.publicKey.rawRepresentation)
        let reply = try await Self.exchange(endpoint: endpoint, parameters: params, send: request)
        try Task.checkCancellation()

        guard case .pairAccepted(let remoteId, let remoteName, let publicKey, let remoteSyncPort) = reply,
              let key = SyncCrypto.sharedKey(own, with: publicKey) else {
            if case .error(let msg) = reply { throw SyncTransportError.remoteError(msg) }
            throw SyncTransportError.pairingFailed
        }

        let device = SyncDevice(id: remoteId, name: remoteName, key: key,
                                lastHost: rememberHost, lastPort: remoteSyncPort, lastSyncedAt: nil)
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                guard let self else { return cont.resume() }
                self.upsertPeer(device)
                self.restartSyncListener()
                self.lastStatus = "Paired with \(remoteName)."
                self.lastError = nil
                self.emitState()
                cont.resume()
            }
        }
        return device
    }

    /// Syncs both ways with a specific paired device at a known endpoint (Bonjour or direct host:port).
    @discardableResult
    public func sync(with deviceId: String, endpoint: NWEndpoint,
                     rememberHost: String? = nil, rememberPort: UInt16? = nil) async throws -> SyncChangeSummary {
        guard let peer = queue.sync(execute: { peers.first { $0.id == deviceId } }) else {
            throw SyncTransportError.unknownPeer
        }
        queue.async { [weak self] in
            self?.activeSyncs += 1
            self?.lastError = nil
            self?.emitState()
        }
        defer {
            queue.async { [weak self] in
                self?.activeSyncs -= 1
                self?.emitState()
            }
        }

        do {
            let local = try store.syncSnapshot()
            let pskIdentity = SyncCrypto.peerIdentity(deviceId: identity.id)
            let params = Self.makeTLSParameters(psks: [(pskIdentity, peer.key)], clientIdentity: pskIdentity)
            let message = SyncMessage.sync(deviceId: identity.id, deviceName: identity.name, snapshot: local)
            let reply = try await Self.exchange(endpoint: endpoint, parameters: params, send: message)

            guard case .syncResult(let remoteId, let remoteName, let mergedFromRemote) = reply, remoteId == deviceId else {
                if case .error(let msg) = reply { throw SyncTransportError.remoteError(msg) }
                throw SyncTransportError.unexpectedReply
            }

            // An unpair or a fresh pairing can happen while the network request is outstanding. Never put
            // the old peer back, or apply a response to a library whose connection was revoked.
            let changes = try queue.sync {
                guard var updated = peers.first(where: { $0.id == deviceId && $0.key == peer.key }) else {
                    throw SyncTransportError.unknownPeer
                }
                let (_, changes) = try store.mergeSync(with: mergedFromRemote)
                let now = Date.now
                updated.name = remoteName
                updated.lastSyncedAt = now
                if let rememberHost { updated.lastHost = rememberHost }
                if let rememberPort { updated.lastPort = rememberPort }
                upsertPeer(updated)
                lastSyncedAt = now
                lastStatus = changes.plainDescription
                lastError = nil
                emitState()
                return changes
            }
            if !changes.isEmpty { onDidMerge?(changes) }
            return changes
        } catch {
            queue.async { [weak self] in
                self?.lastError = error.localizedDescription
                self?.emitState()
            }
            throw error
        }
    }

    /// Syncs against a direct host/IP and port (Tailscale or manual address).
    @discardableResult
    public func sync(with deviceId: String, host: String, port: UInt16 = defaultPort) async throws -> SyncChangeSummary {
        guard port != 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SyncTransportError.invalidAddress
        }
        return try await sync(with: deviceId,
                              endpoint: .hostPort(host: .init(host), port: nwPort),
                              rememberHost: host,
                              rememberPort: port)
    }

    /// Syncs with every currently reachable paired device (Bonjour discovery or saved host:port).
    public func syncAll() async {
        let targets: [(String, NWEndpoint, String?, UInt16?)] = queue.sync {
            peers.compactMap { peer in
                if let found = discovered[peer.id] {
                    return (peer.id, found.endpoint, nil, nil)
                }
                // Older builds could save the placeholder port while a listener was starting.
                let saved = peer.lastPort.flatMap { $0 == 0 ? nil : $0 } ?? Self.defaultPort
                if let host = peer.lastHost, !host.isEmpty, let port = NWEndpoint.Port(rawValue: saved) {
                    return (peer.id, .hostPort(host: .init(host), port: port), host, saved)
                }
                return nil
            }
        }
        for (id, endpoint, host, port) in targets {
            _ = try? await sync(with: id, endpoint: endpoint, rememberHost: host, rememberPort: port)
        }
    }

    // MARK: Listeners & Browser (queue-confined)

    /// A listener on a taken port fails after it starts (EADDRINUSE), not when it's made: start again on any port.
    private static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error { return code == .EADDRINUSE }
        return false
    }

    /// Bonjour's registration died (e.g. the app was in the background): worth starting again, not worth showing.
    private static func isTransient(_ error: NWError) -> Bool {
        if case .dns = error { return true }
        return false
    }

    private func restartSyncListener(onPreferredPort: Bool = true) {
        syncListener?.cancel()
        syncListener = nil
        var accepted = peers
        if let device = pendingPair?.device {
            accepted.removeAll { $0.id == device.id }
            accepted.append(device)
        }
        let psks = accepted.map { (SyncCrypto.peerIdentity(deviceId: $0.id), $0.key) }
        guard !psks.isEmpty || enableBonjour else { return }
        let params = Self.makeTLSParameters(psks: psks, clientIdentity: nil)
        let listener: NWListener
        do {
            if onPreferredPort, let port = preferredPort, let nwPort = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: params, on: nwPort)
            } else {
                listener = try NWListener(using: params)
            }
        } catch {
            // Preferred port busy: fall back to an ephemeral port.
            guard let fallback = try? NWListener(using: params) else {
                discardPendingPair()
                lastError = error.localizedDescription
                return
            }
            listener = fallback
        }
        syncListener = listener
        if enableBonjour {
            listener.service = NWListener.Service(name: identity.name, type: Self.bonjourType, txtRecord: makeTXTRecord())
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.syncListener === listener else { return }
            if case .ready = state {
                if let pending = self.pendingPair, let port = self.listeningPort {
                    self.pendingPair = nil
                    self.upsertPeer(pending.device)
                    self.lastStatus = "Paired with \(pending.device.name)."
                    Self.sendAndClose(
                        .pairAccepted(deviceId: self.identity.id, deviceName: self.identity.name,
                                      publicKey: pending.publicKey, syncPort: port),
                        on: pending.connection
                    )
                }
                self.lastError = nil
                self.emitState()
            } else if case .failed(let error) = state {
                if onPreferredPort, Self.isAddressInUse(error) {
                    self.restartSyncListener(onPreferredPort: false)
                    return
                }
                if Self.isTransient(error) {
                    self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, self.started, self.syncListener === listener else { return }
                        self.restartSyncListener()
                    }
                    return
                }
                self.discardPendingPair()
                self.lastError = error.localizedDescription
                self.emitState()
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.syncListener === listener else { return connection.cancel() }
            self.handleSyncConnection(connection, listener: listener)
        }
        listener.start(queue: queue)
    }

    private func restartPairingListener(code: String, onPreferredPort: Bool = true) {
        pairingListener?.cancel()
        pairingListener = nil
        pairingPort = nil
        let psks = [code, pairingSecret].compactMap { $0 }.map(SyncCrypto.pairingPSK)
        let params = Self.makeTLSParameters(psks: psks, clientIdentity: nil)
        let listener: NWListener
        do {
            if onPreferredPort, let port = preferredPairingPort, let nwPort = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: params, on: nwPort)
            } else {
                listener = try NWListener(using: params)
            }
        } catch {
            guard let fallback = try? NWListener(using: params) else {
                lastError = error.localizedDescription
                return
            }
            listener = fallback
        }
        pairingListener = listener
        if enableBonjour {
            listener.service = NWListener.Service(name: identity.id, type: Self.pairingBonjourType, txtRecord: makeTXTRecord())
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.pairingListener === listener else { return }
            if case .ready = state, let port = listener.port?.rawValue {
                self.pairingPort = port
                self.lastError = nil
                self.updateTXTRecord()
                self.emitState()
            } else if case .failed(let error) = state {
                if onPreferredPort, Self.isAddressInUse(error) {
                    self.restartPairingListener(code: code, onPreferredPort: false)
                    return
                }
                if Self.isTransient(error) {
                    self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, self.pairingCode == code, self.pairingListener === listener else { return }
                        self.restartPairingListener(code: code)
                    }
                    return
                }
                self.lastError = error.localizedDescription
                self.emitState()
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener, self.pairingListener === listener else { return connection.cancel() }
            self.handlePairingConnection(connection, listener: listener)
        }
        listener.start(queue: queue)
    }

    private func stopPairingInternal() {
        pairingTimer?.cancel()
        pairingTimer = nil
        pairingCode = nil
        pairingSecret = nil
        pairingFailures = 0
        pairingPort = nil
        pairingListener?.cancel()
        pairingListener = nil
        if syncListener != nil && enableBonjour { updateTXTRecord() }
    }

    private func discardPendingPair() {
        pendingPair?.connection.cancel()
        pendingPair = nil
    }

    private func schedulePairingExpiry() {
        pairingTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.stopPairingInternal()
            self?.emitState()
        }
        pairingTimer = work
        queue.asyncAfter(deadline: .now() + Self.pairingTTL, execute: work)
    }

    private func makeTXTRecord() -> NWTXTRecord {
        var record = NWTXTRecord()
        record["id"] = identity.id
        record["name"] = identity.name
        record["pair"] = pairingCode != nil ? "1" : "0"
        if let port = pairingPort {
            record["pairPort"] = String(port)
        }
        return record
    }

    private func updateTXTRecord() {
        guard enableBonjour else { return }
        syncListener?.service = NWListener.Service(name: identity.name, type: Self.bonjourType, txtRecord: makeTXTRecord())
    }

    private func startBrowser() {
        browser?.cancel()
        // After returning to the foreground, the new browser's first results are newly reachable again.
        discovered.removeAll()
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.bonjourType, domain: nil), using: params)
        self.browser = browser
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser else { return }
            var found: [String: DiscoveredSyncPeer] = [:]
            var newlyReachable: [DiscoveredSyncPeer] = []
            for result in results {
                guard case .service = result.endpoint,
                      case .bonjour(let txt) = result.metadata,
                      let id = txt["id"], !id.isEmpty, id != self.identity.id else { continue }
                let name = txt["name"] ?? id
                let acceptsPairing = txt["pair"] == "1"
                let pPort = txt["pairPort"].flatMap(UInt16.init)
                let peer = DiscoveredSyncPeer(id: id, name: name, acceptsPairing: acceptsPairing,
                                              pairingPort: pPort, endpoint: result.endpoint)
                found[id] = peer
                if self.discovered[id] == nil {
                    newlyReachable.append(peer)
                }
            }
            self.discovered = found
            self.emitState()
            for peer in newlyReachable where self.peers.contains(where: { $0.id == peer.id }) {
                self.autoSyncIfCooledDown(peer)
            }
        }
        browser.start(queue: queue)
    }

    private func autoSyncIfCooledDown(_ peer: DiscoveredSyncPeer) {
        let now = Date.now
        if let last = lastAttemptByPeer[peer.id], now.timeIntervalSince(last) < 10 { return }
        lastAttemptByPeer[peer.id] = now
        Task { [weak self] in
            try? await self?.sync(with: peer.id, endpoint: peer.endpoint)
        }
    }

    // MARK: Connection handlers (queue-confined)

    private func handleSyncConnection(_ connection: NWConnection, listener: NWListener) {
        connection.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.syncListener === listener else { return connection.cancel() }
            switch state {
            case .ready:
                Self.receiveFrame(on: connection) { [weak self] result in
                    guard let self, self.syncListener === listener else { return connection.cancel() }
                    switch result {
                    case .success(let message):
                        guard case .sync(let remoteId, let remoteName, let incoming) = message,
                              let peer = self.peers.first(where: { $0.id == remoteId }) else {
                            Self.sendAndClose(.error(message: "Device isn't paired."), on: connection)
                            return
                        }
                        do {
                            let (merged, changes) = try self.store.mergeSync(with: incoming)
                            let now = Date.now
                            var updated = peer
                            updated.name = remoteName
                            updated.lastSyncedAt = now
                            self.upsertPeer(updated)
                            self.lastSyncedAt = now
                            self.lastStatus = changes.plainDescription
                            self.lastError = nil
                            self.emitState()
                            if !changes.isEmpty { self.onDidMerge?(changes) }
                            Self.sendAndClose(.syncResult(deviceId: self.identity.id,
                                                          deviceName: self.identity.name,
                                                          snapshot: merged), on: connection)
                        } catch {
                            Self.sendAndClose(.error(message: error.localizedDescription), on: connection)
                        }
                    case .failure:
                        connection.cancel()
                    }
                }
            case .failed, .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func handlePairingConnection(_ connection: NWConnection, listener: NWListener) {
        connection.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.pairingListener === listener else { return connection.cancel() }
            switch state {
            case .ready:
                Self.receiveFrame(on: connection) { [weak self] result in
                    guard let self, self.pairingListener === listener else { return connection.cancel() }
                    let own = Curve25519.KeyAgreement.PrivateKey()
                    guard case .success(.pairRequest(let remoteId, let remoteName, let publicKey)) = result,
                          let key = SyncCrypto.sharedKey(own, with: publicKey) else {
                        Self.sendAndClose(.error(message: "Pairing request rejected."), on: connection)
                        return
                    }
                    // The sync listener may have to fall back to an ephemeral port. Only its ready
                    // event can tell the other device which port to remember for direct sync.
                    let device = SyncDevice(id: remoteId, name: remoteName, key: key)
                    self.pendingPair = (device, own.publicKey.rawRepresentation, connection)
                    self.stopPairingInternal()
                    self.restartSyncListener()
                    self.emitState()
                    let request = ObjectIdentifier(connection)
                    self.queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                        guard let self, let pending = self.pendingPair, ObjectIdentifier(pending.connection) == request else { return }
                        self.discardPendingPair()
                        self.restartSyncListener()
                        self.lastError = SyncTransportError.timedOut.localizedDescription
                        self.emitState()
                    }
                }
            case .failed:
                self.pairingFailures += 1
                if self.pairingFailures >= Self.maxPairingAttempts {
                    self.stopPairingInternal()
                    self.lastError = "Too many wrong codes. Try pairing again."
                    self.emitState()
                }
                connection.cancel()
            case .cancelled:
                connection.cancel()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func upsertPeer(_ device: SyncDevice) {
        if let idx = peers.firstIndex(where: { $0.id == device.id }) {
            peers[idx] = device
        } else {
            peers.append(device)
        }
        peers.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        peerStore.savePeers(peers)
    }

    private func snapshotState() -> SyncEngineState {
        SyncEngineState(
            deviceId: identity.id,
            deviceName: identity.name,
            listeningPort: listeningPort,
            pairingCode: pairingCode,
            pairedDevices: peers,
            discoveredPeers: discovered.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
            isSyncing: activeSyncs > 0,
            lastSyncedAt: lastSyncedAt,
            lastStatus: lastStatus,
            lastError: lastError,
            pairingPort: pairingPort,
            pairingSecret: pairingSecret
        )
    }

    private func emitState() {
        onStateChange?(snapshotState())
    }

    /// Returns the pairing listener's current bound port (used by loopback tests).
    public func currentPairingPort() -> UInt16? {
        queue.sync { pairingPort }
    }

    public func currentListeningPort() -> UInt16? {
        queue.sync { listeningPort }
    }

    /// An ephemeral listener can report .any before its actual port is assigned.
    private var listeningPort: UInt16? {
        syncListener?.port.flatMap { $0 == .any ? nil : $0.rawValue }
    }

    // MARK: TLS-PSK & Framing

    private static func makeTLSParameters(psks: [(identity: Data, key: Data)],
                                          clientIdentity: Data?) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        if let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(sec, suite)
        }
        for (id, key) in psks {
            let idData = makeDispatchData(id)
            let keyData = makeDispatchData(key)
            sec_protocol_options_add_pre_shared_key(sec, keyData, idData)
        }
        if let clientIdentity {
            let selected = makeDispatchData(clientIdentity)
            sec_protocol_options_set_pre_shared_key_selection_block(
                sec,
                { _, _, complete in complete(selected) },
                DispatchQueue(label: "local.kirakirag.matinee.sync.psk")
            )
        }
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        params.includePeerToPeer = true
        return params
    }

    private static func makeDispatchData(_ data: Data) -> __DispatchData {
        data.withUnsafeBytes { raw in
            let dd = DispatchData(bytes: raw)
            return dd as __DispatchData
        }
    }

    private static func exchange(endpoint: NWEndpoint, parameters: NWParameters,
                                 send message: SyncMessage) async throws -> SyncMessage {
        let frame = try message.encodeFrame()
        let queue = DispatchQueue(label: "local.kirakirag.matinee.sync.client")
        let connection = NWConnection(to: endpoint, using: parameters)
        // A QR scan races the advertised addresses. Cancelling the losing tasks must also stop their
        // connections, or the task group waits the full timeout for each unreachable address.
        let pending = Mutex<CheckedContinuation<SyncMessage, any Error>?>(nil)
        let finish: @Sendable (Result<SyncMessage, any Error>) -> Void = { result in
            let continuation = pending.withLock { current in
                defer { current = nil }
                return current
            }
            guard let continuation else { return }
            connection.cancel()
            continuation.resume(with: result)
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: frame, completion: .contentProcessed { error in
                            if let error { return finish(.failure(error)) }
                            receiveFrame(on: connection, completion: finish)
                        })
                    case .waiting(let error):
                        switch error {
                        case .posix(.ECONNREFUSED), .tls: finish(.failure(error))
                        default: break   // allow a transient network change until the timeout
                        }
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(SyncTransportError.cancelled))
                    default: break
                    }
                }
                pending.withLock { $0 = continuation }
                if Task.isCancelled { return finish(.failure(CancellationError())) }
                queue.asyncAfter(deadline: .now() + 15) { finish(.failure(SyncTransportError.timedOut)) }
                connection.start(queue: queue)
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

    private static func sendAndClose(_ message: SyncMessage, on connection: NWConnection) {
        guard let frame = try? message.encodeFrame() else {
            connection.cancel()
            return
        }
        connection.send(content: frame, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func receiveFrame(on connection: NWConnection,
                                     completion: @escaping @Sendable (Result<SyncMessage, any Error>) -> Void) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { header, _, isComplete, error in
            if let error { return completion(.failure(error)) }
            guard let header, header.count == 4 else {
                return completion(.failure(isComplete ? SyncTransportError.closed : SyncTransportError.malformedFrame))
            }
            let length = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard length > 0, length <= SyncMessage.maxFrameBytes else {
                return completion(.failure(SyncTransportError.malformedFrame))
            }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, bodyError in
                if let bodyError { return completion(.failure(bodyError)) }
                guard let body, body.count == length else {
                    return completion(.failure(SyncTransportError.malformedFrame))
                }
                do {
                    completion(.success(try SyncMessage.decodePayload(body)))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }
}

public enum SyncTransportError: LocalizedError, Equatable {
    case invalidCode
    case invalidAddress
    case unknownPeer
    case pairingFailed
    case unexpectedReply
    case remoteError(String)
    case timedOut
    case cancelled
    case closed
    case malformedFrame

    public var errorDescription: String? {
        switch self {
        case .invalidCode: "Enter the 6-digit code shown on the other device."
        case .invalidAddress: "That address couldn't be used."
        case .unknownPeer: "That device isn't paired."
        case .pairingFailed: "Pairing failed. Check the code and try again."
        case .unexpectedReply: "Received an unexpected reply."
        case .remoteError(let msg): msg
        case .timedOut: "The other device didn't respond."
        case .cancelled: "Sync was cancelled."
        case .closed: "The connection closed unexpectedly."
        case .malformedFrame: "Received invalid sync data."
        }
    }
}
