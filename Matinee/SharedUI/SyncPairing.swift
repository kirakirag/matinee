import MatineeKit
import SwiftUI

extension SyncController {
    static let about = "Keeps history, resume positions, subscriptions, hidden videos and recent playlists the same on your devices whenever they're on the same network or Tailscale."
}

/// A paired device and when it last synced.
struct PairedDeviceLabel: View {
    let device: SyncDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(device.name)
            Text(device.lastSyncedAt.map { "Synced " + $0.formatted(.relative(presentation: .named)) } ?? "Not synced yet")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The other device, picked or by address, and the code it shows.
@MainActor struct PairingEntry {
    var selectedId: String?
    var address = ""
    var code = ""

    func peer(_ sync: SyncController) -> DiscoveredSyncPeer? {
        sync.state.discoveredPeers.first { $0.id == selectedId }
    }

    func canPair(_ sync: SyncController) -> Bool {
        SyncCrypto.normalizePairingCode(code).count == 6 &&
            (!address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || peer(sync) != nil) &&
            !sync.isPairing
    }

    func pair(_ sync: SyncController) async -> Bool {
        await sync.pair(peer: peer(sync), host: address, code: code)
    }

    /// Starts on a device that's showing its code, else on any nearby.
    mutating func selectNearby(_ sync: SyncController) {
        guard selectedId == nil else { return }
        let peers = sync.state.discoveredPeers
        selectedId = (peers.first(where: \.acceptsPairing) ?? peers.first)?.id
    }
}

/// Shows this device's code for as long as the view is open, and closes it once a new device is paired, whichever
/// side started it.
struct PairingCodeShown: ViewModifier {
    let sync: SyncController
    let dismiss: () -> Void
    @State private var pairedAtStart: Set<String> = []
    @State private var closing = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                closing = false
                pairedAtStart = Set(sync.state.pairedDevices.map(\.id))
                if sync.state.pairingCode == nil { sync.showPairingCode() }
            }
            .onDisappear {
                closing = true
                sync.cancelPairingCode()
            }
            // A code lasts 2 minutes; while the view stays open, show a fresh one.
            .onChange(of: sync.state.pairingCode) { _, code in
                if code == nil, !closing { sync.showPairingCode() }
            }
            .onChange(of: sync.state.pairedDevices.map(\.id)) { _, ids in
                if !Set(ids).subtracting(pairedAtStart).isEmpty { dismiss() }   // paired from the other side
            }
    }
}
