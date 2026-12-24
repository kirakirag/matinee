import Foundation
import MatineeKit
import Observation

/// One controller per running app. Each platform refreshes its own views after a committed merge.
@MainActor @Observable
final class SyncController {
    private(set) var state: SyncEngineState
    var note: String?
    var pairingError: String?
    private(set) var isPairing = false
    private(set) var historyRevision = 0
    private(set) var playlistRevision = 0

    @ObservationIgnored private let engine: SyncEngine
    @ObservationIgnored private let onMerged: (SyncChangeSummary) -> Void

    init(store: Store, onMerged: @escaping (SyncChangeSummary) -> Void) {
        self.onMerged = onMerged
        let engine = SyncEngine(store: store)
        self.engine = engine
        self.state = engine.currentState()
        engine.onStateChange = { [weak self] next in
            Task { @MainActor in self?.state = next }
        }
        engine.onDidMerge = { [weak self] changes in
            Task { @MainActor in self?.didMerge(changes) }
        }
    }

    private func didMerge(_ changes: SyncChangeSummary) {
        note = changes.plainDescription
        if changes.history > 0 { historyRevision += 1 }
        if changes.playlists > 0 { playlistRevision += 1 }
        if !changes.isEmpty { onMerged(changes) }
    }

    func start() {
        engine.start()
    }

    /// Back in the foreground: iOS stopped the listeners while the app was in the background.
    func resume() {
        engine.resume()
    }

    func syncNow() async {
        note = nil
        await engine.syncAll()
    }

    func showPairingCode() {
        pairingError = nil
        _ = engine.beginPairing()
    }

    func cancelPairingCode() {
        engine.cancelPairing()
    }

    func unpair(_ device: SyncDevice) {
        engine.unpair(deviceId: device.id)
    }

    /// This device's pairing QR code contents, while a code is shown.
    var invite: SyncInvite? {
        guard let secret = state.pairingSecret, let port = state.pairingPort else { return nil }
        let hosts = SyncInvite.reachableAddresses()
        return hosts.isEmpty ? nil : SyncInvite(secret: secret, deviceId: state.deviceId, name: state.deviceName, port: port,
                                                hosts: hosts)
    }

    /// Pairs with the device whose QR code was scanned. Its addresses (Tailscale, local network) are all tried at
    /// once and the first that answers wins, so an unreachable one doesn't hold things up. The first sync runs
    /// afterwards in the background.
    func pair(invite: SyncInvite) async -> Bool {
        guard !isPairing else { return false }
        if let id = invite.deviceId, state.pairedDevices.contains(where: { $0.id == id }) {
            note = "Already paired with \(invite.name)."
            Task { await engine.syncAll() }
            return true
        }
        isPairing = true
        pairingError = nil
        defer { isPairing = false }
        let engine = self.engine
        let paired: (SyncDevice, String)? = await withTaskGroup(of: (SyncDevice, String)?.self) { group in
            for host in invite.hosts {
                group.addTask {
                    guard let device = try? await engine.pair(host: host, pairingPort: invite.port, secret: invite.secret)
                    else { return nil }
                    return (device, host)
                }
            }
            for await result in group {
                if let result { group.cancelAll(); return result }
            }
            return nil
        }
        guard let (device, host) = paired else {
            pairingError = "Couldn't reach \(invite.name). Check both devices are on the same Wi-Fi or on Tailscale."
            return false
        }
        note = "Paired with \(device.name)."
        Task { _ = try? await engine.sync(with: device.id, host: host, port: device.lastPort ?? SyncEngine.defaultPort) }
        return true
    }

    func pair(peer: DiscoveredSyncPeer?, host: String, code: String) async -> Bool {
        guard !isPairing else { return false }
        isPairing = true
        pairingError = nil
        defer { isPairing = false }
        do {
            let device: SyncDevice
            let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if let peer {
                device = try await engine.pair(with: peer, code: code)
                Task { _ = try? await engine.sync(with: device.id, endpoint: peer.endpoint) }
            } else if !trimmedHost.isEmpty {
                device = try await engine.pair(host: trimmedHost, code: code)
                Task { _ = try? await engine.sync(with: device.id, host: trimmedHost, port: device.lastPort ?? SyncEngine.defaultPort) }
            } else {
                pairingError = "Choose a device or enter its address."
                return false
            }
            note = "Paired with \(device.name)."
            return true
        } catch {
            pairingError = error.localizedDescription
            return false
        }
    }

    func preview(_ url: URL) async throws -> SyncImportPreview {
        let store = engine.store
        return try await Task.detached { try SyncImportPreview.load(from: url, store: store) }.value
    }

    func merge(_ preview: SyncImportPreview) async throws {
        let store = engine.store
        let changes = try await Task.detached { try store.mergeSync(with: preview.snapshot).changes }.value
        didMerge(changes)
    }
}
