import Foundation
import SwiftUI
import MediaShelfCore
#if os(macOS)
import AppKit
#endif

enum CategoryNamePrompt: Identifiable, Equatable {
    case create(UUID?)
    case rename(UUID)

    var id: String {
        switch self {
        case .create(let assetId):
            return "create-\(assetId?.uuidString ?? "new")"
        case .rename(let id):
            return "rename-\(id.uuidString)"
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var snapshot = LibrarySnapshot()
    @Published var selectedSourceId: UUID?
    @Published var showingFavorites = false
    @Published var favoriteIDs: Set<UUID> = []
    @Published var favoriteCategories: [FavoriteCategory] = []
    @Published var selectedFavoriteCategoryId: UUID?
    @Published var categoryDraft = ""
    @Published var categoryNamePrompt: CategoryNamePrompt?
    @Published var categoryPendingDeletion: FavoriteCategory?
    @Published var browserPath: String = ""
    @Published var browserEntries: [DirectoryEntry] = []
    @Published var selectedAsset: MediaAsset?
    @Published var statusMessage: String = "準備中"
    @Published var isBusy = false
    @Published var showAddSheet = false
    @Published var sourcePendingRemoval: UUID?
    /// Video fills the window. The library columns stay hidden until this turns off.
    @Published var playerOccupiesWindow = false
    #if os(macOS)
    private var madeWindowFullScreen = false
    #endif

    let library: LibraryService
    let playback = PlaybackController()
    private var didBootstrap = false
    private var pendingOpenURLs: [URL] = []

    init(library: LibraryService? = nil) {
        if let library {
            self.library = library
        } else {
            let support = Self.defaultSupportDirectory()
            self.library = LibraryService(supportDirectory: support)
        }
    }

    func bootstrap() async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await library.bootstrap()
            if await library.snapshot().sources.isEmpty {
                try await library.installDemoSources()
            }
            await refresh()
            statusMessage = "正在產生縮圖…"
            await library.processThumbnails()
            await refresh()
            didBootstrap = true
            let opened = pendingOpenURLs
            pendingOpenURLs.removeAll()
            if opened.isEmpty {
                statusMessage = "就緒 · LAN 用 SMB，外出用 WebDAV"
            } else {
                await openFiles(opened)
            }
        } catch {
            didBootstrap = true
            statusMessage = error.localizedDescription
        }
    }

    func noteFinderOpen(_ urls: [URL]) {
        for url in urls {
            let path = url.standardizedFileURL.path
            guard pendingOpenURLs.contains(where: { $0.standardizedFileURL.path == path }) == false else { continue }
            pendingOpenURLs.append(url)
        }
        guard didBootstrap else { return }
        let batch = pendingOpenURLs
        pendingOpenURLs.removeAll()
        Task { await openFiles(batch) }
    }

    func openFiles(_ urls: [URL]) async {
        var first: MediaAsset?
        for url in urls {
            guard let asset = try? await library.adoptFile(at: url) else { continue }
            if first == nil { first = asset }
        }
        guard let asset = first else {
            statusMessage = "沒有可播放的相片或影片"
            return
        }
        showingFavorites = false
        selectedSourceId = asset.sourceId
        let parent = (asset.relativePath as NSString).deletingLastPathComponent
        browserPath = parent == "." ? "" : parent
        await refresh()
        await reloadBrowser()
        selectedAsset = asset
        statusMessage = "已開啟 \(asset.displayName)"
    }

    func refresh() async {
        var next = await library.snapshot(sourceId: showingFavorites ? nil : selectedSourceId)
        if showingFavorites {
            next.assets = await library.favoriteAssets(categoryId: selectedFavoriteCategoryId)
        }
        snapshot = next
        favoriteCategories = await library.favoriteCategories()
        favoriteIDs = Set(await library.favoriteIDs())
        if let selectedFavoriteCategoryId,
           favoriteCategories.contains(where: { $0.id == selectedFavoriteCategoryId }) == false {
            self.selectedFavoriteCategoryId = nil
        }
        if showingFavorites == false, selectedSourceId == nil {
            selectedSourceId = snapshot.sources.first?.id
        }
    }

    func selectSource(_ id: UUID?) async {
        showingFavorites = false
        selectedFavoriteCategoryId = nil
        selectedSourceId = id
        browserPath = ""
        selectedAsset = nil
        await refresh()
        await reloadBrowser()
    }

    var favoriteListTitle: String {
        if let selectedFavoriteCategoryId,
           let name = favoriteCategories.first(where: { $0.id == selectedFavoriteCategoryId })?.name {
            return name
        }
        return "我的最愛"
    }

    func showFavorites(categoryId: UUID? = nil) async {
        showingFavorites = true
        selectedFavoriteCategoryId = categoryId
        selectedAsset = nil
        browserPath = ""
        browserEntries = []
        await refresh()
    }

    func beginCreateCategory(adding asset: MediaAsset? = nil) {
        categoryDraft = ""
        categoryNamePrompt = .create(asset?.id)
    }

    func beginRenameCategory(_ category: FavoriteCategory) {
        categoryDraft = category.name
        categoryNamePrompt = .rename(category.id)
    }

    func commitCategoryName() async {
        let name = categoryDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = categoryNamePrompt
        categoryNamePrompt = nil
        guard let prompt, name.isEmpty == false else { return }
        do {
            switch prompt {
            case .create(let assetId):
                guard let category = try await library.addFavoriteCategory(name: name) else { return }
                if let assetId {
                    _ = try await library.setFavoriteMembership(assetId: assetId, categoryId: category.id, included: true)
                    statusMessage = "已加入「\(category.name)」"
                } else {
                    statusMessage = "已新增分類「\(category.name)」"
                }
            case .rename(let id):
                try await library.renameFavoriteCategory(id: id, name: name)
                statusMessage = "已重新命名分類"
            }
            await refresh()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func deleteFavoriteCategory(_ category: FavoriteCategory) async {
        do {
            try await library.deleteFavoriteCategory(id: category.id)
            if selectedFavoriteCategoryId == category.id {
                selectedFavoriteCategoryId = nil
            }
            statusMessage = "已刪除分類「\(category.name)」"
            await refresh()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func toggleFavorite(_ asset: MediaAsset) async {
        do {
            let adding = favoriteIDs.contains(asset.id) == false
            let target = adding && showingFavorites ? selectedFavoriteCategoryId : nil
            let isFavorite = try await library.toggleFavorite(assetId: asset.id, categoryId: target)
            if isFavorite {
                statusMessage = target == nil ? "已加入我的最愛" : "已加入「\(favoriteListTitle)」"
            } else {
                statusMessage = "已移出我的最愛"
            }
            await refresh()
            if showingFavorites, selectedAsset?.id == asset.id, isFavorite == false {
                selectedAsset = nil
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func setFavoriteMembership(_ asset: MediaAsset, categoryId: UUID, included: Bool) async {
        do {
            _ = try await library.setFavoriteMembership(assetId: asset.id, categoryId: categoryId, included: included)
            let name = favoriteCategories.first { $0.id == categoryId }?.name ?? "分類"
            statusMessage = included ? "已加入「\(name)」" : "已移出「\(name)」"
            await refresh()
            if showingFavorites, selectedAsset?.id == asset.id, favoriteIDs.contains(asset.id) == false {
                selectedAsset = nil
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func removeFavoriteFromCurrentList(_ asset: MediaAsset) async {
        if let selectedFavoriteCategoryId {
            await setFavoriteMembership(asset, categoryId: selectedFavoriteCategoryId, included: false)
        } else {
            await toggleFavorite(asset)
        }
    }

    func requestRemoveSelectedSource() {
        sourcePendingRemoval = selectedSourceId
    }

    func removeSource(_ id: UUID) async {
        isBusy = true
        defer { isBusy = false }
        if selectedAsset?.sourceId == id {
            closeViewer()
        }
        do {
            let name = snapshot.sources.first { $0.id == id }?.name ?? "來源"
            try await library.removeSource(id: id)
            if selectedSourceId == id {
                selectedSourceId = nil
                browserPath = ""
                browserEntries = []
            }
            await refresh()
            await reloadBrowser()
            statusMessage = "已移除「\(name)」"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func connectSelected() async {
        guard let id = selectedSourceId else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await library.connect(sourceId: id)
            statusMessage = "已連線"
            await refresh()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func scanSelected() async {
        guard let id = selectedSourceId else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            statusMessage = "掃描中…"
            let progress = try await library.scan(sourceId: id)
            await library.processThumbnails()
            await refresh()
            statusMessage = "掃描完成 · \(progress.discoveredAssets) 筆新媒體 · 共掃 \(progress.scannedFiles) 項"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func reloadBrowser() async {
        guard showingFavorites == false else {
            browserEntries = []
            return
        }
        guard let id = selectedSourceId else {
            browserEntries = []
            return
        }
        do {
            browserEntries = try await library.listDirectory(sourceId: id, path: browserPath)
        } catch {
            browserEntries = []
            statusMessage = error.localizedDescription
        }
    }

    func openBrowserEntry(_ entry: DirectoryEntry) async {
        if entry.isDirectory {
            browserPath = entry.path
            await reloadBrowser()
        } else if let asset = snapshot.assets.first(where: { $0.relativePath == entry.path }) {
            selectedAsset = asset
        }
    }

    func pageViewer(by delta: Int) {
        guard let current = selectedAsset else { return }
        let items = snapshot.assets
        guard let index = items.firstIndex(where: { $0.id == current.id }) else { return }
        let next = index + delta
        guard items.indices.contains(next) else { return }
        selectedAsset = items[next]
    }

    func closeViewer() {
        playback.stop()
        let leaveFullScreen = playerOccupiesWindow
        playerOccupiesWindow = false
        selectedAsset = nil
        if leaveFullScreen {
            leaveWindowFullScreenIfNeeded()
        }
    }

    func togglePlayerFullScreen() {
        if playerOccupiesWindow {
            exitPlayerFullScreen()
        } else {
            enterPlayerFullScreen()
        }
    }

    func enterPlayerFullScreen() {
        guard let kind = selectedAsset?.kind, kind == .video || kind == .image else { return }
        playerOccupiesWindow = true
        #if os(macOS)
        DispatchQueue.main.async {
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
            if window.styleMask.contains(.fullScreen) == false {
                self.madeWindowFullScreen = true
                window.toggleFullScreen(nil)
            }
        }
        #endif
    }

    func exitPlayerFullScreen() {
        playerOccupiesWindow = false
        leaveWindowFullScreenIfNeeded()
    }

    private func leaveWindowFullScreenIfNeeded() {
        #if os(macOS)
        guard madeWindowFullScreen else { return }
        madeWindowFullScreen = false
        DispatchQueue.main.async {
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
                  window.styleMask.contains(.fullScreen) else { return }
            window.toggleFullScreen(nil)
        }
        #endif
    }

    func goUpBrowser() async {
        guard browserPath.isEmpty == false else { return }
        browserPath = (browserPath as NSString).deletingLastPathComponent
        if browserPath == "." { browserPath = "" }
        await reloadBrowser()
    }

    func addSource(
        name: String,
        kind: SourceKind,
        rootURI: String,
        username: String,
        password: String
    ) async {
        isBusy = true
        defer { isBusy = false }
        do {
            let source = try await library.addSource(
                name: name,
                kind: kind,
                rootURI: rootURI,
                username: username.isEmpty ? nil : username,
                password: password.isEmpty ? nil : password
            )
            showAddSheet = false
            await selectSource(source.id)
            statusMessage = "已新增來源 \(name)"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private static func defaultSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MediaShelf", isDirectory: true)
    }
}
