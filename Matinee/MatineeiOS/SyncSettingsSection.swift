import MatineeKit
import SwiftUI
import UIKit
import Vision
import VisionKit

/// Settings' entry to sync: one row with the state, opening the Sync page.
struct SyncSettingsSection: View {
    @Environment(AppState.self) private var app

    var body: some View {
        Section {
            NavigationLink {
                SyncPage()
            } label: {
                LabeledContent("Sync", value: summary)
            }
        }
    }

    private var summary: String {
        switch app.sync.state.pairedDevices.count {
        case 0: "Off"
        case 1: app.sync.state.pairedDevices[0].name
        case let n: "\(n) devices"
        }
    }
}

/// Paired devices and how to add one. Syncing itself is automatic whenever a paired device is reachable.
private struct SyncPage: View {
    @Environment(AppState.self) private var app
    @State private var showAddDevice = false

    var body: some View {
        let sync = app.sync
        List {
            Section {
                ForEach(sync.state.pairedDevices) { device in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(lastSyncedText(device.lastSyncedAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Unpair", role: .destructive) { sync.unpair(device) }
                    }
                }
                Button("Add Device") {
                    sync.pairingError = nil
                    showAddDevice = true
                }
            } footer: {
                if let note = sync.note {
                    Text(note)
                } else {
                    Text("Keeps history, resume positions, subscriptions, hidden videos and recent playlists the same on your devices whenever they're on the same network or Tailscale.")
                }
            }
        }
        .navigationTitle("Sync")
        .refreshable { await sync.syncNow() }
        .sheet(isPresented: $showAddDevice) {
            AddDeviceSheet(sync: sync)
                .modifier(SyncFileAlerts())
        }
    }

    private func lastSyncedText(_ date: Date?) -> String {
        guard let date else { return "Not synced yet" }
        return "Synced " + date.formatted(.relative(presentation: .named))
    }
}

/// Pairing works from either side. Scanning the other device's QR code is the main way; this device can show its own
/// code for another iPhone to scan (or a Mac to type), and typing the other device's code is the fallback. The sheet
/// closes as soon as a new device is paired, whichever side started it.
private struct AddDeviceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sync: SyncController

    private enum Mode: Hashable { case scan, myCode }
    @State private var mode: Mode = AddDeviceSheet.canScan ? .scan : .myCode
    @State private var pairedAtStart: Set<String> = []
    @State private var closing = false
    @State private var scanned: SyncInvite?

    static var canScan: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if Self.canScan {
                    Picker("", selection: $mode) {
                        Text("Scan").tag(Mode.scan)
                        Text("My Code").tag(Mode.myCode)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                }

                switch mode {
                case .scan:
                    QRScanner { url in
                        guard scanned == nil, let invite = SyncInvite(url: url) else { return }
                        scanned = invite
                        Task {
                            if await sync.pair(invite: invite) { dismiss() } else { scanned = nil }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 20))
                    .overlay {
                        if let scanned {
                            ProgressView("Pairing with \(scanned.name)…")
                                .padding()
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .padding(.horizontal)
                    Text("Scan the code in Matinee's Settings → Sync → Add Device on your other device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                case .myCode:
                    Spacer()
                    if let code = sync.state.pairingCode {
                        if let qr = sync.invite?.qrCode() {
                            Image(decorative: qr, scale: 3)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 220, height: 220)
                        }
                        Text("Scan with another iPhone, or enter on your Mac")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text(SyncCrypto.formatPairingCode(code))
                            .font(.largeTitle.monospacedDigit().weight(.semibold))
                            .textSelection(.enabled)
                    } else {
                        ProgressView()
                    }
                    Spacer()
                }

                if let error = sync.pairingError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                NavigationLink("Enter a code instead") {
                    EnterCodeForm(sync: sync, onPaired: { dismiss() })
                }
                .padding(.bottom)
            }
            .navigationTitle("Add Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                closing = false
                pairedAtStart = Set(sync.state.pairedDevices.map(\.id))
                if sync.state.pairingCode == nil { sync.showPairingCode() }
            }
            .onDisappear {
                closing = true
                sync.cancelPairingCode()
            }
            // A code lasts 2 minutes; while the sheet stays open, show a fresh one.
            .onChange(of: sync.state.pairingCode) { _, code in
                if code == nil, !closing { sync.showPairingCode() }
            }
            .onChange(of: sync.state.pairedDevices.map(\.id)) { _, ids in
                if !Set(ids).subtracting(pairedAtStart).isEmpty { dismiss() }   // paired from the other side
            }
        }
    }
}

/// The camera, reporting the first QR code it reads.
private struct QRScanner: UIViewControllerRepresentable {
    let onCode: (URL) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                qualityLevel: .balanced, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        context.coordinator.onCode = onCode
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onCode: (URL) -> Void
        init(onCode: @escaping (URL) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in items {
                if let text = code.payloadStringValue, let url = URL(string: text) { onCode(url) }
            }
        }
    }
}

/// Fallback: pick a nearby device (or type its address) and enter the code it shows.
private struct EnterCodeForm: View {
    let sync: SyncController
    let onPaired: () -> Void

    @State private var selectedId: String?
    @State private var address = ""
    @State private var code = ""

    private var selectedPeer: DiscoveredSyncPeer? {
        sync.state.discoveredPeers.first { $0.id == selectedId }
    }

    private var canPair: Bool {
        SyncCrypto.normalizePairingCode(code).count == 6 &&
            (!address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedPeer != nil) &&
            !sync.isPairing
    }

    var body: some View {
        Form {
            Section("Device") {
                ForEach(sync.state.discoveredPeers) { peer in
                    Button {
                        selectedId = peer.id
                        address = ""
                    } label: {
                        HStack {
                            Text(peer.name).foregroundStyle(.primary)
                            Spacer()
                            if selectedId == peer.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                    }
                }
                TextField("Or its Tailscale name or address", text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .onChange(of: address) { if !address.isEmpty { selectedId = nil } }
            }
            Section("Its code") {
                TextField("123 456", text: $code)
                    .keyboardType(.numberPad)
                    .font(.body.monospacedDigit())
            }
            if let error = sync.pairingError {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Enter Code")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Pair") {
                    Task { if await sync.pair(peer: selectedPeer, host: address, code: code) { onPaired() } }
                }
                .disabled(!canPair)
            }
        }
        .onAppear {
            if selectedId == nil {
                selectedId = sync.state.discoveredPeers.first(where: \.acceptsPairing)?.id
                    ?? sync.state.discoveredPeers.first?.id
            }
        }
    }
}
