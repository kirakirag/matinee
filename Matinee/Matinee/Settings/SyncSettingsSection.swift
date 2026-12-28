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
                    PairedDeviceLabel(device: device)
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
            Text(sync.note ?? SyncController.about)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Pairing works from either side: this Mac shows its code for the other device, or the user picks the other device
/// and types the code it shows. The form closes as soon as a new device is paired, whichever side started it.
private struct MacPairDeviceForm: View {
    let sync: SyncController
    let dismiss: () -> Void

    @State private var entry = PairingEntry()
    @State private var enterCode = false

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
                        Picker("Device", selection: $entry.selectedId) {
                            ForEach(sync.state.discoveredPeers) { peer in
                                Text(peer.name).tag(Optional(peer.id))
                            }
                            Text("Other (address below)").tag(String?.none)
                        }
                    }
                    if entry.peer(sync) == nil {
                        TextField("Address", text: $entry.address, prompt: Text("Tailscale name or address"))
                    }
                    TextField("Code", text: $entry.code, prompt: Text("Its code"))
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
                        Task { if await entry.pair(sync) { dismiss() } }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!entry.canPair(sync))
                }
            }
        }
        .padding(.vertical, 8)
        .onAppear { entry.selectNearby(sync) }
        .modifier(PairingCodeShown(sync: sync, dismiss: dismiss))
    }
}
