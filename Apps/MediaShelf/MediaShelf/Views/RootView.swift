import SwiftUI
import MediaShelfCore
#if os(macOS)
import FramekeepKit
#endif

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    #if os(macOS)
    @EnvironmentObject private var framekeep: AppState
    #endif
    #if os(macOS)
    @AppStorage("sidebarColumnWidth") private var sidebarWidth = 280.0
    @AppStorage("browserPaneHeight") private var browserHeight = 240.0
    @AppStorage("sourcesCollapsed") private var sourcesCollapsed = false
    @AppStorage("libraryThumbnailSize") private var thumbnailSize = 140.0
    @AppStorage("favoritesCollapsed") private var favoritesCollapsed = true
    #endif
    #if os(iOS)
    @State private var tab: Tab = .library
    private enum Tab { case library, browser, sources }
    #endif

    var body: some View {
        Group {
            #if os(macOS)
            // On Mac the player is a separate window; this scene is always the library.
            libraryShell
            #else
            if model.playerOccupiesWindow {
                if let asset = model.selectedAsset {
                    ViewerView(asset: asset)
                } else {
                    ZStack {
                        Color.black
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                    }
                }
            } else {
                libraryShell
            }
            #endif
        }
        .preferredColorScheme(.dark)
        .tint(ShelfTheme.accent)
        .background(ShelfTheme.canvas)
        .sheet(isPresented: $model.showAddSheet) {
            AddSourceView()
        }
        .confirmationDialog(
            removalTitle,
            isPresented: Binding(
                get: { model.sourcePendingRemoval != nil },
                set: { if $0 == false { model.sourcePendingRemoval = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移除", role: .destructive) {
                let id = model.sourcePendingRemoval
                model.sourcePendingRemoval = nil
                if let id {
                    Task { await model.removeSource(id) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只會從媒體庫移掉這個來源和已建立的索引、縮圖，不會刪除磁碟上的原始檔案。")
        }
        .alert(
            "分類名稱",
            isPresented: Binding(
                get: { model.categoryNamePrompt != nil },
                set: { _ in }
            )
        ) {
            TextField("名稱", text: $model.categoryDraft)
            Button("儲存") { Task { await model.commitCategoryName() } }
            Button("取消", role: .cancel) { model.categoryNamePrompt = nil }
        }
        .confirmationDialog(
            "刪除「\(model.categoryPendingDeletion?.name ?? "分類")」？",
            isPresented: Binding(
                get: { model.categoryPendingDeletion != nil },
                set: { if $0 == false { model.categoryPendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("刪除分類", role: .destructive) {
                let category = model.categoryPendingDeletion
                model.categoryPendingDeletion = nil
                if let category {
                    Task { await model.deleteFavoriteCategory(category) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("這個分類會消失。裡面的項目若沒有其他分類，會移到「未分類」。")
        }
    }

    #if os(macOS)
    private var favoritesListHeight: CGFloat {
        let rows = CGFloat(1 + model.favoriteCategories.count)
        return min(240, max(44, rows * 36))
    }

    private var favoritesBar: some View {
        HStack(spacing: 6) {
            Button {
                favoritesCollapsed.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: favoritesCollapsed ? "chevron.right" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .frame(width: 12)
                    Text("我的最愛")
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(ShelfTheme.secondaryText)
            .help(favoritesCollapsed ? "展開我的最愛" : "收合我的最愛")
            Button {
                favoritesCollapsed = false
                model.beginCreateCategory()
            } label: {
                Image(systemName: "plus")
                    .frame(width: 28, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(ShelfTheme.secondaryText)
            .accessibilityLabel("新增分類")
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(ShelfTheme.sidebar)
    }
    #endif

    private var removalTitle: String {
        let name = model.snapshot.sources.first { $0.id == model.sourcePendingRemoval }?.name ?? "來源"
        return "移除「\(name)」？"
    }

    @ViewBuilder
    private var libraryShell: some View {
        #if os(macOS)
        NavigationStack {
            HStack(spacing: 0) {
                if sourcesCollapsed == false {
                    VStack(spacing: 0) {
                        SourceSidebar(part: .sources)
                            .frame(minHeight: 80)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        RowResizeHandle(height: $browserHeight, range: 140...700, label: "調整檔案列表高度")
                        BrowserPane()
                            .frame(height: browserHeight)
                        if favoritesCollapsed == false {
                            SourceSidebar(part: .favorites, showsFavoriteHeader: false)
                                .frame(height: favoritesListHeight)
                        }
                        favoritesBar
                    }
                    .frame(width: sidebarWidth)
                    ColumnResizeHandle(width: $sidebarWidth, range: 220...520, label: "調整左側欄寬")
                }
                libraryAndViewer
            }
            .background(ShelfTheme.canvas)
            .toolbar {
                ToolbarItemGroup {
                    Button {
                        sourcesCollapsed.toggle()
                    } label: {
                        Label(sourcesCollapsed ? "顯示來源" : "收起來源", systemImage: sourcesCollapsed ? "sidebar.right" : "sidebar.left")
                            .labelStyle(.iconOnly)
                    }
                    .help(sourcesCollapsed ? "顯示來源" : "收起來源")
                    ThumbnailSizeBar(size: $thumbnailSize, showsChrome: false)
                        .frame(width: 168)
                    Button { Task { await model.connectSelected() } } label: {
                        Label("連線", systemImage: "link")
                            .labelStyle(.iconOnly)
                    }
                    .help("連線")
                    Button { Task { await model.scanSelected() } } label: {
                        Label("掃描", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .help("掃描來源：新增媒體並清除檔案已不在的項目")
                    Button { Task { await model.pruneMissingFromSelected() } } label: {
                        Label("清理失效", systemImage: "trash.slash")
                            .labelStyle(.iconOnly)
                    }
                    .help("清掉檔案已刪但仍留著的縮圖／索引")
                    .disabled(model.selectedSourceId == nil || model.isBusy)
                    Button { model.showAddSheet = true } label: {
                        Label("新增來源", systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .help("新增來源")
                    Button { model.requestRemoveSelectedSource() } label: {
                        Label("移除來源", systemImage: "minus")
                            .labelStyle(.iconOnly)
                    }
                    .help("移除來源")
                    .disabled(model.selectedSourceId == nil)
                }
            }
            .toolbarBackground(ShelfTheme.sidebar, for: .windowToolbar)
            .toolbarBackground(.visible, for: .windowToolbar)
        }
        .safeAreaInset(edge: .bottom) {
            StatusBar()
        }
        #else
        TabView(selection: $tab) {
            NavigationStack {
                LibraryGridView()
                    .navigationTitle("媒體庫")
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("掃描") { Task { await model.scanSelected() } }
                        }
                    }
            }
            .tabItem { Label("媒體庫", systemImage: "photo.on.rectangle") }
            .tag(Tab.library)

            NavigationStack {
                BrowserPane()
                    .navigationTitle("瀏覽")
            }
            .tabItem { Label("瀏覽", systemImage: "folder") }
            .tag(Tab.browser)

            NavigationStack {
                SourceSidebar()
                    .navigationTitle("來源")
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("移除") { model.requestRemoveSelectedSource() }
                                .disabled(model.selectedSourceId == nil)
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("新增") { model.showAddSheet = true }
                        }
                    }
            }
            .tabItem { Label("來源", systemImage: "externaldrive") }
            .tag(Tab.sources)
        }
        .safeAreaInset(edge: .bottom) {
            StatusBar()
        }
        #endif
    }
}

#if os(macOS)
private extension RootView {
    var libraryAndViewer: some View {
        VStack(spacing: 0) {
            thumbnailPaneBar
            if framekeep.libraryTool == .thumbnails {
                LibraryGridView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FramekeepWorkPane()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    var thumbnailPaneBar: some View {
        HStack(spacing: 8) {
            Picker("縮圖區", selection: toolSelection) {
                Text("縮圖").tag(LibraryTool.thumbnails)
                Text("下載").tag(LibraryTool.download)
                Text("擷取").tag(LibraryTool.capture)
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
            .labelsHidden()
            Spacer()
            if framekeep.isShowingToolSettings {
                Button("完成") {
                    framekeep.closeToolSettings()
                }
            } else if framekeep.libraryTool != .thumbnails {
                Button {
                    framekeep.showToolSettings()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .help("下載與擷取的儲存位置和格式")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ShelfTheme.sidebar)
    }

    var toolSelection: Binding<LibraryTool> {
        Binding(
            get: { framekeep.libraryTool },
            set: { tool in
                switch tool {
                case .thumbnails: framekeep.showThumbnails()
                case .download: framekeep.showDownloads()
                case .capture: framekeep.showCapture()
                }
            }
        )
    }
}
#endif

struct StatusBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let progress = model.busyProgress {
                ProgressView(value: min(max(progress, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(ShelfTheme.accent)
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
            }
            HStack {
                if model.isBusy, model.busyProgress == nil {
                    ProgressView()
                        .controlSize(.small)
                }
                Text(model.statusMessage)
                    .font(.caption)
                    .foregroundStyle(ShelfTheme.secondaryText)
                    .lineLimit(1)
                Spacer()
                Text("SMB 區網 · WebDAV 外出")
                    .font(.caption2)
                    .foregroundStyle(ShelfTheme.secondaryText.opacity(0.7))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
        .background(ShelfTheme.sidebar)
        .overlay(alignment: .top) {
            ShelfTheme.hairline.frame(height: 1)
        }
    }
}
