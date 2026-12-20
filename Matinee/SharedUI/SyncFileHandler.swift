import MatineeKit
import SwiftUI

/// Keep the file handler on the window, including while iOS is still opening the database at launch.
struct SyncFileHandler: ViewModifier {
    let sync: SyncController?
    @State private var url: URL?
    @State private var inbox = SyncFileInbox()

    func body(content: Content) -> some View {
        content
            .modifier(SyncFileAlerts())
            .environment(inbox)
            .onOpenURL { incoming in
                guard incoming.isFileURL,
                      [SyncSnapshot.fileExtension, "json"].contains(incoming.pathExtension.lowercased()) else { return }
                inbox.failure = nil
                inbox.pending = nil
                url = incoming
            }
            .task(id: sync == nil ? nil : url) {
                guard let sync, let url else { return }
                do {
                    let result = try await sync.preview(url)
                    guard !Task.isCancelled else { return }
                    inbox.pending = (sync, result)
                } catch {
                    guard !Task.isCancelled else { return }
                    inbox.failure = error.localizedDescription
                }
                self.url = nil
            }
    }
}

/// Each window owns its prompt. UIKit can only present an alert from the foremost sheet.
@MainActor @Observable
private final class SyncFileInbox {
    var pending: (sync: SyncController, file: SyncImportPreview)?
    var failure: String?
    var presenters: [UUID] = []
}

struct SyncFileAlerts: ViewModifier {
    @Environment(SyncFileInbox.self) private var inbox
    @State private var id = UUID()

    func body(content: Content) -> some View {
        let visible = inbox.presenters.last == id
        content
            .onAppear {
                if !inbox.presenters.contains(id) { inbox.presenters.append(id) }
            }
            .onDisappear { inbox.presenters.removeAll { $0 == id } }
            .alert("Merge Sync File?", isPresented: Binding(
                get: { visible && inbox.pending != nil },
                set: { if !$0 && inbox.presenters.last == id { inbox.pending = nil } }
            ), presenting: inbox.pending) { sync, file in
                if !file.changes.isEmpty {
                    // Capture the confirmed file before SwiftUI dismisses the alert and clears the binding.
                    Button("Merge") {
                        Task {
                            do { try await sync.merge(file) }
                            catch { inbox.failure = error.localizedDescription }
                        }
                    }
                }
                Button(file.changes.isEmpty ? "OK" : "Cancel", role: .cancel) {}
            } message: { _, file in
                Text(file.confirmationMessage)
            }
            .alert("Couldn't Import Sync File", isPresented: Binding(
                get: { visible && inbox.failure != nil },
                set: { if !$0 && inbox.presenters.last == id { inbox.failure = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(inbox.failure ?? "")
            }
    }
}
