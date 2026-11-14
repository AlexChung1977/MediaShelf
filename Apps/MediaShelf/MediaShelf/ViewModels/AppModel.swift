import Foundation
import SwiftUI
import MediaShelfCore
#if os(macOS)
import AppKit
#endif

enum LibraryKindFilter: String, CaseIterable, Identifiable {
    case all
    case image
    case video

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .image: return "相片"
        case .video: return "影片"
        }
    }

    var mediaKind: MediaKind? {
        switch self {
        case .all: return nil
        case .image: return .image
        case .video: return .video
        }
    }
}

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
    @Published var kindFilter: LibraryKindFilter = .all
    /// Bumps as thumbnail files land, so visible cells load the new JPEGs.
    @Published var thumbnailPass = 0
    @Published var selectedAsset: MediaAsset?
    @Published var statusMessage: String = "準備中"
    @Published var isBusy = false
    @Published var showAddSheet = false
    @Published var sourcePendingRemoval: UUID?
    /// The window shows only the player. The thumbnail library stays hidden until this turns off.
    @Published var playerOccupiesWindow = false
    #if os(macOS)
    private var madeWindowFullScreen = false
    #endif

    let library: LibraryService
    let playback = PlaybackController()
    let stills = StillFrameStore()
    private var didBootstrap = false
    private var pendingOpenURLs: [URL] = []

    init(library: LibraryService? = nil) {
        if let library {
            self.library = library
        } else {
            let support = Self.defaultSupportDirectory()
            self.library = LibraryService(supportDirectory: support)
        }
        #if os(macOS)
        if Self.launchingWithFile {
            playerOccupiesWindow = true
        }
        #endif
    }

    #if os(macOS)
    /// True when Finder or a command-line path is opening a file, before the first frame.
    private static var launchingWithFile: Bool {
        if FinderOpenBridge.queued.isEmpty == false { return true }
        return ProcessInfo.processInfo.arguments.dropFirst().contains { argument in
            guard argument.hasPrefix("-") == false else { return false }
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: argument, isDirectory: &isDirectory)
                && isDirectory.boolValue == false
        }
    }
    #endif

    func bootstrap() async {
        isBusy = true
        defer { isBusy = false }
        do {
            try await library.bootstrap()
            if await library.snapshot().sources.isEmpty {
                try await library.installDemoSources()
            }
            let opened = pendingOpenURLs
            pendingOpenURLs.removeAll()
            didBootstrap = true
            if opened.isEmpty {
                await refresh()
                statusMessage = "正在產生縮圖…"
                await generateThumbnails()
                await refresh()
                let late = pendingOpenURLs
                pendingOpenURLs.removeAll()
                if late.isEmpty {
                    statusMessage = "就緒 · LAN 用 SMB，外出用 WebDAV"
                } else {
                    await openFiles(late)
                }
            } else {
                await openFiles(opened)
                Task { await self.generateThumbnails() }
            }
        } catch {
            didBootstrap = true
            if selectedAsset == nil { playerOccupiesWindow = false }
            statusMessage = error.localizedDescription
        }
    }

    func noteFinderOpen(_ urls: [URL]) {
        for url in urls {
            let path = url.standardizedFileURL.path
            guard pendingOpenURLs.contains(where: { $0.standardizedFileURL.path == path }) == false else { continue }
            pendingOpenURLs.append(url)
        }
        playerOccupiesWindow = true
        guard didBootstrap else { return }
        let batch = pendingOpenURLs
        pendingOpenURLs.removeAll()
        Task { await openFiles(batch) }
    }

    func openFiles(_ urls: [URL]) async {
        playback.stop()
        selectedAsset = nil
        playerOccupiesWindow = true
        statusMessage = "正在開啟…"
        var first: MediaAsset?
        for url in urls {
            guard let asset = try? await library.adoptFile(at: url) else { continue }
            if first == nil { first = asset }
        }
        guard let asset = first else {
            playerOccupiesWindow = false
            statusMessage = "沒有可播放的相片或影片"
            return
        }
        showingFavorites = false
        selectedSourceId = asset.sourceId
        let parent = (asset.relativePath as NSString).deletingLastPathComponent
        browserPath = parent == "." ? "" : parent
        if let required = kindFilter.mediaKind, asset.kind != required {
            kindFilter = .all
        }
        selectedAsset = asset
        playerOccupiesWindow = true
        statusMessage = "已開啟 \(asset.displayName)"
        await refresh()
        await reloadBrowser()
        selectedAsset = asset
        playerOccupiesWindow = true
    }

    func refresh() async {
        if showingFavorites == false, selectedSourceId == nil {
            selectedSourceId = await library.snapshot().sources.first?.id
        }
        let kind = kindFilter.mediaKind
        let prefix = folderPrefix
        var next = await library.snapshot(
            sourceId: showingFavorites ? nil : selectedSourceId,
            kind: showingFavorites ? nil : kind,
            pathPrefix: showingFavorites ? nil : prefix
        )
        if showingFavorites {
            next.assets = await library.favoriteAssets(categoryId: selectedFavoriteCategoryId, kind: kind)
        }
        snapshot = next
        favoriteCategories = await library.favoriteCategories()
        favoriteIDs = Set(await library.favoriteIDs())
        if let selectedFavoriteCategoryId,
           favoriteCategories.contains(where: { $0.id == selectedFavoriteCategoryId }) == false {
            self.selectedFavoriteCategoryId = nil
        }
        if playerOccupiesWindow == false,
           let selectedAsset,
           snapshot.assets.contains(where: { $0.id == selectedAsset.id }) == false {
            closeViewer()
        }
    }

    /// Empty browser path means the whole source. A chosen folder includes everything nested under it.
    private var folderPrefix: String? {
        browserPath.isEmpty ? nil : browserPath
    }

    /// What the thumbnail grid shows. Folder scope applies immediately, before the index snapshot catches up.
    var visibleAssets: [MediaAsset] {
        let assets = snapshot.assets
        guard showingFavorites == false, let prefix = folderPrefix else { return assets }
        return assets.filter { asset in
            asset.relativePath == prefix || asset.relativePath.hasPrefix(prefix + "/")
        }
    }

    func setKindFilter(_ filter: LibraryKindFilter) async {
        guard kindFilter != filter else { return }
        kindFilter = filter
        await refresh()
    }

    func generateThumbnails() async {
        let priority = snapshot.assets.map(\.id)
        await library.processThumbnails(priorityAssetIDs: priority) { [weak self] in
            await self?.noteThumbnailsUpdated()
        }
    }

    func noteThumbnailsUpdated() {
        thumbnailPass += 1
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
            await refresh()
            statusMessage = "正在產生縮圖…"
            await generateThumbnails()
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
            let entries = try await library.listDirectory(sourceId: id, path: browserPath)
            browserEntries = entries
            let added = try await library.importListedMedia(sourceId: id, entries: entries)
            await refresh()
            if added > 0 {
                statusMessage = "正在產生縮圖…"
                Task { await generateThumbnails() }
            }
        } catch {
            browserEntries = []
            statusMessage = error.localizedDescription
        }
    }

    func openBrowserEntry(_ entry: DirectoryEntry) async {
        if entry.isDirectory {
            browserPath = entry.path
            await reloadBrowser()
        } else {
            if visibleAssets.contains(where: { $0.relativePath == entry.path }) == false,
               let id = selectedSourceId {
                _ = try? await library.importListedMedia(sourceId: id, entries: [entry])
                await refresh()
            }
            selectedAsset = visibleAssets.first { $0.relativePath == entry.path }
                ?? snapshot.assets.first { $0.relativePath == entry.path }
        }
    }

    func pageViewer(by delta: Int) {
        guard let current = selectedAsset else { return }
        let items = visibleAssets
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
        await refresh()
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
