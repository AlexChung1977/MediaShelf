import AVFoundation
import SwiftUI
import MediaShelfCore

private struct PlaybackSegment {
    var url: URL
    var start: Double
    var duration: Double
    var item: AVPlayerItem
}

/// One player for the open video, so entering fullscreen does not start it over.
@MainActor
final class PlaybackController {
    let player = AVQueuePlayer()
    private var assetID: UUID?
    private var generation = 0
    private var preparedID: UUID?
    private var preparedItem: AVPlayerItem?
    private var currentURL: URL?
    private var segments: [PlaybackSegment] = []
    var expectsMoreSegments = false
    private var seekInFlight = false
    private var pendingSeek: (seconds: Double, exact: Bool)?

    func prepareNext(url: URL, assetID: UUID) {
        guard preparedID != assetID else { return }
        preparedID = assetID
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 1
        preparedItem = item
    }

    @discardableResult
    func open(url: URL, assetID: UUID, startPlaying: Bool = true) -> Int {
        generation += 1
        let token = generation
        if self.assetID == assetID, self.currentURL == url, player.currentItem != nil {
            if startPlaying { player.play() } else { player.pause() }
            return token
        }
        self.assetID = assetID
        currentURL = url
        segments = []
        expectsMoreSegments = false
        seekInFlight = false
        pendingSeek = nil
        let item: AVPlayerItem
        if preparedID == assetID, let preparedItem {
            item = preparedItem
        } else {
            item = AVPlayerItem(url: url)
        }
        preparedID = nil
        preparedItem = nil
        player.removeAllItems()
        player.insert(item, after: nil)
        if startPlaying {
            player.play()
        } else {
            player.pause()
        }
        return token
    }

    func applyVolume(_ volume: Float, muted: Bool) {
        player.isMuted = muted
        player.volume = muted ? 0 : max(0, min(1, volume))
    }

    func beginSegments(assetID: UUID) {
        guard self.assetID == assetID, segments.isEmpty, let currentURL, let item = player.currentItem else { return }
        expectsMoreSegments = true
        segments = [PlaybackSegment(url: currentURL, start: 0, duration: 0, item: item)]
    }

    func setFirstSegmentDuration(_ duration: Double) {
        guard segments.isEmpty == false, duration.isFinite, duration > 0 else { return }
        segments[0].duration = duration
    }

    func appendSegment(url: URL, start: Double, duration: Double, assetID: UUID) {
        guard self.assetID == assetID, duration.isFinite, duration > 0 else { return }
        guard segments.contains(where: { $0.url == url }) == false else { return }
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 1
        let ended = player.currentItem.map { current in
            let length = current.duration.seconds
            return length.isFinite && length > 0 && current.currentTime().seconds >= length - 0.2
        } ?? false
        segments.append(PlaybackSegment(url: url, start: start, duration: duration, item: item))
        player.insert(item, after: nil)
        if player.currentItem == nil || ended {
            if ended { player.advanceToNextItem() }
            player.play()
        }
    }

    func finishSegments() {
        expectsMoreSegments = false
    }

    func globalSeconds() -> Double {
        guard let item = player.currentItem, let segment = segments.first(where: { $0.item === item }) else {
            // An invalid CMTime (e.g. right after the file was moved) reports NaN seconds.
            let seconds = player.currentTime().seconds
            return seconds.isFinite ? seconds : 0
        }
        let local = item.currentTime().seconds
        return segment.start + (local.isFinite ? local : 0)
    }

    func shouldIgnoreEnd(of item: AVPlayerItem) -> Bool {
        guard segments.isEmpty == false else { return false }
        guard let index = segments.firstIndex(where: { $0.item === item }) else { return expectsMoreSegments }
        return index < segments.count - 1 || expectsMoreSegments
    }

    /// Coalesces overlapping seeks so dragging the timeline on a 4K NAS video never piles up
    /// dozens of in-flight GOP decodes. Scrubbing jumps to keyframes; final/step seeks use ±0.25s.
    func seek(to seconds: Double, exact: Bool) {
        let target = max(0, seconds)
        if seekInFlight {
            pendingSeek = (target, exact)
            return
        }
        startSeek(to: target, exact: exact)
    }

    private func startSeek(to seconds: Double, exact: Bool) {
        seekInFlight = true
        pendingSeek = nil
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        let tolerance = exact
            ? CMTime(seconds: 0.25, preferredTimescale: 600)
            : CMTime.positiveInfinity
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.seekInFlight = false
                if let next = self.pendingSeek {
                    self.startSeek(to: next.seconds, exact: next.exact)
                }
            }
        }
    }

    func seekGlobal(to seconds: Double, exact: Bool = true) {
        let ready = segments.filter { $0.duration > 0 }
        guard let last = ready.last else {
            seek(to: seconds, exact: exact)
            return
        }
        let end = last.start + last.duration
        let target = min(max(0, seconds), max(0, end - 0.05))
        guard let index = segments.firstIndex(where: { $0.duration > 0 && target >= $0.start && target < $0.start + $0.duration }) else { return }
        let wasPlaying = player.rate > 0
        player.pause()
        player.removeAllItems()
        for offset in index..<segments.count where segments[offset].duration > 0 {
            let item = AVPlayerItem(url: segments[offset].url)
            item.preferredForwardBufferDuration = 1
            segments[offset].item = item
            player.insert(item, after: nil)
        }
        let local = max(0, target - segments[index].start)
        let tolerance = exact
            ? CMTime(seconds: 0.25, preferredTimescale: 600)
            : CMTime.positiveInfinity
        player.seek(to: CMTime(seconds: local, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance)
        if wasPlaying { player.play() }
    }

    func pauseIfOwner(_ token: Int) {
        guard token == generation else { return }
        player.pause()
    }

    func stop() {
        generation += 1
        assetID = nil
        currentURL = nil
        segments = []
        expectsMoreSegments = false
        seekInFlight = false
        pendingSeek = nil
        preparedID = nil
        preparedItem = nil
        player.pause()
        player.removeAllItems()
        player.replaceCurrentItem(with: nil)
    }
}

struct VideoCanvas: View {
    let url: URL
    var totalSeconds: Double?
    var segmentDirectory: URL?
    let asset: MediaAsset
    @Binding var headroom: CGFloat
    @Binding var chromeVisible: Bool
    var autoplay = false
    /// When false, the player loads paused until the user presses play.
    var startPlaying = true
    var onPage: (Int) -> Void
    var onDismiss: () -> Void
    var onSignal: (PhotoGestureState.Signal) -> Void
    var onRevealChrome: () -> Void = {}

    @State private var playbackToken = 0
    @State private var gesture = PhotoGestureState()
    @State private var currentSeconds = 0.0
    @State private var durationSeconds = 0.0
    @State private var rateBeforeHold: Float = 1
    @State private var playTick = 0
    @State private var singleTap: Task<Void, Never>?
    @State private var lastTwoFingerTap = Date.distantPast
    @State private var lastChromeToggle = Date.distantPast
    @State private var isScrubbing = false
    @State private var filmstrip: [CGImage] = []
    @State private var playing = false
    @State private var buffering = false
    @State private var rotation: Angle = .zero
    @State private var liveRotation: Angle = .zero
    @State private var videoSize: CGSize = .zero
    @AppStorage("playerVolume") private var playerVolume = 1.0
    @AppStorage("playerMuted") private var playerMuted = false
    @EnvironmentObject private var model: AppModel

    private var player: AVPlayer { model.playback.player }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                PlayerLayerView(
                    player: player,
                    wantsHDR: asset.hdrKind?.usesExtendedRange == true,
                    headroom: $headroom
                )
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(gesture.scale * rotationFit(in: geo.size))
                    .rotationEffect(rotation + liveRotation)
                    .offset(gesture.offset)
                    .allowsHitTesting(false)
                Color.clear
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .gesture(magnify(in: geo.size))
                    .simultaneousGesture(rotate())
                    .simultaneousGesture(drag(in: geo.size))
                    .simultaneousGesture(tap(count: 1))
                    .simultaneousGesture(tap(count: 2))
                    .modifier(TwoFingerTap {
                        lastTwoFingerTap = Date()
                        singleTap?.cancel()
                        togglePlayback()
                        playTick += 1
                    })
                    .modifier(HoldForDoubleSpeed { pressing in
                        if pressing {
                            rateBeforeHold = player.rate
                            player.playImmediately(atRate: 2)
                            onSignal(.zoom)
                        } else if rateBeforeHold > 0.05 {
                            player.playImmediately(atRate: rateBeforeHold)
                        } else {
                            player.pause()
                        }
                    })
                if buffering {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("緩衝中…")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(.black.opacity(0.65)))
                    .allowsHitTesting(false)
                    .zIndex(2)
                }
                if chromeVisible {
                    controlPanel(playTick: $playTick)
                        .padding(.horizontal, 24)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                        .zIndex(1)
                    VStack {
                        Spacer(minLength: 0)
                        timelineBar
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    .zIndex(1)
                }
            }
            .animation(.easeOut(duration: 0.18), value: chromeVisible)
            .onChange(of: geo.size) { _, size in
                gesture.containerResized(to: size)
            }
            .background {
                Button(playing ? "暫停" : "播放") {
                    togglePlayback()
                }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onAppear {
            applyStoredVolume()
            playbackToken = model.playback.open(url: url, assetID: asset.id, startPlaying: startPlaying)
        }
        .onChange(of: asset.id) { _, _ in
            gesture.resetForNewItem()
            rotation = .zero
            liveRotation = .zero
            videoSize = .zero
        }
        .onChange(of: url) { _, newURL in
            applyStoredVolume()
            playbackToken = model.playback.open(url: newURL, assetID: asset.id, startPlaying: startPlaying)
        }
        .onChange(of: playerVolume) { _, _ in applyStoredVolume() }
        .onChange(of: playerMuted) { _, _ in applyStoredVolume() }
        #if os(macOS)
        .onChange(of: videoSize) { _, size in
            // Only the standalone player window resizes; an inline viewer leaves its window alone.
            if size != .zero { PlayerWindowBridge.fitToVideo(size) }
        }
        #endif
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemPlaybackStalled)) { note in
            guard let item = note.object as? AVPlayerItem, item === player.currentItem else { return }
            HangRecorder.shared.note("player stalled \(asset.displayName)")
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { note in
            guard let item = note.object as? AVPlayerItem, item === player.currentItem else { return }
            let detail = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "unknown"
            HangRecorder.shared.note("player failed \(asset.displayName): \(detail)")
        }
        #endif
        .onDisappear { model.playback.pauseIfOwner(playbackToken) }
        .task(id: url) {
            filmstrip = []
            guard segmentDirectory == nil else { return }
            // Avoid concurrent SMB reads from AVAssetImageGenerator while AVPlayer streams from NAS.
            guard Self.isLocalVolume(url) else { return }
            // Startup reads compete with the poster frames on a slow NAS link.
            try? await Task.sleep(for: .seconds(4))
            guard Task.isCancelled == false else { return }
            let frames = await VideoFilmstrip.make(url: url)
            guard Task.isCancelled == false else { return }
            filmstrip = frames
        }
        .task(id: segmentDirectory) {
            await followSegments()
        }
        .task(id: "\(asset.id)-\(autoplay)") {
            let center = NotificationCenter.default
            let name = Notification.Name.AVPlayerItemDidPlayToEndTime
            for await note in center.notifications(named: name) {
                guard autoplay else { continue }
                guard let item = note.object as? AVPlayerItem else { continue }
                if model.playback.shouldIgnoreEnd(of: item) { continue }
                guard item == player.currentItem else { continue }
                advanceIfPossible()
            }
        }
        .task {
            while Task.isCancelled == false {
                try? await Task.sleep(for: .milliseconds(250))
                if let totalSeconds, totalSeconds.isFinite, totalSeconds > 0 {
                    let global = model.playback.globalSeconds()
                    if isScrubbing == false, global.isFinite { currentSeconds = global }
                    durationSeconds = totalSeconds
                } else {
                    let item = player.currentItem
                    let seconds = item?.currentTime().seconds ?? 0
                    if isScrubbing == false, seconds.isFinite { currentSeconds = seconds }
                    let duration = item?.duration.seconds ?? asset.durationSeconds ?? 0
                    if duration.isFinite, duration > 0 { durationSeconds = duration }
                }
                playing = player.timeControlStatus != .paused
                buffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                let size = player.currentItem?.presentationSize ?? .zero
                if size.width > 0, size.height > 0, size != videoSize { videoSize = size }
            }
        }
    }

    private func controlPanel(playTick: Binding<Int>) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 18) {
                panelButton("上一部影片", systemImage: "backward.end.fill", size: 20, enabled: hasNeighbor(-1)) {
                    goToNeighbor(-1)
                }
                panelButton("倒退 10 秒", systemImage: "gobackward.10", size: 22) {
                    seek(by: -10)
                    onSignal(.zoom)
                    onRevealChrome()
                }
                panelButton(playing ? "暫停" : "播放", systemImage: playing ? "pause.fill" : "play.fill", size: 34) {
                    togglePlayback()
                    playTick.wrappedValue += 1
                }
                .modifier(PressFeedback(tick: playTick.wrappedValue))
                panelButton("快轉 10 秒", systemImage: "goforward.10", size: 22) {
                    seek(by: 10)
                    onSignal(.zoom)
                    onRevealChrome()
                }
                panelButton("下一部影片", systemImage: "forward.end.fill", size: 20, enabled: hasNeighbor(1)) {
                    goToNeighbor(1)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(.black.opacity(0.55))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(.white.opacity(0.06), lineWidth: 1)
        }
        .environment(\.colorScheme, .dark)
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private var timelineBar: some View {
        VStack(spacing: 10) {
            if filmstrip.isEmpty == false {
                filmstripBar
            }
            TouchSlider(
                value: Binding(
                    get: { currentSeconds },
                    set: { seek(to: $0, exact: isScrubbing == false) }
                ),
                range: 0...max(durationSeconds, 0.1),
                tint: .white,
                label: "時間軸",
                valueText: timeLabel,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if editing == false {
                        seek(to: currentSeconds, exact: true)
                    }
                    onRevealChrome()
                }
            )
            HStack(spacing: 12) {
                Text(timeLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                volumeControls
                Spacer(minLength: 0)
                if rotation.degrees.truncatingRemainder(dividingBy: 360) != 0 {
                    chromeButton("轉正", systemImage: "rotate.left") {
                        withAnimation(.spring(duration: 0.3)) { rotation = .zero }
                        onRevealChrome()
                    }
                }
                fullScreenButton
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(
                colors: [.black.opacity(0), .black.opacity(0.55), .black.opacity(0.75)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .environment(\.colorScheme, .dark)
        .contentShape(Rectangle())
    }

    private func panelButton(
        _ title: String,
        systemImage: String,
        size: CGFloat,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .shadow(color: .black.opacity(0.45), radius: 3)
                .frame(width: size + 30, height: size + 30)
                .background(Circle().fill(.white.opacity(size > 30 ? 0.08 : 0.03)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(enabled == false)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(title)
    }

    private func hasNeighbor(_ delta: Int) -> Bool {
        let items = model.visibleAssets
        guard let index = items.firstIndex(where: { $0.id == asset.id }) else { return false }
        return items.indices.contains(index + delta)
    }

    private func goToNeighbor(_ delta: Int) {
        guard hasNeighbor(delta) else {
            onSignal(.boundary)
            return
        }
        player.pause()
        gesture.resetForNewItem()
        onSignal(.page(delta))
        onPage(delta)
    }

    /// Quarter turns swap width and height, so the picture shrinks to stay on screen.
    private func rotationFit(in container: CGSize) -> CGFloat {
        let quarter = Int((rotation.degrees / 90).rounded())
        guard quarter % 2 != 0, videoSize.width > 0, videoSize.height > 0,
              container.width > 0, container.height > 0 else { return 1 }
        let fit = min(container.width / videoSize.width, container.height / videoSize.height)
        let shown = CGSize(width: videoSize.width * fit, height: videoSize.height * fit)
        return min(container.width / shown.height, container.height / shown.width)
    }

    private var filmstripBar: some View {
        let count = filmstrip.count
        let active = filmstripIndex(count: count)
        return HStack(spacing: 3) {
            ForEach(Array(filmstrip.enumerated()), id: \.offset) { index, image in
                Button {
                    seekToFilmFrame(index, count: count)
                } label: {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .clipped()
                        .overlay {
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(index == active ? Color.white : Color.clear, lineWidth: 2)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("預覽 \(index + 1)")
            }
        }
        .frame(height: 40)
    }

    private func filmstripIndex(count: Int) -> Int {
        guard count > 0, durationSeconds.isFinite, durationSeconds > 0, currentSeconds.isFinite else { return 0 }
        let fraction = min(max(currentSeconds / durationSeconds, 0), 0.999)
        guard fraction.isFinite else { return 0 }
        return min(count - 1, Int(fraction * Double(count)))
    }

    private func seekToFilmFrame(_ index: Int, count: Int) {
        guard count > 0, durationSeconds.isFinite, durationSeconds > 0 else { return }
        let seconds = durationSeconds * (Double(index) + 0.5) / Double(count)
        seek(to: min(seconds, max(0, durationSeconds - 0.05)))
        onRevealChrome()
    }

    private var volumeControls: some View {
        HStack(spacing: 8) {
            Button {
                playerMuted.toggle()
                onRevealChrome()
            } label: {
                Image(systemName: volumeSymbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playerMuted || playerVolume <= 0.001 ? "取消靜音" : "靜音")

            TouchSlider(
                value: Binding(
                    get: { playerVolume },
                    set: { next in
                        playerVolume = min(max(next, 0), 1)
                        if playerVolume > 0.001 { playerMuted = false }
                        onRevealChrome()
                    }
                ),
                range: 0...1,
                tint: .white,
                label: "音量",
                valueText: "\(Int((playerMuted ? 0 : playerVolume) * 100))%"
            )
            .frame(width: 120)
        }
    }

    private var volumeSymbol: String {
        if playerMuted || playerVolume <= 0.001 { return "speaker.slash.fill" }
        if playerVolume < 0.34 { return "speaker.wave.1.fill" }
        if playerVolume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func applyStoredVolume() {
        model.playback.applyVolume(Float(playerVolume), muted: playerMuted)
    }

    private func togglePlayback() {
        if player.timeControlStatus == .paused {
            player.play()
        } else {
            player.pause()
        }
        onRevealChrome()
    }

    private func advanceIfPossible() {
        let items = model.visibleAssets
        guard let index = items.firstIndex(where: { $0.id == asset.id }),
              items.indices.contains(index + 1) else { return }
        onPage(1)
    }

    private var fullScreenButton: some View {
        chromeButton(
            model.playerWindowFullScreen ? "結束全螢幕" : "全螢幕",
            systemImage: model.playerWindowFullScreen
                ? "arrow.down.right.and.arrow.up.left"
                : "arrow.up.left.and.arrow.down.right"
        ) {
            model.togglePlayerFullScreen()
        }
        .keyboardShortcut("f", modifiers: [.command, .shift])
    }

    private var timeLabel: String {
        "\(format(currentSeconds)) / \(format(durationSeconds))"
    }

    private func seek(by seconds: Double) {
        let target = max(0, currentSeconds + seconds)
        seek(to: target, exact: true)
    }

    private func seek(to seconds: Double, exact: Bool = true) {
        if segmentDirectory != nil {
            model.playback.seekGlobal(to: seconds, exact: exact)
        } else {
            model.playback.seek(to: seconds, exact: exact)
        }
        currentSeconds = seconds
    }

    private func followSegments() async {
        guard let directory = segmentDirectory else { return }
        model.playback.beginSegments(assetID: asset.id)
        var cursor = 0.0
        var queued: Set<String> = [url.lastPathComponent]
        var measuredFirst = false
        while Task.isCancelled == false {
            model.playback.beginSegments(assetID: asset.id)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let segs = names.filter { $0.hasPrefix("seg-") && $0.hasSuffix(".mp4") }.sorted()
            let done = names.contains("done")
            if measuredFirst == false, segs.isEmpty == false, done || segs.count > 1 {
                let duration = await mediaDuration(directory.appendingPathComponent(segs[0]))
                if duration > 0, model.playback.expectsMoreSegments {
                    model.playback.setFirstSegmentDuration(duration)
                    cursor = duration
                    measuredFirst = true
                }
            }
            if measuredFirst {
                for (index, name) in segs.enumerated() where index > 0 && queued.contains(name) == false {
                    let last = index == segs.count - 1
                    if last && done == false { continue }
                    let file = directory.appendingPathComponent(name)
                    let duration = await mediaDuration(file)
                    guard duration > 0 else { continue }
                    model.playback.appendSegment(url: file, start: cursor, duration: duration, assetID: asset.id)
                    cursor += duration
                    queued.insert(name)
                }
            }
            if done {
                model.playback.finishSegments()
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private func mediaDuration(_ url: URL) async -> Double {
        let asset = AVURLAsset(url: url)
        let seconds = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) } ?? 0
        return seconds.isFinite ? seconds : 0
    }

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func magnify(in container: CGSize) -> some Gesture {
        makeMagnify().onChanged { value in
            if let signal = gesture.pinchChanged(
                magnification: value.magnification,
                anchor: value.startLocation,
                in: container
            ) {
                onSignal(signal)
            }
        }
        .onEnded { _ in
            withAnimation(.spring(duration: 0.25)) {
                gesture.pinchEnded()
                gesture.clampOffset(container: container)
            }
        }
    }

    private func rotate() -> some Gesture {
        makeRotate().onChanged { value in
            liveRotation = value.rotation
        }
        .onEnded { value in
            withAnimation(.spring(duration: 0.3)) {
                if abs(value.rotation.degrees) >= 25 {
                    let total = rotation.degrees + value.rotation.degrees
                    rotation = .degrees((total / 90).rounded() * 90)
                }
                liveRotation = .zero
            }
            onSignal(.zoom)
        }
    }

    private func drag(in container: CGSize) -> some Gesture {
        makeDrag().onChanged { value in
            gesture.dragChanged(translation: value.translation)
        }
        .onEnded { value in
            if let signal = gesture.dragEnded(translation: value.translation, velocity: value.velocity) {
                onSignal(signal)
                switch signal {
                case .page(let delta):
                    player.pause()
                    gesture.resetForNewItem()
                    onPage(delta)
                case .dismiss:
                    player.pause()
                    onDismiss()
                default:
                    break
                }
            } else {
                withAnimation(.spring(duration: 0.25)) {
                    gesture.clampOffset(container: container)
                }
            }
        }
    }

    private func tap(count: Int) -> some Gesture {
        makeTap(count: count).onEnded { _ in
            if count == 2 {
                singleTap?.cancel()
                togglePlayback()
                playTick += 1
            } else {
                singleTap?.cancel()
                singleTap = Task {
                    try? await Task.sleep(for: .milliseconds(260))
                    guard Task.isCancelled == false else { return }
                    guard Date().timeIntervalSince(lastTwoFingerTap) > 0.5 else { return }
                    guard Date().timeIntervalSince(lastChromeToggle) > 0.6 else { return }
                    lastChromeToggle = Date()
                    if chromeVisible {
                        chromeVisible = false
                    } else {
                        onRevealChrome()
                    }
                }
            }
        }
    }

    private func makeRotate() -> RotateGesture {
        if #available(macOS 27, iOS 27, *) {
            return RotateGesture(inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return RotateGesture()
    }

    private func makeMagnify() -> MagnifyGesture {
        if #available(macOS 27, iOS 27, *) {
            return MagnifyGesture(inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return MagnifyGesture()
    }

    private func makeDrag() -> DragGesture {
        if #available(macOS 27, iOS 27, *) {
            return DragGesture(minimumDistance: 8, coordinateSpace: .local, inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return DragGesture(minimumDistance: 8, coordinateSpace: .local)
    }

    private func makeTap(count: Int) -> SpatialTapGesture {
        if #available(macOS 27, iOS 27, *) {
            return SpatialTapGesture(count: count, coordinateSpace: .local, inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil])
        }
        return SpatialTapGesture(count: count, coordinateSpace: .local)
    }

    private static func isLocalVolume(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey])
        return values?.volumeIsLocal == true
    }
}

private enum VideoFilmstrip {
    /// Always this many frames, spread evenly across the video.
    static let filmstripFrameCount = 20

    static func make(url: URL) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        guard duration.isFinite, duration > 0.3 else { return [] }
        let count = filmstripFrameCount
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 90)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.45, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.45, preferredTimescale: 600)
        let times = (0..<count).map { index in
            let seconds = duration * (Double(index) + 0.5) / Double(count)
            return CMTime(seconds: min(seconds, max(0.05, duration - 0.05)), preferredTimescale: 600)
        }
        // Frames arrive in completion order, so keep them by their requested time.
        var byTime: [(time: CMTime, image: CGImage)] = []
        for await result in generator.images(for: times) {
            if case .success(let requested, let image, _) = result {
                byTime.append((requested, image))
            }
        }
        return times.compactMap { time in
            byTime.first { CMTimeCompare($0.time, time) == 0 }?.image
        }
    }
}

struct PressFeedback: ViewModifier {
    var tick: Int

    func body(content: Content) -> some View {
        if #available(iOS 26, macOS 26, *) {
            content.sensoryFeedback(.press(.button), trigger: tick)
        } else {
            content.sensoryFeedback(.impact(weight: .light), trigger: tick)
        }
    }
}

@ViewBuilder
func chromeButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
    let label = Image(systemName: systemImage)
        .foregroundStyle(.white)
        .frame(minWidth: 36, minHeight: 36)
        .background(Circle().fill(.black.opacity(0.45)))
        .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 1))
        .contentShape(Circle())
    // Avoid .glass / live backdrop blur over AVPlayerLayer, which can stall WindowServer in fullscreen.
    Button(action: action) { label }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
}

/// Speeds up only after the hold completes, so a quick tap never touches the rate.
private struct HoldForDoubleSpeed: ViewModifier {
    var pressingChanged: (Bool) -> Void
    @State private var engaged = false

    init(_ pressingChanged: @escaping (Bool) -> Void) {
        self.pressingChanged = pressingChanged
    }

    func body(content: Content) -> some View {
        if #available(macOS 27, iOS 27, *) {
            content.onLongPressGesture(
                minimumDuration: 0.35,
                maximumDistance: 10,
                inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil],
                perform: engage,
                onPressingChanged: released
            )
        } else {
            content.onLongPressGesture(
                minimumDuration: 0.35,
                maximumDistance: 10,
                perform: engage,
                onPressingChanged: released
            )
        }
    }

    private func engage() {
        engaged = true
        pressingChanged(true)
    }

    private func released(_ pressing: Bool) {
        guard pressing == false, engaged else { return }
        engaged = false
        pressingChanged(false)
    }
}

#if os(macOS)
private struct PlayerLayerView: NSViewRepresentable {
    var player: AVPlayer
    var wantsHDR: Bool
    @Binding var headroom: CGFloat

    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView()
        view.player = player
        view.wantsHDR = wantsHDR
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 { headroom = value }
        }
        if wantsHDR {
            view.reportHeadroom()
        }
        return view
    }

    func updateNSView(_ view: PlayerNSView, context: Context) {
        view.player = player
        view.wantsHDR = wantsHDR
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 { headroom = value }
        }
        if wantsHDR {
            view.reportHeadroom()
        } else if headroom != 1 {
            headroom = 1
        }
    }
}

private final class PlayerNSView: NSView {
    let playerLayer = AVPlayerLayer()
    var onHeadroom: ((CGFloat) -> Void)?
    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            guard playerLayer.player !== newValue else { return }
            playerLayer.player = newValue
        }
    }
    var wantsHDR: Bool = false {
        didSet {
            guard oldValue != wantsHDR else { return }
            applyEDR()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        applyEDR()
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    private func applyEDR() {
        layer?.wantsExtendedDynamicRangeContent = wantsHDR
        playerLayer.wantsExtendedDynamicRangeContent = wantsHDR
    }

    func reportHeadroom() {
        guard wantsHDR else {
            onHeadroom?(1)
            return
        }
        let screen = window?.screen ?? NSScreen.main
        onHeadroom?(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyEDR()
        if wantsHDR {
            reportHeadroom()
        }
    }
}
#else
private struct PlayerLayerView: UIViewRepresentable {
    var player: AVPlayer
    var wantsHDR: Bool
    @Binding var headroom: CGFloat

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.player = player
        view.wantsHDR = wantsHDR
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 { headroom = value }
        }
        if wantsHDR { view.reportHeadroom() }
        return view
    }

    func updateUIView(_ view: PlayerUIView, context: Context) {
        view.player = player
        view.wantsHDR = wantsHDR
        if wantsHDR {
            view.reportHeadroom()
        } else if headroom != 1 {
            headroom = 1
        }
    }
}

private final class PlayerUIView: UIView {
    let playerLayer = AVPlayerLayer()
    var onHeadroom: ((CGFloat) -> Void)?
    var player: AVPlayer? {
        get { playerLayer.player }
        set {
            guard playerLayer.player !== newValue else { return }
            playerLayer.player = newValue
        }
    }
    var wantsHDR: Bool = false {
        didSet {
            guard oldValue != wantsHDR else { return }
            layer.wantsExtendedDynamicRangeContent = wantsHDR
            playerLayer.wantsExtendedDynamicRangeContent = wantsHDR
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.backgroundColor = UIColor.black.cgColor
        layer.wantsExtendedDynamicRangeContent = false
        playerLayer.wantsExtendedDynamicRangeContent = false
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    func reportHeadroom() {
        guard wantsHDR else {
            onHeadroom?(1)
            return
        }
        let screen = window?.screen
        let value = screen?.currentEDRHeadroom ?? screen?.potentialEDRHeadroom ?? 1
        let eligible = AVPlayer.eligibleForHDRPlayback ? value : 1
        onHeadroom?(max(eligible, 1))
    }
}
#endif
