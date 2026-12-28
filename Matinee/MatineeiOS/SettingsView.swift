import MatineeKit
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @AppStorage("dearrowTitles") private var dearrowTitles = true
    @AppStorage("dearrowThumbnails") private var dearrowThumbnails = true
    @AppStorage("defaultQuality") private var defaultQuality = 0
    @AppStorage("downloadLimitGB") private var downloadLimitGB = 0
    @AppStorage("localModels") private var localModelsEnabled = false
    @AppStorage("localModelsCellular") private var localModelsCellular = false

    let onSettingsChanged: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Playback") {
                    Picker("Default quality", selection: $defaultQuality) {
                        ForEach(SettingsFile.qualities, id: \.self) { Text($0 == 0 ? "Best" : "\($0)p").tag($0) }
                    }
                }

                Section("Downloads") {
                    Picker("Storage limit", selection: $downloadLimitGB) {
                        ForEach(DownloadCache.limits, id: \.self) { limit in
                            Text(limit == 0 ? "No limit" : "\(limit) GB").tag(limit)
                        }
                    }
                    StorageBar(used: app.downloads.totalBytes,
                               limit: DownloadCache.byteLimit(downloadLimitGB))
                }

                Section {
                    Toggle("Local AI ranking", isOn: $localModelsEnabled)
                    if localModelsEnabled {
                        Toggle("Use cellular data", isOn: $localModelsCellular)
                        localModelsRow
                    }
                } header: {
                    Text("For You")
                } footer: {
                    if let note = localModelsFooter {
                        Text(note)
                    }
                }

                SyncSettingsSection()

                Section("DeArrow") {
                    Toggle("Community titles", isOn: $dearrowTitles)
                    Toggle("Community thumbnails", isOn: $dearrowThumbnails)
                }

                Section("SponsorBlock") {
                    ForEach(SponsorBlock.categories, id: \.id) { category in
                        SkipToggle(id: category.id, title: category.title, defaultOn: category.defaultOn)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onChange(of: dearrowTitles) { onSettingsChanged() }
            .onChange(of: dearrowThumbnails) { onSettingsChanged() }
            .onChange(of: localModelsEnabled) {
                app.forYou.localModelsChanged()
                if localModelsEnabled { app.localModels.downloadIfWanted() } else { app.localModels.cancel() }
            }
            .onChange(of: localModelsCellular) { app.localModels.networkRuleChanged() }
        }
    }

    @ViewBuilder
    private var localModelsRow: some View {
        switch app.localModels.state {
        case .absent:
            Text("Downloads 2.9 GB")
                .foregroundStyle(.secondary)
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: fraction)
                Text(app.localModels.waitingForWiFi ? "Waiting for Wi-Fi" : "\(Int((fraction * 100).rounded()))% of 2.9 GB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .ready:
            HStack {
                Text("Models ready")
                Spacer()
                Text(DownloadFormat.bytes(app.localModels.bytesOnDisk))
                    .foregroundStyle(.secondary)
            }
            Button("Delete models", role: .destructive) {
                localModelsEnabled = false   // otherwise they'd download again
                app.localModels.delete()
                app.forYou.localModelsChanged()
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Try Again") {
                    app.localModels.download()
                }
            }
        }
    }

    private var localModelsFooter: String? {
        if let reason = app.localModels.lastSkipReason {
            return reason
        }
        if LocalModels.isSimulator {
            return "MLX doesn't run in the iOS Simulator; use a physical device to run local models."
        }
        if localModelsEnabled {
            return "Reorders For You on this iPhone from what you watch. Waits while a video plays, the phone is warm, or Low Power Mode is on."
        }
        return nil
    }
}

/// How much of the downloads limit is used, or, with no limit, how the downloads compare with the space left.
private struct StorageBar: View {
    let used: Int64
    let limit: Int64?

    private var free: Int64 {
        let values = try? URL.homeDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    var body: some View {
        let capacity = limit ?? (used + free)
        let fraction = capacity > 0 ? min(Double(used) / Double(capacity), 1) : 0
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: fraction)
                .tint(fraction > 0.9 ? .orange : .accentColor)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var caption: String {
        let usedText = DownloadFormat.bytes(used)
        if let limit { return "\(usedText) of \(DownloadFormat.bytes(limit))" }
        return "\(usedText) used · \(DownloadFormat.bytes(free)) free on this \(UIDevice.current.localizedModel)"
    }
}
