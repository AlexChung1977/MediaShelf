import SwiftUI
import MediaShelfCore

struct BrowserPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if model.showingFavorites {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(.secondary)
                    Text(model.favoriteListTitle)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                } else {
                    Button {
                        Task { await model.goUpBrowser() }
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(model.browserPath.isEmpty)

                    Text(model.browserPath.isEmpty ? "/" : model.browserPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                    Spacer()
                    Button("重新整理") {
                        Task { await model.reloadBrowser() }
                    }
                }
            }
            .padding(10)

            if model.showingFavorites {
                List(model.snapshot.assets) { asset in
                    Button {
                        model.selectedAsset = asset
                    } label: {
                        Label(asset.displayName, systemImage: asset.kind == .video ? "video" : "photo")
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("移出", role: .destructive) {
                            Task { await model.removeFavoriteFromCurrentList(asset) }
                        }
                    }
                }
                .modifier(FolderSwipeContainer())
            } else {
                List(model.browserEntries) { entry in
                    Button {
                        Task { await model.openBrowserEntry(entry) }
                    } label: {
                        Label(
                            entry.name,
                            systemImage: entry.isDirectory ? "folder.fill" : icon(for: entry.name)
                        )
                    }
                    .contextMenu {
                        if let asset = model.snapshot.assets.first(where: { $0.relativePath == entry.path }) {
                            Button(model.favoriteIDs.contains(asset.id) ? "移出我的最愛" : "加入我的最愛") {
                                Task { await model.toggleFavorite(asset) }
                            }
                            Menu("分類") {
                                FavoriteCategoryMenuContent(asset: asset)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if entry.isDirectory == false {
                            Button("檢視") {
                                Task { await model.openBrowserEntry(entry) }
                            }
                        }
                    }
                }
                .modifier(FolderSwipeContainer())
            }
        }
        .task {
            await model.reloadBrowser()
        }
        .navigationTitle("資料夾")
    }

private struct FolderSwipeContainer: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27, macOS 27, *) {
            content.swipeActionsContainer()
        } else {
            content
        }
    }
}

    private func icon(for name: String) -> String {
        switch MediaKindDetector.detect(fileName: name) {
        case .image: return "photo"
        case .video: return "video"
        case .unknown: return "doc"
        }
    }
}
