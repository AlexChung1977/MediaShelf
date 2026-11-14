import AVFoundation
import SwiftUI
import MediaShelfCore

/// One player for the open video, so entering fullscreen does not start it over.
@MainActor
final class PlaybackController {
    let player = AVPlayer()
    private var assetID: UUID?
    private var generation = 0
    private var preparedID: UUID?
    private var preparedItem: AVPlayerItem?

    func prepareNext(url: URL, assetID: UUID) {
        guard preparedID != assetID else { return }
        preparedID = assetID
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 1
        preparedItem = item
    }

    @discardableResult
    func open(url: URL, assetID: UUID) -> Int {
        generation += 1
        let token = generation
        if self.assetID == assetID, player.currentItem != nil {
            return token
        }
        self.assetID = assetID
        let item: AVPlayerItem
        if preparedID == assetID, let preparedItem {
            item = preparedItem
        } else {
            item = AVPlayerItem(url: url)
        }
        preparedID = nil
        preparedItem = nil
        player.replaceCurrentItem(with: item)
        player.play()
        return token
    }

    func pauseIfOwner(_ token: Int) {
        guard token == generation else { return }
        player.pause()
    }

    func stop() {
        generation += 1
        assetID = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

struct VideoCanvas: View {
    let url: URL
    let asset: MediaAsset
    @Binding var headroom: CGFloat
    @Binding var chromeVisible: Bool
    var autoplay = false
    var onPage: (Int) -> Void
    var onDismiss: () -> Void
    var onSignal: (PhotoGestureState.Signal) -> Void
    var onRevealChrome: () -> Void = {}

    @State private var playbackToken = 0
    @State private var gesture = PhotoGestureState()
    @State private var allowsZoom = false
    @State private var currentSeconds = 0.0
    @State private var durationSeconds = 0.0
    @State private var rateBeforeHold: Float = 1
    @State private var playTick = 0
    @State private var singleTap: Task<Void, Never>?
    @State private var isScrubbing = false
    @State private var transportHeight: CGFloat = 0
    @State private var filmstrip: [CGImage] = []
    @State private var playing = false
    @EnvironmentObject private var model: AppModel

    private var player: AVPlayer { model.playback.player }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                PlayerLayerView(player: player, headroom: $headroom)
                    .scaleEffect(allowsZoom ? gesture.scale : 1)
                    .offset(allowsZoom ? gesture.offset : .zero)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .allowsHitTesting(false)
                Color.clear
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .gesture(magnify(in: geo.size))
                    .simultaneousGesture(drag(in: geo.size))
                    .simultaneousGesture(tap(count: 1))
                    .simultaneousGesture(tap(count: 2))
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
                if chromeVisible {
                    transport(playTick: $playTick)
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(key: TransportHeightKey.self, value: proxy.size.height)
                            }
                        }
                        .zIndex(1)
                }
            }
            .onPreferenceChange(TransportHeightKey.self) { transportHeight = $0 }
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
        .onAppear { playbackToken = model.playback.open(url: url, assetID: asset.id) }
        .onChange(of: asset.id) { _, _ in
            gesture.resetForNewItem()
            playbackToken = model.playback.open(url: url, assetID: asset.id)
        }
        .onDisappear { model.playback.pauseIfOwner(playbackToken) }
        .task(id: url) {
            filmstrip = []
            let frames = await VideoFilmstrip.make(url: url)
            guard Task.isCancelled == false else { return }
            filmstrip = frames
        }
        .task(id: "\(asset.id)-\(autoplay)") {
            let center = NotificationCenter.default
            let name = Notification.Name.AVPlayerItemDidPlayToEndTime
            for await note in center.notifications(named: name) {
                guard autoplay else { continue }
                guard let item = note.object as? AVPlayerItem, item == player.currentItem else { continue }
                advanceIfPossible()
            }
        }
        .task {
            while Task.isCancelled == false {
                try? await Task.sleep(for: .milliseconds(250))
                let item = player.currentItem
                let seconds = item?.currentTime().seconds ?? 0
                if isScrubbing == false, seconds.isFinite { currentSeconds = seconds }
                let duration = item?.duration.seconds ?? asset.durationSeconds ?? 0
                if duration.isFinite, duration > 0 { durationSeconds = duration }
                playing = player.timeControlStatus != .paused
                allowsZoom = playing == false
                if allowsZoom == false, gesture.scale != 1 {
                    gesture.resetForNewItem()
                }
            }
        }
    }

    private func transport(playTick: Binding<Int>) -> some View {
        VStack(spacing: 8) {
            if filmstrip.isEmpty == false {
                filmstripBar
            }
            TouchSlider(
                value: Binding(
                    get: { currentSeconds },
                    set: { seek(to: $0) }
                ),
                range: 0...max(durationSeconds, 0.1),
                tint: .white,
                label: "時間軸",
                valueText: timeLabel,
                onEditingChanged: { isScrubbing = $0 }
            )
            HStack(spacing: 16) {
                chromeButton("倒退 10 秒", systemImage: "gobackward.10") {
                    seek(by: -10)
                    onSignal(.zoom)
                }
                chromeButton(playing ? "暫停" : "播放", systemImage: playing ? "pause.fill" : "play.fill") {
                    togglePlayback()
                    playTick.wrappedValue += 1
                }
                .modifier(PressFeedback(tick: playTick.wrappedValue))
                chromeButton("快轉 10 秒", systemImage: "goforward.10") {
                    seek(by: 10)
                    onSignal(.zoom)
                }
                Text(timeLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                fullScreenButton
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.black.opacity(0.55))
        .contentShape(Rectangle())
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
        guard count > 0, durationSeconds > 0 else { return 0 }
        let fraction = min(max(currentSeconds / durationSeconds, 0), 0.999)
        return min(count - 1, Int(fraction * Double(count)))
    }

    private func seekToFilmFrame(_ index: Int, count: Int) {
        guard count > 0, durationSeconds > 0 else { return }
        let seconds = durationSeconds * (Double(index) + 0.5) / Double(count)
        seek(to: min(seconds, max(0, durationSeconds - 0.05)))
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
            model.playerOccupiesWindow ? "結束全螢幕" : "全螢幕",
            systemImage: model.playerOccupiesWindow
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
        seek(to: target)
    }

    private func seek(to seconds: Double) {
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        currentSeconds = seconds
    }

    private func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func dragStartsOnTransport(_ start: CGPoint, in container: CGSize) -> Bool {
        guard chromeVisible else { return false }
        let band = transportHeight > 1 ? transportHeight : 88
        return start.y >= container.height - band
    }

    private func magnify(in container: CGSize) -> some Gesture {
        makeMagnify().onChanged { value in
            guard allowsZoom else { return }
            if let signal = gesture.pinchChanged(
                magnification: value.magnification,
                anchor: value.startLocation,
                in: container
            ) {
                onSignal(signal)
            }
        }
        .onEnded { _ in
            guard allowsZoom else { return }
            gesture.pinchEnded()
            gesture.clampOffset(container: container)
        }
    }

    private func drag(in container: CGSize) -> some Gesture {
        makeDrag().onChanged { value in
            if dragStartsOnTransport(value.startLocation, in: container) { return }
            gesture.dragChanged(translation: value.translation)
        }
        .onEnded { value in
            if dragStartsOnTransport(value.startLocation, in: container) { return }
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
                gesture.clampOffset(container: container)
            }
        }
    }

    private func tap(count: Int) -> some Gesture {
        makeTap(count: count).onEnded { _ in
            if count == 2 {
                singleTap?.cancel()
                model.togglePlayerFullScreen()
            } else {
                singleTap?.cancel()
                singleTap = Task {
                    try? await Task.sleep(for: .milliseconds(230))
                    guard Task.isCancelled == false else { return }
                    togglePlayback()
                }
            }
        }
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
}

private enum VideoFilmstrip {
    static func make(url: URL) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration))?.seconds ?? 0
        guard duration.isFinite, duration > 0.3 else { return [] }
        let count = min(12, max(4, Int(duration / 2)))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 90)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.45, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.45, preferredTimescale: 600)
        let times = (0..<count).map { index in
            let seconds = duration * (Double(index) + 0.5) / Double(count)
            return CMTime(seconds: min(seconds, max(0.05, duration - 0.05)), preferredTimescale: 600)
        }
        var frames: [CGImage] = []
        for await result in generator.images(for: times) {
            if case .success(_, let image, _) = result {
                frames.append(image)
            }
        }
        return frames
    }
}

private struct TransportHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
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
        .frame(minWidth: 36, minHeight: 36)
        .contentShape(Rectangle())
    if #available(iOS 26, macOS 26, *) {
        Button(action: action) { label }
            .buttonStyle(.glass)
            .accessibilityLabel(title)
    } else {
        Button(action: action) { label }
            .buttonStyle(.borderless)
            .accessibilityLabel(title)
    }
}

private struct HoldForDoubleSpeed: ViewModifier {
    var pressingChanged: (Bool) -> Void

    init(_ pressingChanged: @escaping (Bool) -> Void) {
        self.pressingChanged = pressingChanged
    }

    func body(content: Content) -> some View {
        if #available(macOS 27, iOS 27, *) {
            content.onLongPressGesture(
                minimumDuration: 0.25,
                maximumDistance: 48,
                inputKinds: [.directTouch, .indirectTouch, .pointer, .pencil],
                perform: {},
                onPressingChanged: pressingChanged
            )
        } else {
            content.onLongPressGesture(
                minimumDuration: 0.25,
                maximumDistance: 48,
                perform: {},
                onPressingChanged: pressingChanged
            )
        }
    }
}

#if os(macOS)
private struct PlayerLayerView: NSViewRepresentable {
    var player: AVPlayer
    @Binding var headroom: CGFloat

    func makeNSView(context: Context) -> PlayerNSView {
        let view = PlayerNSView()
        view.player = player
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 { headroom = value }
        }
        return view
    }

    func updateNSView(_ view: PlayerNSView, context: Context) {
        view.player = player
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 { headroom = value }
        }
        view.reportHeadroom()
    }
}

private final class PlayerNSView: NSView {
    let playerLayer = AVPlayerLayer()
    var onHeadroom: ((CGFloat) -> Void)?
    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.wantsExtendedDynamicRangeContent = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }

    func reportHeadroom() {
        let screen = window?.screen ?? NSScreen.main
        onHeadroom?(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layer?.wantsExtendedDynamicRangeContent = true
        reportHeadroom()
    }
}
#else
private struct PlayerLayerView: UIViewRepresentable {
    var player: AVPlayer
    @Binding var headroom: CGFloat

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.player = player
        view.onHeadroom = { value in
            if abs(headroom - value) > 0.01 { headroom = value }
        }
        return view
    }

    func updateUIView(_ view: PlayerUIView, context: Context) {
        view.player = player
        view.reportHeadroom()
    }
}

private final class PlayerUIView: UIView {
    let playerLayer = AVPlayerLayer()
    var onHeadroom: ((CGFloat) -> Void)?
    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.backgroundColor = UIColor.black.cgColor
        layer.wantsExtendedDynamicRangeContent = true
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    func reportHeadroom() {
        let screen = window?.screen
        let value = screen?.currentEDRHeadroom ?? screen?.potentialEDRHeadroom ?? 1
        let eligible = AVPlayer.eligibleForHDRPlayback ? value : 1
        onHeadroom?(max(eligible, 1))
    }
}
#endif
