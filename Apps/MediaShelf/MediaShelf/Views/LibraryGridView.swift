import SwiftUI
import MediaShelfCore

struct LibraryGridView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("libraryThumbnailSize") private var thumbnailSize = 140.0
    @State private var gridWidth: CGFloat = 400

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
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(model.visibleAssets) { asset in
                        Button {
                            model.selectedAsset = asset
                        } label: {
                            AssetCell(asset: asset, showsTitle: cellSize >= 120)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(model.favoriteIDs.contains(asset.id) ? "移出我的最愛" : "加入我的最愛") {
                                Task { await model.toggleFavorite(asset) }
                            }
                            Menu("分類") {
                                FavoriteCategoryMenuContent(asset: asset)
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
        .onChange(of: model.browserPath) { _, _ in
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
        .navigationTitle(libraryTitle)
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
                Text("\(model.visibleAssets.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ShelfTheme.secondaryText)
                    .frame(minWidth: 28, alignment: .trailing)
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

struct AssetCell: View {
    let asset: MediaAsset
    var showsTitle = true
    @EnvironmentObject private var model: AppModel
    @State private var thumbnail: Image?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let selected = model.selectedAsset?.id == asset.id
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(ShelfTheme.elevated)
                if asset.kind == .video {
                    Image(systemName: "video.fill")
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                }
                if let thumbnail {
                    thumbnail
                        .resizable()
                        .scaledToFill()
                }
                if asset.kind == .video {
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.45), in: Circle())
                }
                if model.favoriteIDs.contains(asset.id) {
                    VStack {
                        HStack {
                            Spacer()
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(.white)
                                .padding(5)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                        Spacer()
                    }
                    .padding(6)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(selected ? ShelfTheme.accent : Color.clear, lineWidth: 2)
            }

            if showsTitle {
                Text(asset.displayName)
                    .font(.caption)
                    .foregroundStyle(selected ? Color.white : ShelfTheme.secondaryText)
                    .lineLimit(1)
            }
        }
        .task(id: model.thumbnailPass) {
            guard thumbnail == nil else { return }
            guard let path = await model.library.thumbPath(assetId: asset.id, variant: .grid) else { return }
            thumbnail = image(at: path)
        }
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
