import SwiftUI
import MediaShelfCore

struct BrowserPane: View {
    @EnvironmentObject private var model: AppModel
    @State private var selectedPath: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if model.showingFavorites {
                    Image(systemName: "heart.fill")
                        .foregroundStyle(ShelfTheme.accent)
                    Text(model.favoriteListTitle)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                } else {
                    Button {
                        Task { await model.goUpBrowser() }
                    } label: {
                        Image(systemName: "chevron.up")
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(model.browserPath.isEmpty ? ShelfTheme.secondaryText.opacity(0.35) : .white)
                    .disabled(model.browserPath.isEmpty)

                    Text(model.browserPath.isEmpty ? "資料夾" : model.browserPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(ShelfTheme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button {
                        Task { await model.reloadBrowser() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ShelfTheme.secondaryText)
                    .accessibilityLabel("重新整理")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(ShelfTheme.elevated)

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
                .scrollContentBackground(.hidden)
            } else {
                List(listedEntries, selection: $selectedPath) { entry in
                    Button {
                        if entry.isDirectory {
                            model.browserPath = entry.path
                        }
                        Task { await model.openBrowserEntry(entry) }
                    } label: {
                        Label {
                            Text(entry.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } icon: {
                            Image(systemName: entry.isDirectory ? "folder.fill" : icon(for: entry.name))
                                .foregroundStyle(entry.isDirectory ? ShelfTheme.accent : ShelfTheme.secondaryText)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .tag(entry.path)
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
                .onChange(of: selectedPath) { _, path in
                    guard let path, path != model.browserPath,
                          let entry = model.browserEntries.first(where: { $0.path == path })
                    else { return }
                    if entry.isDirectory {
                        model.browserPath = entry.path
                    }
                    Task { await model.openBrowserEntry(entry) }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .background(ShelfTheme.sidebar)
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

    private var listedEntries: [DirectoryEntry] {
        model.browserEntries.filter { entry in
            guard entry.isDirectory == false else { return true }
            guard let kind = model.kindFilter.mediaKind else { return true }
            return MediaKindDetector.detect(fileName: entry.name) == kind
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
