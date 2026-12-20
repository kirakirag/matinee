import AppKit
import MatineeKit
import SwiftUI

struct SyncSettingsSection: View {
    let sync: SyncController
    @State private var showPairing = false

    var body: some View {
        Section {
            ForEach(sync.state.pairedDevices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(lastSyncedText(device.lastSyncedAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Unpair") { sync.unpair(device) }
                }
            }
            // In place rather than a sheet: a SwiftUI sheet on the Mac stops ⌘Q while it's open.
            if showPairing {
                MacPairDeviceForm(sync: sync) { showPairing = false }
            } else {
                Button("Add Device…") {
                    sync.pairingError = nil
                    showPairing = true
                }
            }
        } header: {
            Text("Sync")
        } footer: {
            Text(sync.note ?? "Keeps history, resume positions, subscriptions, hidden videos and recent playlists the same on your devices whenever they're on the same network or Tailscale.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func lastSyncedText(_ date: Date?) -> String {
        guard let date else { return "Not synced yet" }
        return "Synced " + date.formatted(.relative(presentation: .named))
    }
}

/// Pairing works from either side: this Mac shows its code for the other device, or the user picks the other device
/// and types the code it shows. The form closes as soon as a new device is paired, whichever side started it.
private struct MacPairDeviceForm: View {
    let sync: SyncController
    let dismiss: () -> Void

    @State private var selectedId: String?
    @State private var address = ""
    @State private var code = ""
    @State private var enterCode = false
    @State private var pairedAtStart: Set<String> = []
    @State private var closing = false

    private var selectedPeer: DiscoveredSyncPeer? {
        sync.state.discoveredPeers.first { $0.id == selectedId }
    }

    private var canPair: Bool {
        SyncCrypto.normalizePairingCode(code).count == 6 &&
            (!address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedPeer != nil) &&
            !sync.isPairing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let ownCode = sync.state.pairingCode {
                VStack(spacing: 8) {
                    if let qr = sync.invite?.qrCode() {
                        Image(decorative: qr, scale: 2)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 200, height: 200)
                    }
                    Text("Scan with Matinee on your iPhone, or enter")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(SyncCrypto.formatPairingCode(ownCode))
                        .font(.title.monospacedDigit().weight(.semibold))
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
            }

            DisclosureGroup(isExpanded: $enterCode) {
                VStack(alignment: .leading, spacing: 10) {
                    if !sync.state.discoveredPeers.isEmpty {
                        Picker("Device", selection: $selectedId) {
                            ForEach(sync.state.discoveredPeers) { peer in
                                Text(peer.name).tag(Optional(peer.id))
                            }
                            Text("Other (address below)").tag(String?.none)
                        }
                    }
                    if selectedPeer == nil {
                        TextField("Address", text: $address, prompt: Text("Tailscale name or address"))
                    }
                    TextField("Code", text: $code, prompt: Text("Its code"))
                        .font(.body.monospacedDigit())
                }
                .padding(.top, 6)
            } label: {
                // The whole label toggles it, not just the arrow.
                Button("Enter a code instead") { withAnimation { enterCode.toggle() } }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
            }

            if let error = sync.pairingError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button(enterCode ? "Cancel" : "Done") { dismiss() }
                if enterCode {
                    Button("Pair") {
                        Task {
                            if await sync.pair(peer: selectedPeer, host: address, code: code) { dismiss() }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canPair)
                }
            }
        }
        .padding(.vertical, 8)
        .onAppear {
            pairedAtStart = Set(sync.state.pairedDevices.map(\.id))
            if sync.state.pairingCode == nil { sync.showPairingCode() }
            if selectedId == nil {
                selectedId = sync.state.discoveredPeers.first(where: \.acceptsPairing)?.id
                    ?? sync.state.discoveredPeers.first?.id
            }
        }
        .onDisappear {
            closing = true
            sync.cancelPairingCode()
        }
        // A code lasts 2 minutes; while the form stays open, show a fresh one.
        .onChange(of: sync.state.pairingCode) { _, code in
            if code == nil, !closing { sync.showPairingCode() }
        }
        .onChange(of: sync.state.pairedDevices.map(\.id)) { _, ids in
            if !Set(ids).subtracting(pairedAtStart).isEmpty { dismiss() }   // paired from the other side
        }
    }
}
