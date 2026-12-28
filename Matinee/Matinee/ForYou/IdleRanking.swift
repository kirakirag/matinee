import CoreGraphics
import Foundation
import OSLog

/// Keeps For You ranked while the Mac isn't in use: once there's been no input on it for 10 minutes and no video is
/// playing, a changed profile (a watch, an import, a dismissal) is ranked again in the background, so opening For You
/// finds it ready. Never while you're using the Mac. Checked every minute while Matinee runs (it keeps running with its
/// window closed). Also acts on "Local AI ranking" changing in Settings while For You isn't on screen.
@MainActor final class IdleRanking {
    private let model: ForYouModel
    private var awayTimer: Timer?
    /// While a background ranking runs: stops it as soon as the Mac is used again.
    private var returnWatch: Timer?
    private var localEnabled = LocalModels.isEnabled
    private var defaultsObserver: NSObjectProtocol?

    /// No keyboard, mouse or trackpad input on the Mac, in any app, for this long counts as away.
    private static let idleSeconds: Double = 600
    private static var idle: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    init(_ model: ForYouModel, inBackground: Bool) {
        self.model = model
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, LocalModels.isEnabled != self.localEnabled else { return }
                self.localEnabled = LocalModels.isEnabled
                self.model.localModelsChanged()
            }
        }
        guard inBackground else { return }
        awayTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.rankIfAway() }
        }
        awayTimer?.tolerance = 20
    }

    private func rankIfAway() {
        let idle = Self.idle
        guard ForYouModel.isEnabled, idle >= Self.idleSeconds, !(model.isPlaying?() ?? false), !model.session.isRunning else { return }
        Logger(subsystem: "local.kirakirag.matinee", category: "ForYou")
            .info("background: Mac idle \(Int(idle), privacy: .public) s, checking the profile")
        model.load()   // a no-op when nothing changed since the last ranking
        returnWatch?.invalidate()
        returnWatch = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopIfBack() }
        }
    }

    /// Back at the Mac during a background ranking: stop now and finish in the next idle period.
    private func stopIfBack() {
        if model.session.isRunning || model.isRefining {
            guard Self.idle < 5 else { return }
            model.session.cancel()
            model.stopRefining()
        }
        returnWatch?.invalidate()
        returnWatch = nil
    }
}
