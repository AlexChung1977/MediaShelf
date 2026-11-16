import SwiftUI
import MediaShelfCore

struct ViewerView: View {
    let asset: MediaAsset
    @EnvironmentObject private var model: AppModel
    @State private var headroom: CGFloat = 1
    @State private var chromeVisible = true
    @State private var frame: CGImage?
    @State private var frameID: UUID?
    @State private var videoURL: URL?
    @State private var segmentDirectory: URL?
    @State private var totalSeconds: Double?
    @State private var loadFailed = false
    @State private var playbackError: String?
    @State private var preparing = false
    @State private var preparingText = ""
    @State private var zoomTick = 0
    @State private var boundaryTick = 0
    @State private var pageTick = 0
    @State private var chromeTick = 0
    @State private var slideToken = 0
    @State private var slideDelta = 0
    @AppStorage("viewerAutoplay") private var autoplay = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            stage
            if chromeVisible {
                chrome
            }
        }
        .task(id: asset.id) {
            await load()
        }
        .onAppear {
            Task { await model.library.setThumbnailsPaused(true) }
        }
        .onDisappear {
            Task { await model.library.setThumbnailsPaused(false) }
        }
        .task(id: chromeTick) {
            try? await Task.sleep(for: .seconds(asset.kind == .video ? 6 : 3))
            guard Task.isCancelled == false else { return }
            let videoPaused = asset.kind == .video && model.playback.player.timeControlStatus == .paused
            if videoPaused == false {
                chromeVisible = false
            }
        }
        .task(id: slideshowID) {
            guard autoplay, asset.kind == .image, frame != nil else { return }
            try? await Task.sleep(for: .seconds(5))
            guard Task.isCancelled == false, autoplay, asset.kind == .image else { return }
            guard neighbor(1) != nil else { return }
            requestPage(1)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: zoomTick)
        .sensoryFeedback(.impact(weight: .light), trigger: boundaryTick)
        .sensoryFeedback(.selection, trigger: pageTick)
        .background { keyboardShortcuts }
    }

    @ViewBuilder
    private var stage: some View {
        if asset.kind == .video, let videoURL {
            VideoCanvas(
                url: videoURL,
                totalSeconds: totalSeconds,
                segmentDirectory: segmentDirectory,
                asset: asset,
                headroom: $headroom,
                chromeVisible: $chromeVisible,
                autoplay: autoplay,
                onPage: commitPage,
                onDismiss: { model.closeViewer() },
                onSignal: note,
                onRevealChrome: revealChrome
            )
        } else if let frame, frameID == asset.id || (asset.kind == .image && loadFailed == false) {
            PhotoCanvas(
                image: frame,
                itemID: asset.id,
                imageToken: frameID,
                previous: stillNeighbor(-1),
                next: stillNeighbor(1),
                canGoBack: neighbor(-1) != nil,
                canGoForward: neighbor(1) != nil,
                slideToken: slideToken,
                slideDelta: slideDelta,
                headroom: $headroom,
                chromeVisible: $chromeVisible,
                onPage: commitPage,
                onDismiss: { model.closeViewer() },
                onSignal: note
            )
        } else if loadFailed {
            Text(playbackError ?? (asset.kind == .video ? "無法播放這部影片。" : "無法顯示這張相片。"))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        } else {
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                if preparing, preparingText.isEmpty == false {
                    Text(preparingText)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }
        }
    }

    private var chrome: some View {
        VStack {
            HStack(spacing: 8) {
                chromeButton("關閉", systemImage: "xmark") {
                    model.closeViewer()
                }
                chromeButton(
                    model.favoriteIDs.contains(asset.id) ? "移出我的最愛" : "加入我的最愛",
                    systemImage: model.favoriteIDs.contains(asset.id) ? "heart.fill" : "heart"
                ) {
                    Task { await model.toggleFavorite(asset) }
                }
                Menu {
                    FavoriteCategoryMenuContent(asset: asset)
                } label: {
                    Image(systemName: "folder")
                        .foregroundStyle(.white)
                        .frame(minWidth: 36, minHeight: 36)
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("分類")
                chromeButton(
                    autoplay ? "關閉自動播放" : "自動播放",
                    systemImage: autoplay ? "play.rectangle.on.rectangle.fill" : "play.rectangle.on.rectangle"
                ) {
                    autoplay.toggle()
                    if autoplay, asset.kind == .video, model.playback.player.timeControlStatus == .paused {
                        model.playback.player.play()
                    }
                }
                .foregroundStyle(autoplay ? ShelfTheme.accent : .white)
                if asset.kind == .video, videoURL != nil {
                    chromeButton(
                        model.playerOccupiesWindow ? "結束全螢幕" : "全螢幕",
                        systemImage: model.playerOccupiesWindow
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right"
                    ) {
                        model.togglePlayerFullScreen()
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(asset.displayName)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(asset.relativePath)
                            .lineLimit(1)
                        if let primaries = asset.colorPrimaries, primaries != .srgb, primaries != .unknown {
                            Text(primariesLabel(primaries))
                        }
                        if showsHDR {
                            Text("HDR")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                }
                Spacer()
            }
            .padding(12)
            Spacer().allowsHitTesting(false)
        }
    }

    private var slideshowID: String {
        "\(autoplay)-\(asset.id.uuidString)-\(frame != nil)"
    }

    private func revealChrome() {
        chromeVisible = true
        chromeTick += 1
    }

    private var wantsExtendedRange: Bool {
        asset.hdrKind?.usesExtendedRange == true
    }

    private var showsHDR: Bool {
        wantsExtendedRange && headroom > 1.02
    }

    private var keyboardShortcuts: some View {
        Group {
            Button("關閉") { model.closeViewer() }
                .keyboardShortcut(.cancelAction)
            Button("上一項") { requestPage(-1) }
                .keyboardShortcut(.leftArrow)
            Button("下一項") { requestPage(1) }
                .keyboardShortcut(.rightArrow)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func load() async {
        loadFailed = false
        playbackError = nil
        preparing = false
        preparingText = ""
        segmentDirectory = nil
        totalSeconds = nil
        chromeVisible = true
        let current = asset
        if current.kind == .video {
            guard let file = await model.library.localFileURL(for: current) else {
                if Task.isCancelled == false { loadFailed = true }
                return
            }
            let prepared = await PlayableVideo.shared.prepare(file) { text in
                Task { @MainActor in
                    preparing = true
                    preparingText = text
                }
            }
            guard Task.isCancelled == false, asset.id == current.id else { return }
            preparing = false
            switch prepared {
            case .ready(let file):
                videoURL = file.url
                segmentDirectory = file.segmentDirectory
                totalSeconds = file.totalSeconds
                frame = nil
                frameID = nil
            case .external(let fileURL, let codecName):
                preparing = true
                preparingText = "正在用 OmniPlayer 開啟…"
                #if os(macOS)
                if await OmniPlayer.open(fileURL) {
                    model.closeViewer()
                    return
                }
                #endif
                videoURL = nil
                segmentDirectory = nil
                playbackError = "這支影片是 \(codecName)，系統沒有對應的解碼器，也找不到 OmniPlayer。"
                loadFailed = true
            case .failed(let message):
                videoURL = nil
                segmentDirectory = nil
                playbackError = message
                loadFailed = true
            }
        } else if let cached = model.stills.frame(for: current.id) {
            showStill(cached, id: current.id)
        } else if let image = await decodeStill(current) {
            guard Task.isCancelled == false, asset.id == current.id else { return }
            model.stills.insert(image, id: current.id)
            showStill(image, id: current.id)
        } else if Task.isCancelled == false, asset.id == current.id {
            frame = nil
            frameID = nil
            loadFailed = true
        }
        guard Task.isCancelled == false, asset.id == current.id else { return }
        await prefetchAround(current)
    }

    private func showStill(_ image: CGImage, id: UUID) {
        if videoURL != nil {
            model.playback.stop()
            videoURL = nil
        }
        frame = image
        frameID = id
    }

    private func prefetchAround(_ current: MediaAsset) async {
        let items = model.visibleAssets
        guard let index = items.firstIndex(where: { $0.id == current.id }) else { return }
        let upcoming = [1, -1, 2].compactMap { delta -> MediaAsset? in
            let next = index + delta
            guard items.indices.contains(next) else { return nil }
            return items[next]
        }
        for neighbor in upcoming {
            if Task.isCancelled { return }
            if neighbor.kind == .video {
                guard neighbor.id == upcoming.first?.id,
                      let file = await model.library.localFileURL(for: neighbor),
                      PlayableVideo.needsPreparation(file) == false
                else { continue }
                guard Task.isCancelled == false else { return }
                model.playback.prepareNext(url: file, assetID: neighbor.id)
                continue
            }
            guard neighbor.kind == .image, model.stills.frame(for: neighbor.id) == nil else { continue }
            guard let image = await decodeStill(neighbor) else { continue }
            guard Task.isCancelled == false else { return }
            model.stills.insert(image, id: neighbor.id)
        }
    }

    private func decodeStill(_ asset: MediaAsset) async -> CGImage? {
        let knownHDR = asset.hdrKind?.usesExtendedRange
        if let url = await model.library.localFileURL(for: asset) {
            let decoded = await Task.detached(priority: .userInitiated) {
                let extended = knownHDR ?? (MediaImaging.probeImage(url: url)?.hdrKind.usesExtendedRange ?? false)
                return MediaImaging.displayImage(from: url, maxPixelEdge: 4096, extendedRange: extended).map(DecodedStill.init)
            }.value
            return decoded?.image
        }
        guard let data = try? await model.library.contents(of: asset) else { return nil }
        let decoded = await Task.detached(priority: .userInitiated) {
            let extended = knownHDR ?? (MediaImaging.probeImage(data: data)?.hdrKind.usesExtendedRange ?? false)
            return MediaImaging.displayImage(from: data, maxPixelEdge: 4096, extendedRange: extended).map(DecodedStill.init)
        }.value
        return decoded?.image
    }

    private func neighbor(_ delta: Int) -> MediaAsset? {
        let items = model.visibleAssets
        guard let index = items.firstIndex(where: { $0.id == asset.id }) else { return nil }
        let next = index + delta
        guard items.indices.contains(next) else { return nil }
        return items[next]
    }

    private func stillNeighbor(_ delta: Int) -> CGImage? {
        guard let item = neighbor(delta), item.kind == .image else { return nil }
        return model.stills.frame(for: item.id)
    }

    private func requestPage(_ delta: Int) {
        guard neighbor(delta) != nil else {
            boundaryTick += 1
            return
        }
        if asset.kind == .image, frame != nil {
            slideDelta = delta
            slideToken += 1
        } else {
            commitPage(delta)
        }
    }

    private func commitPage(_ delta: Int) {
        pageTick += 1
        if let item = neighbor(delta), item.kind == .image, let cached = model.stills.frame(for: item.id) {
            showStill(cached, id: item.id)
        }
        model.pageViewer(by: delta)
    }

    private func note(_ signal: PhotoGestureState.Signal) {
        switch signal {
        case .zoom, .dismiss:
            zoomTick += 1
        case .boundary:
            boundaryTick += 1
        case .page:
            break
        }
        chromeVisible = true
        chromeTick += 1
    }

    private func primariesLabel(_ primaries: ColorPrimaries) -> String {
        switch primaries {
        case .srgb: return "sRGB"
        case .displayP3: return "P3"
        case .adobeRGB: return "Adobe RGB"
        case .rec2020: return "Rec. 2020"
        case .unknown: return ""
        }
    }
}

@MainActor
final class StillFrameStore {
    private var frames: [UUID: CGImage] = [:]
    private var order: [UUID] = []
    private let limit = 4

    func frame(for id: UUID) -> CGImage? {
        frames[id]
    }

    func insert(_ image: CGImage, id: UUID) {
        frames[id] = image
        order.removeAll { $0 == id }
        order.append(id)
        while order.count > limit {
            frames[order.removeFirst()] = nil
        }
    }
}

private struct DecodedStill: @unchecked Sendable {
    let image: CGImage
}
