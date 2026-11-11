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
        ScrollView {
            if model.snapshot.assets.isEmpty {
                ContentUnavailableView(
                    model.showingFavorites
                        ? (model.selectedFavoriteCategoryId == nil ? "尚未加入我的最愛" : "這個分類還沒有項目")
                        : "尚無媒體",
                    systemImage: model.showingFavorites ? "heart" : "photo.stack",
                    description: Text(model.showingFavorites
                        ? "在相片或影片上按愛心，或從「分類」放進來。"
                        : "選一個來源後按「連線」與「掃描」。區網建議 SMB。")
                )
                .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(model.snapshot.assets) { asset in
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
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: GridWidthKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(GridWidthKey.self) { gridWidth = $0 }
        .safeAreaInset(edge: .top, spacing: 0) {
            ThumbnailSizeBar(size: $thumbnailSize)
        }
        .navigationTitle(model.showingFavorites ? model.favoriteListTitle : (model.snapshot.sources.first(where: { $0.id == model.selectedSourceId })?.name ?? "媒體庫"))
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

private struct GridWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct ThumbnailSizeBar: View {
    @Binding var size: Double

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.grid.3x3")
                .foregroundStyle(.secondary)
            TouchSlider(
                value: $size,
                range: 80...320,
                label: "縮圖大小",
                valueText: "\(Int(size))"
            )
            Image(systemName: "square.grid.2x2")
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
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
    @State private var thumbPath: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.secondary.opacity(0.15))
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
            .clipShape(RoundedRectangle(cornerRadius: 6))

            if showsTitle {
                Text(asset.displayName)
                    .font(.caption)
                    .lineLimit(1)
            }
        }
        .task(id: asset.id) {
            thumbPath = await model.library.thumbPath(assetId: asset.id, variant: .grid)
        }
    }

    private var thumbnail: Image? {
        guard let thumbPath else { return nil }
        let url = URL(fileURLWithPath: thumbPath)
        guard url.pathExtension.lowercased() == "jpg" else { return nil }
        #if os(macOS)
        guard let image = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: image)
        #else
        guard let image = UIImage(contentsOfFile: thumbPath) else { return nil }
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
