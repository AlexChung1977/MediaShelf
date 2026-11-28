import SwiftUI
import UniformTypeIdentifiers
import MediaShelfCore

struct LibraryGridView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("libraryThumbnailSize") private var thumbnailSize = 140.0
    @State private var gridWidth: CGFloat = 400
    @State private var pickingMoveFolder = false
    @State private var assetPendingTrash: MediaAsset?
    @State private var moveTargetIDs: [UUID] = []
    /// The grid builds this many pages of cells and adds another as you scroll near the end.
    @State private var loadedPages = LibraryGridView.initialPages
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    /// Cell frames for rubber-band selection. A reference box, so reporting frames never re-renders the grid.
    @State private var cellFrames = CellFrameBox()
    @State private var marquee: CGRect?
    @State private var marqueeStart: CGPoint?
    /// Selection that was already there when the drag began; the drag adds to it.
    @State private var marqueeBase: Set<UUID>?
    #endif

    #if os(macOS)
    private var marqueeOverlay: some View {
        Group {
            if let marquee {
                Rectangle()
                    .fill(ShelfTheme.accent.opacity(0.15))
                    .overlay(Rectangle().stroke(ShelfTheme.accent, lineWidth: 1))
                    .frame(width: marquee.width, height: marquee.height)
                    .offset(x: marquee.minX, y: marquee.minY)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Click-drag over the grid selects every cell the rectangle touches.
    private var marqueeGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("libraryGrid"))
            .onChanged { value in
                if marqueeStart == nil {
                    marqueeStart = value.startLocation
                    if model.isSelecting == false { model.beginSelecting() }
                    marqueeBase = model.selectedAssetIDs
                }
                guard let start = marqueeStart else { return }
                let rect = CGRect(
                    x: min(start.x, value.location.x),
                    y: min(start.y, value.location.y),
                    width: abs(value.location.x - start.x),
                    height: abs(value.location.y - start.y)
                )
                marquee = rect
                let touched = Set(cellFrames.frames.compactMap { id, frame in
                    frame.intersects(rect) ? id : nil
                })
                model.selectedAssetIDs = (marqueeBase ?? []).union(touched)
            }
            .onEnded { _ in
                marquee = nil
                marqueeStart = nil
                marqueeBase = nil
            }
    }
    #endif

    private var cellSize: CGFloat {
        min(thumbnailSize, max(80, gridWidth - 24))
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: cellSize, maximum: cellSize + 48), spacing: 8)]
    }

    private static let initialPages = 3

    /// Roughly one screen of cells at the current thumbnail size.
    private var pageSize: Int {
        let columnCount = max(1, Int((gridWidth - 24) / (cellSize + 8)))
        return max(48, columnCount * 6)
    }

    /// Changes whenever the list switches to a different set of items, so paging starts over.
    private var listKey: String {
        [
            model.selectedSourceId?.uuidString ?? "",
            model.browserPath,
            String(model.showingFavorites),
            model.selectedFavoriteCategoryId?.uuidString ?? "",
            "\(model.kindFilter)",
        ].joined(separator: "|")
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            Color.clear
                .frame(height: 0)
                .id("library-top")
            let assets = model.visibleAssets
            let limit = loadedPages * pageSize
            let loadMoreID: UUID? = assets.count > limit ? assets[max(0, limit - pageSize)].id : nil
            if assets.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: emptySymbol,
                    description: Text(emptyDescription)
                )
                .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(assets.prefix(limit)) { asset in
                        Button {
                            if model.isSelecting {
                                model.toggleAssetSelection(asset)
                            } else {
                                Task { await model.openFromGrid(asset) }
                            }
                        } label: {
                            AssetCell(
                                asset: asset,
                                library: model.library,
                                isSelecting: model.isSelecting,
                                isSelected: model.isSelecting
                                    ? model.selectedAssetIDs.contains(asset.id)
                                    : model.selectedAsset?.id == asset.id,
                                isFavorite: model.favoriteIDs.contains(asset.id)
                            )
                            .equatable()
                                #if os(macOS)
                                .background(GeometryReader { geo in
                                    Color.clear.preference(
                                        key: CellFrameKey.self,
                                        value: [asset.id: geo.frame(in: .named("libraryGrid"))]
                                    )
                                })
                                #endif
                        }
                        .buttonStyle(.plain)
                        .onAppear {
                            // Scrolled close to the end of what is built: add the next page.
                            if asset.id == loadMoreID { loadedPages += 1 }
                        }
                        .contextMenu {
                            if model.isSelecting == false {
                                Button("選取") {
                                    model.beginSelecting()
                                    model.toggleAssetSelection(asset)
                                }
                                Button(model.favoriteIDs.contains(asset.id) ? "移出我的最愛" : "加入我的最愛") {
                                    Task { await model.toggleFavorite(asset) }
                                }
                                Menu("分類") {
                                    FavoriteCategoryMenuContent(asset: asset)
                                }
                                Divider()
                                Menu("移動到") {
                                    MoveDestinationMenuContent(
                                        onSelect: { url in
                                            Task { await model.moveAssets(ids: [asset.id], to: url) }
                                        },
                                        onBrowse: {
                                            moveTargetIDs = [asset.id]
                                            pickingMoveFolder = true
                                        },
                                        onEditFavorites: {
                                            #if os(macOS)
                                            openSettings()
                                            #endif
                                        }
                                    )
                                }
                                Button("刪除", role: .destructive) {
                                    assetPendingTrash = asset
                                }
                            } else {
                                Menu("移動已選項目到") {
                                    MoveDestinationMenuContent(
                                        onSelect: { url in
                                            Task { await model.moveSelectedAssets(to: url) }
                                        },
                                        onBrowse: {
                                            moveTargetIDs = Array(model.selectedAssetIDs)
                                            pickingMoveFolder = true
                                        },
                                        onEditFavorites: {
                                            #if os(macOS)
                                            openSettings()
                                            #endif
                                        }
                                    )
                                }
                                Button("刪除已選項目", role: .destructive) {
                                    model.confirmTrashSelection = true
                                }
                            }
                        }
                    }
                }
                #if os(macOS)
                .coordinateSpace(name: "libraryGrid")
                .onPreferenceChange(CellFrameKey.self) { cellFrames.frames = $0 }
                .overlay(alignment: .topLeading) { marqueeOverlay }
                .simultaneousGesture(marqueeGesture)
                #endif
                .padding(16)
            }
        }
        .onChange(of: model.browserPath) { _, _ in
            if model.isSelecting { model.cancelSelecting() }
            proxy.scrollTo("library-top", anchor: .top)
        }
        .onChange(of: listKey) { _, _ in
            loadedPages = Self.initialPages
        }
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: GridWidthKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(GridWidthKey.self) { gridWidth = $0 }
        .background(ShelfTheme.canvas)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                LibraryFilterBar()
                #if os(iOS)
                ThumbnailSizeBar(size: $thumbnailSize)
                #endif
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.isSelecting {
                SelectionActionBar(
                    onSelectAll: { model.selectAllVisible() },
                    onMoveTo: { url in
                        Task { await model.moveSelectedAssets(to: url) }
                    },
                    onBrowseMove: {
                        moveTargetIDs = Array(model.selectedAssetIDs)
                        pickingMoveFolder = true
                    },
                    onEditMoveFavorites: {
                        #if os(macOS)
                        openSettings()
                        #endif
                    },
                    onTrash: { model.confirmTrashSelection = true },
                    onDone: { model.cancelSelecting() }
                )
            }
        }
        .navigationTitle(libraryTitle)
        .confirmationDialog(
            "要刪除 \(model.selectedAssetIDs.count) 個項目嗎？",
            isPresented: $model.confirmTrashSelection,
            titleVisibility: .visible
        ) {
            Button("刪除檔案", role: .destructive) {
                Task { await model.trashSelectedAssets() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("會先移到系統垃圾桶；若在 NAS 上不支援，則會直接刪除檔案。")
        }
        .confirmationDialog(
            "要刪除「\(assetPendingTrash?.displayName ?? "這個檔案")」嗎？",
            isPresented: Binding(
                get: { assetPendingTrash != nil },
                set: { if $0 == false { assetPendingTrash = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("刪除檔案", role: .destructive) {
                if let id = assetPendingTrash?.id {
                    Task { await model.trashAssets(ids: [id]) }
                }
                assetPendingTrash = nil
            }
            Button("取消", role: .cancel) {
                assetPendingTrash = nil
            }
        } message: {
            Text("會先移到系統垃圾桶；若在 NAS 上不支援，則會直接刪除檔案。")
        }
        .fileImporter(
            isPresented: $pickingMoveFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                _ = url.startAccessingSecurityScopedResource()
                let ids = moveTargetIDs
                moveTargetIDs = []
                Task {
                    if model.isSelecting, ids == Array(model.selectedAssetIDs) {
                        await model.moveSelectedAssets(to: url)
                    } else {
                        await model.moveAssets(ids: ids, to: url)
                    }
                }
            } else {
                moveTargetIDs = []
            }
        }
        #if os(iOS)
        .modifier(LibraryScrollChrome())
        .navigationDestination(isPresented: Binding(
            get: { model.selectedAsset != nil },
            set: { if $0 == false { model.closeViewer() } }
        )) {
            if let asset = model.selectedAsset {
                ViewerView(asset: asset)
            }
        }
        #endif
    }
}

private extension LibraryGridView {
    var libraryTitle: String {
        if model.showingFavorites { return model.favoriteListTitle }
        if model.browserPath.isEmpty == false {
            return (model.browserPath as NSString).lastPathComponent
        }
        return model.snapshot.sources.first { $0.id == model.selectedSourceId }?.name ?? "媒體庫"
    }

    var emptyTitle: String {
        if model.showingFavorites {
            return model.selectedFavoriteCategoryId == nil ? "尚未加入我的最愛" : "這個分類還沒有項目"
        }
        switch model.kindFilter {
        case .image: return "沒有相片"
        case .video: return "沒有影片"
        case .all: return model.browserPath.isEmpty ? "尚無媒體" : "這個資料夾沒有媒體"
        }
    }

    var emptySymbol: String {
        if model.showingFavorites { return "heart" }
        switch model.kindFilter {
        case .image: return "photo"
        case .video: return "video"
        case .all: return "photo.stack"
        }
    }

    var emptyDescription: String {
        if model.showingFavorites {
            return "在相片或影片上按愛心，或從「分類」放進來。"
        }
        if model.browserPath.isEmpty == false || model.kindFilter != .all {
            return "換一個類型，或在左下角選別的資料夾。也可以先掃描這個來源。"
        }
        return "選一個來源後按「連線」與「掃描」。區網建議 SMB。"
    }
}

private struct LibraryFilterBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Picker("類型", selection: Binding(
                    get: { model.kindFilter },
                    set: { filter in Task { await model.setKindFilter(filter) } }
                )) {
                    ForEach(LibraryKindFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("類型")
                .disabled(model.isSelecting)
                Text("\(model.visibleAssets.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ShelfTheme.secondaryText)
                    .frame(minWidth: 28, alignment: .trailing)
                Button(model.isSelecting ? "取消" : "選取") {
                    if model.isSelecting {
                        model.cancelSelecting()
                    } else {
                        model.beginSelecting()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if model.showingFavorites == false {
                Label(model.browserPath.isEmpty ? "整個來源" : model.browserPath, systemImage: "folder")
                    .font(.caption)
                    .foregroundStyle(ShelfTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ShelfTheme.elevated)
        .overlay(alignment: .bottom) {
            ShelfTheme.hairline.frame(height: 1)
        }
    }
}

private struct GridWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct ThumbnailSizeBar: View {
    @Binding var size: Double
    var showsChrome = true

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.grid.3x3")
                .foregroundStyle(ShelfTheme.secondaryText)
            TouchSlider(
                value: $size,
                range: 80...320,
                tint: ShelfTheme.accent,
                label: "縮圖大小",
                valueText: "\(Int(size))"
            )
            Image(systemName: "square.grid.2x2")
                .foregroundStyle(ShelfTheme.secondaryText)
        }
        .padding(.horizontal, showsChrome ? 12 : 4)
        .padding(.vertical, showsChrome ? 4 : 0)
        .background {
            if showsChrome {
                Rectangle().fill(ShelfTheme.elevated)
            }
        }
    }
}

#if os(iOS)
private struct LibraryScrollChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content.toolbarMinimizationBehavior(.onScrollDown, for: .navigationBar)
        } else {
            content
        }
    }
}
#endif

private struct SelectionActionBar: View {
    @EnvironmentObject private var model: AppModel
    var onSelectAll: () -> Void
    var onMoveTo: (URL) -> Void
    var onBrowseMove: () -> Void
    var onEditMoveFavorites: () -> Void
    var onTrash: () -> Void
    var onDone: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("已選 \(model.selectedAssetIDs.count)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
            Spacer(minLength: 0)
            Button("全選", action: onSelectAll)
                .disabled(model.visibleAssets.isEmpty)
            Menu("移動") {
                MoveDestinationMenuContent(
                    onSelect: onMoveTo,
                    onBrowse: onBrowseMove,
                    onEditFavorites: onEditMoveFavorites
                )
            }
            .disabled(model.selectedAssetIDs.isEmpty || model.isBusy)
            Button("刪除", role: .destructive, action: onTrash)
                .disabled(model.selectedAssetIDs.isEmpty || model.isBusy)
            Button("完成", action: onDone)
                .buttonStyle(.borderedProminent)
                .tint(ShelfTheme.accent)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(ShelfTheme.elevated.opacity(0.96))
        .overlay(alignment: .top) {
            ShelfTheme.hairline.frame(height: 1)
        }
    }
}

#if os(macOS)
/// Holds the latest cell frames without triggering view updates.
final class CellFrameBox {
    var frames: [UUID: CGRect] = [:]
}

struct CellFrameKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
#endif

/// One grid cell. It takes plain values instead of watching `AppModel`, so a change elsewhere
/// (status text, another cell's selection) doesn't re-render every cell on screen.
struct AssetCell: View, Equatable {
    let asset: MediaAsset
    let library: LibraryService
    let isSelecting: Bool
    let isSelected: Bool
    let isFavorite: Bool
    @State private var thumbnail: Image?

    init(asset: MediaAsset, library: LibraryService, isSelecting: Bool, isSelected: Bool, isFavorite: Bool) {
        self.asset = asset
        self.library = library
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        self.isFavorite = isFavorite
        // A poster seen before is ready for the first draw: no empty frame, no reload.
        let cached = ThumbnailImageLoader.shared.cachedImage(for: asset.id)
        _thumbnail = State(initialValue: cached.map { Image(platformImage: $0) })
    }

    static func == (lhs: AssetCell, rhs: AssetCell) -> Bool {
        lhs.asset == rhs.asset
            && lhs.isSelecting == rhs.isSelecting
            && lhs.isSelected == rhs.isSelected
            && lhs.isFavorite == rhs.isFavorite
    }

    var body: some View {
        let selected = isSelected
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(ShelfTheme.elevated)
                if thumbnail == nil {
                    Image(systemName: asset.kind == .video ? "play.rectangle.fill" : "photo")
                        .font(.title3)
                        .foregroundStyle(ShelfTheme.secondaryText)
                }
                if let thumbnail {
                    thumbnail
                        .resizable()
                        .scaledToFill()
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay(alignment: .bottomTrailing) {
                if asset.kind == .video {
                    Text(durationLabel)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                        .padding(6)
                }
            }
            .overlay(alignment: .topLeading) {
                if isSelecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(selected ? Color.white : Color.white.opacity(0.9), ShelfTheme.accent)
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if isFavorite {
                    Image(systemName: "heart.fill")
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .padding(5)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(selected ? ShelfTheme.accent : Color.clear, lineWidth: 2)
            }
            .opacity(isSelecting && selected == false ? 0.72 : 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(asset.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(ShelfTheme.secondaryText)
                    .lineLimit(1)
            }
        }
        .id(asset.id)
        .task(id: asset.id) {
            await loadThumbnail()
        }
        .onReceive(NotificationCenter.default.publisher(for: .mediaShelfThumbnailsUpdated)) { note in
            if let ids = note.userInfo?["ids"] as? Set<UUID> {
                guard ids.contains(asset.id) else { return }
            } else if thumbnail != nil {
                return
            }
            Task { await loadThumbnail() }
        }
    }

    /// Reads the poster off the main thread (and from the cache when it was seen before).
    private func loadThumbnail() async {
        if let cached = ThumbnailImageLoader.shared.cachedImage(for: asset.id) {
            thumbnail = Image(platformImage: cached)
            return
        }
        guard let path = await library.thumbPath(assetId: asset.id, variant: .grid),
              let loaded = await ThumbnailImageLoader.shared.image(for: asset.id, path: path)
        else {
            thumbnail = nil
            return
        }
        thumbnail = Image(platformImage: loaded)
    }

    private var durationLabel: String {
        guard let seconds = asset.durationSeconds, seconds.isFinite, seconds >= 1 else { return "影片" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private var subtitle: String {
        let parent = (asset.relativePath as NSString).deletingLastPathComponent
        let place = (parent.isEmpty || parent == ".")
            ? (asset.kind == .video ? "影片" : "相片")
            : (parent as NSString).lastPathComponent
        guard let size = asset.formattedByteSize else { return place }
        return "\(place) · \(size)"
    }
}

struct FavoriteCategoryMenuContent: View {
    let asset: MediaAsset
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ForEach(model.favoriteCategories) { category in
            Button {
                let included = category.assetIDs.contains(asset.id) == false
                Task { await model.setFavoriteMembership(asset, categoryId: category.id, included: included) }
            } label: {
                if category.assetIDs.contains(asset.id) {
                    Label(category.name, systemImage: "checkmark")
                } else {
                    Text(category.name)
                }
            }
        }
        Button("新增分類") {
            model.beginCreateCategory(adding: asset)
        }
    }
}
