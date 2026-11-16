import SwiftUI
import MediaShelfCore

struct LibraryGridView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("libraryThumbnailSize") private var thumbnailSize = 140.0
    @State private var gridWidth: CGFloat = 400
    @State private var pickingMoveFolder = false

    private var cellSize: CGFloat {
        min(thumbnailSize, max(80, gridWidth - 24))
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: cellSize, maximum: cellSize + 48), spacing: 8)]
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            Color.clear
                .frame(height: 0)
                .id("library-top")
            if model.visibleAssets.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: emptySymbol,
                    description: Text(emptyDescription)
                )
                .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(model.visibleAssets) { asset in
                        Button {
                            if model.isSelecting {
                                model.toggleAssetSelection(asset)
                            } else {
                                model.selectedAsset = asset
                            }
                        } label: {
                            AssetCell(asset: asset)
                        }
                        .buttonStyle(.plain)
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
                            }
                        }
                    }
                }
                .padding(16)
            }
        }
        .onChange(of: model.browserPath) { _, _ in
            if model.isSelecting { model.cancelSelecting() }
            proxy.scrollTo("library-top", anchor: .top)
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
                    onMove: { pickingMoveFolder = true },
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
            Button("移到垃圾桶", role: .destructive) {
                Task { await model.trashSelectedAssets() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("檔案會移到系統垃圾桶，也可以從那裡救回來。")
        }
        .fileImporter(
            isPresented: $pickingMoveFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                _ = url.startAccessingSecurityScopedResource()
                Task { await model.moveSelectedAssets(to: url) }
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
    var onMove: () -> Void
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
            Button("移動", action: onMove)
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

struct AssetCell: View {
    let asset: MediaAsset
    @EnvironmentObject private var model: AppModel
    @State private var thumbnail: Image?

    var body: some View {
        let selected = model.isSelecting
            ? model.selectedAssetIDs.contains(asset.id)
            : model.selectedAsset?.id == asset.id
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
                if model.isSelecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(selected ? Color.white : Color.white.opacity(0.9), ShelfTheme.accent)
                        .padding(8)
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.favoriteIDs.contains(asset.id) {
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
            .opacity(model.isSelecting && selected == false ? 0.72 : 1)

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
        .task(id: model.thumbnailPass) {
            guard thumbnail == nil else { return }
            guard let path = await model.library.thumbPath(assetId: asset.id, variant: .grid) else { return }
            thumbnail = image(at: path)
        }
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
        if parent.isEmpty || parent == "." {
            return asset.kind == .video ? "影片" : "相片"
        }
        return (parent as NSString).lastPathComponent
    }

    private func image(at path: String) -> Image? {
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension.lowercased() == "jpg" else { return nil }
        #if os(macOS)
        guard let image = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: image)
        #else
        guard let image = UIImage(contentsOfFile: path) else { return nil }
        return Image(uiImage: image)
        #endif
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
