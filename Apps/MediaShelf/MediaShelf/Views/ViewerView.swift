import SwiftUI
import MediaShelfCore

struct ViewerView: View {
    let asset: MediaAsset
    @EnvironmentObject private var model: AppModel
    @State private var headroom: CGFloat = 1
    @State private var chromeVisible = true
    @State private var imageData: Data?
    @State private var videoURL: URL?
    @State private var loadFailed = false
    @State private var zoomTick = 0
    @State private var boundaryTick = 0
    @State private var pageTick = 0
    @State private var chromeTick = 0
    @State private var videoCanvasID = UUID()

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
        .task(id: chromeTick) {
            try? await Task.sleep(for: .seconds(3))
            chromeVisible = false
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
                asset: asset,
                headroom: $headroom,
                chromeVisible: $chromeVisible,
                onPage: page,
                onDismiss: { model.closeViewer() },
                onSignal: note
            )
            .id(videoCanvasID)
        } else if asset.kind == .image, let imageData {
            PhotoCanvas(
                data: imageData,
                extendedRange: wantsExtendedRange,
                headroom: $headroom,
                chromeVisible: $chromeVisible,
                onPage: page,
                onDismiss: { model.closeViewer() },
                onSignal: note
            )
            .id(asset.id)
        } else if loadFailed {
            Text(asset.kind == .video ? "這個來源還不能串流影片。" : "無法顯示這張相片。")
                .foregroundStyle(.white)
        } else {
            ProgressView()
                .tint(.white)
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

    private var wantsExtendedRange: Bool {
        if let kind = asset.hdrKind { return kind.usesExtendedRange }
        guard let imageData, let info = MediaImaging.probeImage(data: imageData) else { return false }
        return info.hdrKind.usesExtendedRange
    }

    private var showsHDR: Bool {
        wantsExtendedRange && headroom > 1.02
    }

    private var keyboardShortcuts: some View {
        Group {
            Button("關閉") { model.closeViewer() }
                .keyboardShortcut(.cancelAction)
            Button("上一項") { page(-1) }
                .keyboardShortcut(.leftArrow)
            Button("下一項") { page(1) }
                .keyboardShortcut(.rightArrow)
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func load() async {
        imageData = nil
        videoURL = nil
        loadFailed = false
        chromeVisible = true
        do {
            if asset.kind == .video {
                if let url = await model.library.localFileURL(for: asset) {
                    videoURL = url
                    videoCanvasID = UUID()
                } else {
                    loadFailed = true
                }
                return
            }
            imageData = try await model.library.contents(of: asset)
        } catch {
            loadFailed = true
        }
    }

    private func page(_ delta: Int) {
        pageTick += 1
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
