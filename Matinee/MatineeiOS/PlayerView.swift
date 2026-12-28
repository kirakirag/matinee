import AVFoundation
import AVKit
import MatineeKit
import SwiftUI

struct PlayerSurfaceView: UIViewRepresentable {
    let controller: PlayerController
    let detachForBackground: Bool

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = detachForBackground ? nil : controller.avPlayer
        controller.attach(playerLayer: view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        let desired: AVPlayer? = (detachForBackground && !controller.isPiPActive) ? nil : controller.avPlayer
        if uiView.playerLayer.player !== desired {
            uiView.playerLayer.player = desired
        }
        controller.attach(playerLayer: uiView.playerLayer)
    }
}

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerView: View {
    @Bindable var controller: PlayerController
    @Environment(\.scenePhase) private var scenePhase
    @State private var showControls = true
    @State private var showTracksSheet = false
    @State private var hideTask: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var scrubPosition: Double = 0
    @State private var dragOffset: CGFloat = 0
    @State private var seekFlash: SeekFlash?

    private enum SeekFlash: Equatable { case back, forward }

    private static let speeds: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PlayerSurfaceView(
                controller: controller,
                detachForBackground: scenePhase == .background && !controller.isPiPActive
            )
            .ignoresSafeArea()

            // Thumb gestures over the whole picture: double-tap the left or right half to skip 10 s back or forward,
            // tap once to show or hide the controls.
            HStack(spacing: 0) {
                tapZone(.back)
                tapZone(.forward)
            }
            .ignoresSafeArea()

            if let seekFlash {
                HStack {
                    if seekFlash == .forward { Spacer() }
                    Label("10 s", systemImage: seekFlash == .back ? "gobackward" : "goforward")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(.horizontal, 40)
                    if seekFlash == .back { Spacer() }
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if let caption = controller.currentSubtitleText {
                VStack {
                    Spacer()
                    Text(caption)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.horizontal, 24)
                        .padding(.bottom, showControls ? 112 : 28)
                }
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.2), value: showControls)
            }

            if showControls || isCenterStatusVisible {
                controlsOverlay
                    .transition(.opacity)
            }

            if let notice = controller.notice {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text(notice)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                        if controller.canUndoSkip {
                            Button("Undo") {
                                controller.undoSkip()
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.22), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.black.opacity(0.82), in: Capsule())
                    .padding(.bottom, showControls ? 116 : 36)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .offset(y: dragOffset)
        // Swipe down anywhere to close, the gesture every iOS video player uses; the picture follows the finger.
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onChanged { value in
                    guard !isScrubbing, value.translation.height > 0,
                          abs(value.translation.height) > abs(value.translation.width) else { return }
                    dragOffset = value.translation.height
                }
                .onEnded { value in
                    if dragOffset > 120 || value.predictedEndTranslation.height > 320 {
                        controller.close()
                    }
                    withAnimation(.spring(duration: 0.3)) { dragOffset = 0 }
                }
        )
        .preferredColorScheme(.dark)
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(showControls ? .automatic : .hidden)
        .onAppear { scheduleHide() }
        .onDisappear { hideTask?.cancel() }
        .onChange(of: controller.isPaused) {
            keepControls(controller.isPaused)
        }
        .onChange(of: controller.phase) {
            keepControls(controller.phase != .playing)
        }
        .onChange(of: scenePhase) { _, phase in
            controller.handleScenePhaseChanged(toBackground: phase == .background)
        }
        .sheet(isPresented: $showTracksSheet, onDismiss: { scheduleHide() }) {
            PlayerTracksSheet(controller: controller)
                .modifier(SyncFileAlerts())
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
        }
    }

    private var isCenterStatusVisible: Bool {
        switch controller.phase {
        case .resolving, .waiting, .loading, .failed: return true
        case .idle, .playing: return controller.isBuffering
        }
    }

    private var isBottomBarVisible: Bool {
        switch controller.phase {
        case .loading, .playing: return true
        case .idle, .resolving, .waiting, .failed: return false
        }
    }

    private var controlsOverlay: some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar
                Spacer()
                centerArea
                Spacer()
                if isBottomBarVisible {
                    bottomBar
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                controller.close()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close player")

            Button {
                controller.openCurrentChannel()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.item?.shownTitle ?? "")
                        .font(.headline)
                        .lineLimit(1)
                    if let channel = controller.item?.channelName, !channel.isEmpty {
                        HStack(spacing: 6) {
                            Text(channel)
                                .lineLimit(1)
                            if let info = controller.queue.info {
                                Text("\(info.position + 1) of \(info.count)")
                                    .monospacedDigit()
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(controller.item?.channelId == nil)
        }
        .foregroundStyle(.white)
    }

    private func menuRow(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            if selected { Image(systemName: "checkmark") }
        }
    }

    @ViewBuilder
    private var centerArea: some View {
        switch controller.phase {
        case .resolving:
            loadingStatus("Loading video…")
        case .waiting(let seconds):
            loadingStatus("Starting in \(seconds)s…")
        case .failed(let failure):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundStyle(.white.opacity(0.9))
                Text(failure.message)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.white)
                    .frame(maxWidth: 320)
                Button("Try Again") { controller.retry() }
                    .buttonStyle(.borderedProminent)
            }
        case .loading, .playing, .idle:
            HStack(spacing: 32) {
                if controller.queue.info != nil {
                    control("Previous video", "backward.end.fill", enabled: controller.queue.hasPrevious) { controller.playPrevious() }
                }
                control("Back 10 seconds", "gobackward.10", font: .system(size: 30, weight: .medium), size: 50) { controller.seek(by: -10) }
                if controller.phase == .loading || controller.isBuffering {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.large)
                        .frame(width: 64, height: 64)
                } else {
                    control(controller.isPaused ? "Play" : "Pause", controller.isPaused ? "play.fill" : "pause.fill",
                            font: .system(size: 42, weight: .semibold), size: 64) { controller.togglePlayPause() }
                }
                control("Forward 10 seconds", "goforward.10", font: .system(size: 30, weight: .medium), size: 50) { controller.seek(by: 10) }
                if controller.queue.info != nil {
                    control("Next video", "forward.end.fill", enabled: controller.queue.hasNext) { controller.playNext() }
                }
            }
            .foregroundStyle(.white)
        }
    }

    private func loadingStatus(_ text: String) -> some View {
        VStack(spacing: 12) {
            ProgressView().tint(.white).controlSize(.large)
            Text(text).font(.subheadline).foregroundStyle(.white.opacity(0.85))
        }
    }

    /// A button in the middle of the picture; using it keeps the controls up a while longer.
    private func control(_ label: String, _ icon: String, font: Font = .title2, size: CGFloat = 44, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleHide()
        } label: {
            Image(systemName: icon).font(font).frame(width: size, height: size).opacity(enabled ? 1 : 0.35)
        }
        .disabled(!enabled)
        .accessibilityLabel(label)
    }

    private func barButton(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            let duration = max(controller.duration ?? 0, 0)
            let shownTime = isScrubbing ? scrubPosition : controller.position
            Slider(
                value: Binding(
                    get: { min(shownTime, max(duration, 1)) },
                    set: { value in
                        scrubPosition = value
                        if !isScrubbing { isScrubbing = true }
                    }
                ),
                in: 0...max(duration, 1)
            ) { editing in
                isScrubbing = editing
                if editing {
                    hideTask?.cancel()
                } else {
                    controller.seek(to: scrubPosition)
                    scheduleHide()
                }
            }
            .tint(.white)
            .disabled(duration <= 0)

            HStack(spacing: 4) {
                Text("\(Formatters.duration(shownTime)) / \(duration > 0 ? Formatters.duration(duration) : "--:--")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))

                Spacer()

                Menu {
                    ForEach(Self.speeds, id: \.self) { rate in
                        Button {
                            controller.setSpeed(rate)
                        } label: {
                            menuRow(rate == 1.0 ? "Normal" : String(format: "%g×", rate), selected: controller.speed == rate)
                        }
                    }
                } label: {
                    Text(controller.speed == 1.0 ? "1×" : String(format: "%g×", controller.speed))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Playback speed")

                barButton("Quality, subtitles, and audio", "slider.horizontal.3") {
                    hideTask?.cancel()
                    showTracksSheet = true
                }
                if controller.isPiPSupported && controller.isPiPPossible {
                    barButton("Picture in Picture", controller.isPiPActive ? "pip.exit" : "pip.enter") { controller.togglePiP() }
                }
                AirPlayButton()
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(.white)
        }
    }

    private func tapZone(_ side: SeekFlash) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                controller.seek(by: side == .back ? -10 : 10)
                withAnimation(.easeOut(duration: 0.15)) { seekFlash = side }
                Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    withAnimation(.easeIn(duration: 0.2)) { if seekFlash == side { seekFlash = nil } }
                }
            }
            .onTapGesture { toggleControls() }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) {
            showControls.toggle()
        }
        if showControls {
            scheduleHide()
        } else {
            hideTask?.cancel()
        }
    }

    private func keepControls(_ keep: Bool) {
        guard keep else { return scheduleHide() }
        showControls = true
        hideTask?.cancel()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        guard controller.phase == .playing, !controller.isPaused, !isScrubbing, !showTracksSheet else { return }
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                showControls = false
            }
        }
    }
}

private struct PlayerTracksSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var controller: PlayerController

    private static let downloadQualities: [(label: String, height: Int?)] = [
        ("Best", nil),
        ("1080p", 1080),
        ("720p", 720),
        ("480p", 480),
    ]

    var body: some View {
        NavigationStack {
            List {
                if !controller.isPlayingOffline && !controller.qualities.isEmpty {
                    Section("Quality") {
                        selectionRow("Best", selected: controller.selectedMaxHeight == nil) {
                            controller.setQuality(maxHeight: nil)
                        }
                        ForEach(controller.qualities, id: \.self) { h in
                            selectionRow("\(h)p", selected: controller.selectedMaxHeight == h) {
                                controller.setQuality(maxHeight: h)
                            }
                        }
                    }
                }

                if controller.audioOptions.count > 1 {
                    Section("Audio") {
                        ForEach(controller.audioOptions, id: \.self) { option in
                            selectionRow(option.displayName, selected: controller.selectedAudioOption == option) {
                                controller.setAudioOption(option)
                            }
                        }
                    }
                }

                if !controller.nativeSubtitleOptions.isEmpty || !controller.json3SubtitleTracks.isEmpty {
                    Section("Subtitles") {
                        selectionRow("Off", selected: controller.selectedSubtitle == .off) {
                            controller.setSubtitle(.off)
                        }
                        ForEach(controller.nativeSubtitleOptions, id: \.self) { option in
                            selectionRow(option.displayName, selected: controller.selectedSubtitle == .native(option)) {
                                controller.setSubtitle(.native(option))
                            }
                        }
                        ForEach(controller.json3SubtitleTracks, id: \.self) { track in
                            selectionRow(track.title, selected: controller.selectedSubtitle == .json3(track)) {
                                controller.setSubtitle(.json3(track))
                            }
                        }
                    }
                }

                if controller.item != nil && !controller.isPlayingOffline {
                    Section("Offline") {
                        switch controller.currentDownloadState {
                        case .done:
                            Label("Saved for offline", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.secondary)
                        case .downloading, .queued:
                            Label("Saving for offline…", systemImage: "arrow.down.circle")
                                .foregroundStyle(.secondary)
                        case .failed, .none:
                            ForEach(Self.downloadQualities, id: \.label) { q in
                                Button {
                                    controller.downloadCurrent(maxHeight: q.height)
                                    dismiss()
                                } label: {
                                    Label("Download (\(q.label))", systemImage: "arrow.down.circle")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Playback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func selectionRow(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            dismiss()
        } label: {
            HStack {
                Text(title)
                    .foregroundStyle(.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
    }
}

private struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemRed
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
