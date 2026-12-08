import Foundation
import SwiftUI
import MediaShelfCore
#if os(macOS)
import AppKit
import FramekeepKit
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
    @Published var kindFilter: LibraryKindFilter = .video
    @Published var selectedAsset: MediaAsset?
    @Published var isSelecting = false
    @Published var selectedAssetIDs: Set<UUID> = []
    @Published var confirmTrashSelection = false
    @Published var statusMessage: String = "準備中"
    @Published var isBusy = false
    /// When set (0...1), StatusBar shows a determinate progress bar (e.g. multi-file move).
    @Published var busyProgress: Double?
    /// Guards late progress callbacks from overwriting the final "已移動" status.
    private var moveInFlight = false
    @Published var showAddSheet = false
    @Published var sourcePendingRemoval: UUID?
    /// Legacy single-window fullscreen player (iOS / fallback). On macOS the player is a separate window.
    @Published var playerOccupiesWindow = false
    /// Finder / drag-open session: closing the player quits instead of revealing the library.
    @Published var standalonePlayerSession = false
    @Published var playerWindowFullScreen = false
    /// When the player last asked AppKit to toggle full screen (used to debounce top-bar double-clicks).
    var lastPlayerFullScreenToggle = Date.distantPast
    #if os(macOS)
    private var madeWindowFullScreen = false
    private var isClosingViewer = false
    /// The folder listing for the source currently on screen; replaced when another source is chosen.
    private var browserReloadTask: Task<Void, Never>?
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
            standalonePlayerSession = true
            playerOccupiesWindow = true
        }
        // Leaves a stack sample in ~/Library/Logs/MediaShelf whenever the UI freezes.
        HangRecorder.shared.start()
        // Deferred index saves are written on quit so thumbnail progress isn't lost.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [library = self.library] _ in
            HangRecorder.shared.noteNow("app will terminate")
            let done = DispatchSemaphore(value: 0)
            Task {
                await library.flushIndex()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 2)
        }
        NotificationCenter.default.addObserver(
            forName: .framekeepTrimDidSave,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let url = note.object as? URL
            Task { @MainActor in
                guard let self else { return }
                if let url {
                    await self.playTrimmedFile(url)
                } else {
                    await self.reloadBrowser(importNewMedia: true)
                }
            }
        }
        #endif
    }

    #if os(macOS)
    /// True when Finder or a command-line path is opening a file, before the first frame.
    private static var launchingWithFile: Bool {
        if FinderOpenBridge.preferPlayerOnly { return true }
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
        #if os(macOS)
        if FinderOpenBridge.preferPlayerOnly {
            standalonePlayerSession = true
            FinderOpenBridge.hideLibraryWindows()
        }
        #endif
        guard didBootstrap == false else {
            // Second window (player/library) may call launch setup again.
            let late = pendingOpenURLs
            if late.isEmpty == false {
                pendingOpenURLs.removeAll()
                await openFiles(late)
            }
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await library.bootstrap()
            let opened = pendingOpenURLs
            pendingOpenURLs.removeAll()
            didBootstrap = true
            if opened.isEmpty {
                #if os(macOS)
                if FinderOpenBridge.preferPlayerOnly {
                    // Finder-only session: skip library warm-up until the user opens the app normally.
                    statusMessage = "正在開啟…"
                    return
                }
                #endif
                await refresh()
                statusMessage = "正在連線…"
                await connectNetworkSources()
                await reloadBrowser()
                if await library.hasPendingThumbnails() { statusMessage = "正在產生縮圖…" }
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
                Task { await self.connectNetworkSources() }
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
        beginStandalonePlayerIfNeeded()
        guard didBootstrap else { return }
        let batch = pendingOpenURLs
        pendingOpenURLs.removeAll()
        Task { await openFiles(batch) }
    }

    /// After Framekeep trim finishes: index the saved file and open it in the player.
    /// Keeps the library session (does not switch into Finder-only player mode).
    func playTrimmedFile(_ url: URL) async {
        playback.stop()
        statusMessage = "正在開啟剪接結果…"
        do {
            let asset = try await library.adoptFile(at: url)
            showingFavorites = false
            selectedSourceId = asset.sourceId
            let parent = (asset.relativePath as NSString).deletingLastPathComponent
            browserPath = parent == "." ? "" : parent
            if let required = kindFilter.mediaKind, asset.kind != required {
                kindFilter = asset.kind == .video ? .video : .all
            }
            presentPlayer(asset)
            statusMessage = "剪接完成 · \(asset.displayName)"
            await refresh()
            await reloadBrowser(importNewMedia: true)
            // Reload can race the player window; put the new clip back on screen.
            presentPlayer(asset)
            #if os(macOS)
            PlayerWindowBridge.bringToFront()
            #endif
        } catch {
            statusMessage = error.localizedDescription
            await reloadBrowser(importNewMedia: true)
        }
    }

    func openFiles(_ urls: [URL]) async {
        playback.stop()
        beginStandalonePlayerIfNeeded()
        statusMessage = "正在開啟…"
        #if os(macOS)
        // Show the player shell immediately so hiding the library cannot quit the app.
        if selectedAsset == nil {
            playerOccupiesWindow = true
            PlayerWindowBridge.open()
            FinderOpenBridge.hideLibraryWindows()
        }
        #endif
        var first: MediaAsset?
        for url in urls {
            guard let asset = try? await library.adoptFile(at: url) else { continue }
            if first == nil { first = asset }
        }
        guard let asset = first else {
            statusMessage = "沒有可播放的相片或影片"
            #if os(macOS)
            if standalonePlayerSession {
                // Keep the player window with the error; user closes it to quit.
                return
            }
            #endif
            endPlayerPresentation()
            return
        }
        showingFavorites = false
        selectedSourceId = asset.sourceId
        let parent = (asset.relativePath as NSString).deletingLastPathComponent
        browserPath = parent == "." ? "" : parent
        if let required = kindFilter.mediaKind, asset.kind != required {
            kindFilter = .all
        }
        presentPlayer(asset)
        statusMessage = "已開啟 \(asset.displayName)"
        // Keep Finder sessions on the player; library refresh can resurrect the thumbnail window.
        if standalonePlayerSession == false {
            await refresh()
            await reloadBrowser()
            presentPlayer(asset)
        }
        #if os(macOS)
        FinderOpenBridge.hideLibraryWindows()
        FinderOpenBridge.scheduleLibrarySuppression()
        #endif
    }

    /// Thumbnail click. Items whose file has gone are removed from the library, and the player
    /// opens the next item that still exists (the one before it when nothing follows).
    func openFromGrid(_ asset: MediaAsset) async {
        let items = visibleAssets
        guard let start = items.firstIndex(where: { $0.id == asset.id }) else {
            presentPlayer(asset)
            return
        }
        let order = [asset] + Array(items[(start + 1)...]) + Array(items[..<start].reversed())
        var removedNames: [String] = []
        for candidate in order {
            // Unknown means the source can't be checked right now: open it and let the player report.
            if await library.fileStatus(of: candidate) == .missing {
                do {
                    try await library.removeAssetFromLibrary(id: candidate.id)
                    removedNames.append(candidate.displayName)
                } catch {
                    statusMessage = error.localizedDescription
                }
                continue
            }
            presentPlayer(candidate)
            break
        }
        await refresh()
        noteThumbnailsUpdated()
        if removedNames.isEmpty == false {
            statusMessage = removedNames.count == 1
                ? "檔案已不存在，已從媒體庫移除：\(removedNames[0])"
                : "已移除 \(removedNames.count) 個不存在的檔案"
        }
    }

    /// Opens the selected item in the player window (macOS) or occupies the main window (iOS).
    func presentPlayer(_ asset: MediaAsset) {
        selectedAsset = asset
        playerOccupiesWindow = true
        #if os(macOS)
        HangRecorder.shared.note("player open \(asset.kind) \(asset.displayName)")
        isClosingViewer = false
        PlayerWindowBridge.open()
        if standalonePlayerSession || FinderOpenBridge.preferPlayerOnly {
            FinderOpenBridge.hideLibraryWindows()
            FinderOpenBridge.scheduleLibrarySuppression()
        }
        #endif
    }

    /// Switch the open player to another item without re-issuing openWindow (avoids SwiftUI crash).
    private func replaceOpenPlayer(with asset: MediaAsset) {
        selectedAsset = asset
        playerOccupiesWindow = true
        #if os(macOS)
        HangRecorder.shared.note("player replace \(asset.kind) \(asset.displayName)")
        isClosingViewer = false
        #endif
    }

    private func beginStandalonePlayerIfNeeded() {
        #if os(macOS)
        FinderOpenBridge.preferPlayerOnly = true
        standalonePlayerSession = true
        playerOccupiesWindow = true
        FinderOpenBridge.hideLibraryWindows()
        FinderOpenBridge.scheduleLibrarySuppression()
        #else
        playerOccupiesWindow = true
        #endif
    }

    private func endPlayerPresentation() {
        selectedAsset = nil
        playerOccupiesWindow = false
        #if os(macOS)
        PlayerWindowBridge.close()
        // Hide any leftover player WindowGroup instance so source switches cannot resurrect it.
        for window in NSApp.windows where Self.isPlayerNSWindow(window) {
            window.orderOut(nil)
        }        #endif
    }

    #if os(macOS)
    private static func isPlayerNSWindow(_ window: NSWindow) -> Bool {
        let id = window.identifier?.rawValue ?? ""
        return id.contains("player") || window.title == "播放"
    }
    #endif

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
        let blankKey = "mediashelf.requeueBlankPosters.v1"
        if UserDefaults.standard.bool(forKey: blankKey) == false {
            let cleared = await library.requeueBlankVideoPosters()
            UserDefaults.standard.set(true, forKey: blankKey)
            if cleared > 0 {
                statusMessage = "正在重做空白縮圖…"
            }
        }
        let priority = snapshot.assets.map(\.id)
        await library.processThumbnails(priorityAssetIDs: priority) { [weak self] updated in
            await self?.noteThumbnailsUpdated(updated)
        }
    }

    /// Tells visible cells that posters changed. With ids, only those cells reload (and their cached
    /// image is dropped); without, cells that still have no poster look again.
    /// Not a published property: that would re-render every cell on every batch.
    func noteThumbnailsUpdated(_ assetIDs: [UUID]? = nil) {
        if let assetIDs {
            for id in assetIDs { ThumbnailImageLoader.shared.invalidate(assetID: id) }
        }
        NotificationCenter.default.post(
            name: .mediaShelfThumbnailsUpdated,
            object: nil,
            userInfo: assetIDs.map { ["ids": Set($0)] }
        )
    }

    func beginSelecting() {
        isSelecting = true
        selectedAssetIDs = []
        if selectedAsset != nil {
            closeViewer()
        }
    }

    func cancelSelecting() {
        isSelecting = false
        selectedAssetIDs = []
        confirmTrashSelection = false
    }

    func toggleAssetSelection(_ asset: MediaAsset) {
        if selectedAssetIDs.contains(asset.id) {
            selectedAssetIDs.remove(asset.id)
        } else {
            selectedAssetIDs.insert(asset.id)
        }
    }

    func selectAllVisible() {
        selectedAssetIDs = Set(visibleAssets.map(\.id))
    }

    func trashSelectedAssets() async {
        let ids = Array(selectedAssetIDs)
        await trashAssets(ids: ids)
        cancelSelecting()
    }

    func trashAssets(ids: [UUID]) async {
        guard ids.isEmpty == false else { return }
        isBusy = true
        defer { isBusy = false }
        // Drop from the grid immediately so stale posters cannot linger while NAS I/O runs.
        dropAssetsFromSnapshot(ids: Set(ids))
        if let selected = selectedAsset, ids.contains(selected.id) {
            playback.stop()
            closeViewer()
        }
        do {
            let count = try await library.trashAssets(ids)
            await refresh()
            await reloadBrowser(importNewMedia: false)
            noteThumbnailsUpdated()
            statusMessage = "已刪除 \(count) 項"
        } catch {
            await refresh()
            statusMessage = error.localizedDescription
        }
    }

    /// Deletes the open item after the player confirmation dialog.
    func trashCurrentAsset() async {
        guard let current = selectedAsset else { return }
        let name = current.displayName
        let id = current.id
        let items = visibleAssets
        let nextAsset: MediaAsset? = {
            guard let index = items.firstIndex(where: { $0.id == current.id }) else { return nil }
            if items.indices.contains(index + 1) { return items[index + 1] }
            if items.indices.contains(index - 1) { return items[index - 1] }
            return nil
        }()
        isBusy = true
        defer { isBusy = false }
        statusMessage = "正在刪除…"

        // Release the open file first — deleting a file AVPlayer still holds fails on disk.
        playback.stop()
        #if os(macOS)
        leaveWindowFullScreenIfNeeded()
        #endif
        dropAssetsFromSnapshot(ids: [id])
        if let nextAsset {
            replaceOpenPlayer(with: nextAsset)
        } else {
            selectedAsset = nil
            playerOccupiesWindow = true
        }
        try? await Task.sleep(for: .milliseconds(500))

        do {
            _ = try await library.trashAssets([id])
            await refresh()
            // Do not re-import: NAS listings can briefly still show a just-deleted file.
            await reloadBrowser(importNewMedia: false)
            noteThumbnailsUpdated()
            statusMessage = "已刪除 · \(name)"
            if nextAsset == nil || visibleAssets.contains(where: { $0.id == nextAsset?.id }) == false {
                DispatchQueue.main.async { [weak self] in
                    self?.closeViewer()
                }
            }
        } catch {
            await refresh()
            statusMessage = "刪除失敗：\(error.localizedDescription)"
            // Put the failed item back on screen if we had cleared the viewer.
            if selectedAsset == nil,
               let restored = snapshot.assets.first(where: { $0.id == id })
                ?? visibleAssets.first(where: { $0.id == id })
            {
                presentPlayer(restored)
            }
        }
    }

    private func dropAssetsFromSnapshot(ids: Set<UUID>) {
        guard ids.isEmpty == false else { return }
        var next = snapshot
        next.assets.removeAll { ids.contains($0.id) }
        snapshot = next
        selectedAssetIDs.subtract(ids)
        favoriteIDs.subtract(ids)
        noteThumbnailsUpdated()
    }

    func moveSelectedAssets(to destination: URL) async {
        let ids = Array(selectedAssetIDs)
        await moveAssets(ids: ids, to: destination)
        cancelSelecting()
    }

    /// Moves the open player item. Releases the file first so SMB/NAS moves succeed.
    func moveCurrentAsset(to destination: URL) async {
        guard let current = selectedAsset else { return }
        await moveAssets(ids: [current.id], to: destination)
    }

    func moveAssets(ids: [UUID], to destination: URL) async {
        guard ids.isEmpty == false else { return }
        isBusy = true
        busyProgress = 0
        defer {
            isBusy = false
            busyProgress = nil
        }

        let total = ids.count
        let folderName = destination.lastPathComponent
        let movingCurrent = selectedAsset.map { ids.contains($0.id) } ?? false
        let currentName = selectedAsset?.displayName
        let nextAsset: MediaAsset? = {
            guard movingCurrent, let current = selectedAsset else { return nil }
            let items = visibleAssets
            guard let index = items.firstIndex(where: { $0.id == current.id }) else { return nil }
            if items.indices.contains(index + 1) { return items[index + 1] }
            if items.indices.contains(index - 1) { return items[index - 1] }
            return nil
        }()

        statusMessage = "正在準備移動 \(total) 個檔案 → \(folderName)"
        if movingCurrent {
            // Release the open file first — moving a file AVPlayer still holds fails on disk.
            playback.stop()
            #if os(macOS)
            leaveWindowFullScreenIfNeeded()
            #endif
            if let nextAsset {
                // Do not call presentPlayer/openWindow here — that crashes SwiftUI when a
                // second WindowGroup router also handles the same open notification.
                replaceOpenPlayer(with: nextAsset)
            } else {
                selectedAsset = nil
                playerOccupiesWindow = true
            }
            try? await Task.sleep(for: .milliseconds(500))
        }

        // Hide moved items in the current grid up front (refresh brings back if still in-scope).
        dropAssetsFromSnapshot(ids: Set(ids))

        moveInFlight = true
        defer { moveInFlight = false }
        do {
            let count = try await library.moveAssets(ids, to: destination) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.moveInFlight else { return }
                    self.busyProgress = progress.fraction
                    self.statusMessage = Self.moveStatusText(progress, folderName: folderName)
                }
            }
            moveInFlight = false
            await refresh()
            await reloadBrowser(importNewMedia: false)
            noteThumbnailsUpdated()
            busyProgress = 1
            if let currentName, movingCurrent, count == 1 {
                statusMessage = "已移動 · \(currentName) → \(folderName)"
            } else {
                statusMessage = "已移動 \(count)/\(total) → \(folderName)"
            }
            if movingCurrent {
                if nextAsset == nil || visibleAssets.contains(where: { $0.id == nextAsset?.id }) == false {
                    // Defer dismiss so it does not race the grid refresh transaction.
                    DispatchQueue.main.async { [weak self] in
                        self?.closeViewer()
                    }
                }
            }
        } catch {
            await refresh()
            statusMessage = "移動失敗：\(error.localizedDescription)"
            if movingCurrent,
               selectedAsset == nil,
               let restored = snapshot.assets.first(where: { ids.contains($0.id) })
            {
                presentPlayer(restored)
            }
        }
    }

    /// Byte-level status line, e.g. `移動 2/5 · 35% · 1.2 GB / 3.4 GB · 45 MB/s · 剩 1 分 20 秒 · 檔名`.
    private static func moveStatusText(_ progress: MoveProgress, folderName: String) -> String {
        let percent = Int((progress.fraction * 100).rounded())
        var parts: [String] = []
        let shownIndex = min(progress.completedFiles + 1, max(progress.totalFiles, 1))
        parts.append("正在移動 \(shownIndex)/\(progress.totalFiles)")
        parts.append("\(percent)%")
        if progress.bytesTotal > 0 {
            let done = ByteCountFormatter.string(fromByteCount: progress.bytesDone, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: progress.bytesTotal, countStyle: .file)
            parts.append("\(done) / \(total)")
        }
        if progress.bytesPerSecond > 1 {
            let speed = ByteCountFormatter.string(fromByteCount: Int64(progress.bytesPerSecond), countStyle: .file)
            parts.append("\(speed)/秒")
        }
        if let remaining = progress.secondsRemaining {
            parts.append("剩 \(durationText(remaining))")
        }
        if progress.currentFileName.isEmpty == false {
            parts.append("\(progress.currentFileName) → \(folderName)")
        } else {
            parts.append("→ \(folderName)")
        }
        return parts.joined(separator: " · ")
    }

    private static func durationText(_ seconds: Double) -> String {
        let total = max(Int(seconds.rounded(.up)), 1)
        if total < 60 { return "\(total) 秒" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return "\(hours) 小時 \(minutes) 分" }
        if minutes >= 10 { return "\(minutes) 分" }
        return "\(minutes) 分 \(secs) 秒"
    }

    /// Clicking the source that is already selected: go back to its root and reload the listing.
    func reloadSelectedSource() async {
        guard showingFavorites == false, selectedSourceId != nil else { return }
        browserPath = ""
        await reloadBrowser()
    }

    /// Records the sidebar choice immediately. The sidebar's List reads this value while it
    /// re-renders, so an update that waits for a Task lets the row snap back to the old source.
    func setSourceSelection(_ id: UUID?) {
        showingFavorites = false
        selectedFavoriteCategoryId = nil
        selectedSourceId = id
        browserPath = ""
    }

    func selectSource(_ id: UUID?) async {
        showingFavorites = false
        selectedFavoriteCategoryId = nil
        selectedSourceId = id
        browserPath = ""
        if selectedAsset != nil || playerOccupiesWindow {
            closeViewer()
        } else {
            selectedAsset = nil
            playerOccupiesWindow = false
        }
        let started = Date()
        await refresh()
        let refreshed = Date()
        // A newer source choice supersedes an unfinished folder listing for the old one.
        browserReloadTask?.cancel()
        let reload = Task { await reloadBrowser() }
        browserReloadTask = reload
        await reload.value
        #if os(macOS)
        HangRecorder.shared.note(String(
            format: "source switch done: refresh %.2fs, folder listing %.2fs, %d items",
            refreshed.timeIntervalSince(started),
            Date().timeIntervalSince(refreshed),
            snapshot.assets.count
        ))
        #endif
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
        browserPath = ""
        browserEntries = []
        // Switching favorite lists should not keep a previous video playing.
        if selectedAsset != nil {
            closeViewer()
        }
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

    func moveSources(ids: [UUID]) {
        let lookup = Dictionary(uniqueKeysWithValues: snapshot.sources.map { ($0.id, $0) })
        var ordered = ids.compactMap { lookup[$0] }
        let kept = Set(ordered.map(\.id))
        ordered.append(contentsOf: snapshot.sources.filter { kept.contains($0.id) == false })
        snapshot.sources = ordered
        let saved = ordered.map(\.id)
        Task {
            try? await library.reorderSources(saved)
        }
    }

    func moveSources(from offsets: IndexSet, to destination: Int) {
        var sources = snapshot.sources
        sources.move(fromOffsets: offsets, toOffset: destination)
        moveSources(ids: sources.map(\.id))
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

    /// SMB、WebDAV，以及掛在 /Volumes 的 NAS 資料夾，啟動時先掛載再連線。
    func connectNetworkSources() async {
        let sources = await library.snapshot().sources.filter(Self.shouldAutoConnect)
        #if os(macOS)
        let roots = sources.compactMap { Self.volumeRoot(for: $0) }
        if roots.isEmpty == false {
            statusMessage = "正在掛載 NAS…"
            let results = await NASVolumeMount.shared.ensureMounted(roots: roots, force: false)
            let missing = results.filter { $0.value == false }.map(\.key).sorted()
            if missing.isEmpty == false {
                statusMessage = "尚未掛上：\(missing.joined(separator: ", "))。可在 Finder 連線伺服器，或等登入項目自動掛載。"
            }
        }
        #endif
        // Mounting already ran above for every share; the library connect is throttled, so a NAS
        // that is away costs at most one attempt per retry interval.
        for source in sources {
            try? await library.connect(sourceId: source.id)
        }
        await refresh()
    }

    /// `force` is only for the user's 連線 button; background callers respect the retry interval.
    private func prepareVolumeIfNeeded(_ source: MediaSourceConfig, force: Bool = false) async {
        #if os(macOS)
        guard let mountPath = Self.volumeRoot(for: source) else { return }
        let mounted = await NASVolumeMount.shared.ensureMounted(rootPath: mountPath, force: force)
        if mounted == false {
            let share = mountPath.split(separator: "/").dropFirst().first.map(String.init) ?? mountPath
            statusMessage = "還沒看到 \(share)。請確認 NAS / PN40 已開機，或用 Finder「前往 → 連線伺服器」掛載。"
        }
        #endif
    }

    #if os(macOS)
    private static func volumeRoot(for source: MediaSourceConfig) -> String? {
        switch source.kind {
        case .localFolder:
            return source.rootURI.hasPrefix("/Volumes/") ? source.rootURI : nil
        case .smb:
            guard let location = try? SMBLocation.parse(uri: source.rootURI),
                  location.host.lowercased() != "nas.local"
            else { return nil }
            return "/Volumes/\(location.share)"
        case .webdav:
            return nil
        }
    }
    #endif

    private static func shouldAutoConnect(_ source: MediaSourceConfig) -> Bool {
        switch source.kind {
        case .smb, .webdav:
            return true
        case .localFolder:
            return source.rootURI.hasPrefix("/Volumes/")
        }
    }

    func connectSelected() async {
        guard let id = selectedSourceId else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            if let source = snapshot.sources.first(where: { $0.id == id }) {
                await prepareVolumeIfNeeded(source, force: true)
                if source.kind == .localFolder {
                    let path = source.rootURI.hasPrefix("file:")
                        ? (URL(string: source.rootURI)?.path ?? source.rootURI)
                        : source.rootURI
                    if FileManager.default.fileExists(atPath: path) == false {
                        statusMessage = "找不到「\(source.name)」：\(path)。請先在 Finder 掛載對應磁碟。"
                        await refresh()
                        return
                    }
                }
            }
            try await library.connect(sourceId: id, force: true)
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
            let progress = try await library.scan(sourceId: id, forceReconnect: true)
            await refresh()
            noteThumbnailsUpdated()
            if await library.hasPendingThumbnails() { statusMessage = "正在產生縮圖…" }
            await generateThumbnails()
            var parts: [String] = ["共掃 \(progress.scannedFiles) 項"]
            if progress.discoveredAssets > 0 {
                parts.append("新增 \(progress.discoveredAssets)")
            }
            if progress.removedAssets > 0 {
                parts.append("清除失效 \(progress.removedAssets)")
            }
            statusMessage = "掃描完成 · " + parts.joined(separator: " · ")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Removes index rows / posters for files that are already gone on disk.
    func pruneMissingFromSelected() async {
        guard let id = selectedSourceId else {
            statusMessage = "請先選一個來源"
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            statusMessage = "正在清理失效項目…"
            let removed = try await library.pruneMissingAssets(sourceId: id)
            await refresh()
            noteThumbnailsUpdated()
            if removed == 0 {
                statusMessage = "沒有失效項目"
            } else {
                statusMessage = "已清除 \(removed) 筆失效項目（檔案已不在）"
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func reloadBrowser(importNewMedia: Bool = true) async {
        guard showingFavorites == false else {
            browserEntries = []
            return
        }
        guard let id = selectedSourceId else {
            browserEntries = []
            return
        }
        let path = browserPath
        do {
            let entries = try await library.listDirectory(sourceId: id, path: path)
            // The user may have switched sources while a slow NAS was still answering;
            // don't let the stale listing overwrite the current one.
            guard selectedSourceId == id, browserPath == path, showingFavorites == false else { return }
            browserEntries = entries
            if importNewMedia {
                let added = try await library.importListedMedia(sourceId: id, entries: entries)
                await refresh()
                if added > 0 {
                    statusMessage = "正在產生縮圖…"
                    Task { await generateThumbnails() }
                }
            } else {
                await refresh()
            }
        } catch {
            guard selectedSourceId == id, browserPath == path else { return }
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
            if let asset = visibleAssets.first(where: { $0.relativePath == entry.path })
                ?? snapshot.assets.first(where: { $0.relativePath == entry.path })
            {
                presentPlayer(asset)
            }
        }
    }

    func pageViewer(by delta: Int) {
        guard let current = selectedAsset else { return }
        let items = visibleAssets
        guard let index = items.firstIndex(where: { $0.id == current.id }) else { return }
        let next = index + delta
        guard items.indices.contains(next) else { return }
        presentPlayer(items[next])
    }

    /// - Parameter quitIfStandalone: 從 Finder 直接開影片（只有播放器）時，關閉播放器預設會一併結束程式；
    ///   交給剪接軟體時傳 false，避免 MediaShelf 看起來像當掉。
    func closeViewer(quitIfStandalone: Bool = true) {
        playback.stop()
        #if os(macOS)
        guard isClosingViewer == false else { return }
        HangRecorder.shared.note("player close (standalone=\(standalonePlayerSession), quitIfStandalone=\(quitIfStandalone))")
        isClosingViewer = true
        leaveWindowFullScreenIfNeeded()
        let wasStandalone = standalonePlayerSession || FinderOpenBridge.preferPlayerOnly
        let quitAfterClose = standalonePlayerSession && quitIfStandalone
        standalonePlayerSession = false
        playerWindowFullScreen = false
        if wasStandalone && quitIfStandalone == false {
            // 結束「只有播放器」模式：否則播放器視窗一被隱藏，PlayerWindowChrome 又會因為
            // preferPlayerOnly 把它叫回前景（卡在 spinner）。改回顯示資料庫視窗。
            FinderOpenBridge.preferPlayerOnly = false
            FinderOpenBridge.ensureLibraryWindowIfNeeded()
            if let library = NSApp.windows.first(where: { FinderOpenBridge.isLibraryWindow($0) }) {
                library.makeKeyAndOrderFront(nil)
            }
            DispatchQueue.main.async { [weak self] in
                self?.endPlayerPresentation()
                self?.isClosingViewer = false
            }
            return
        }
        endPlayerPresentation()
        if quitAfterClose {
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        } else {
            isClosingViewer = false
        }
        #else
        playerOccupiesWindow = false
        selectedAsset = nil
        #endif
    }

    func togglePlayerFullScreen() {
        #if os(macOS)
        HangRecorder.shared.note("fullscreen toggle (player fullscreen=\(playerWindowFullScreen))")
        lastPlayerFullScreenToggle = Date()
        DispatchQueue.main.async {
            guard let window = Self.playerNSWindow() else {
                HangRecorder.shared.note("fullscreen toggle: no player window")
                return
            }
            if window.styleMask.contains(.fullScreen) {
                // Entered through the title bar's green button: leave that native Space.
                self.madeWindowFullScreen = false
                self.playerWindowFullScreen = false
                window.toggleFullScreen(nil)
            } else if PlayerWindowBridge.isFillScreen(window) {
                self.madeWindowFullScreen = false
                self.playerWindowFullScreen = false
                PlayerWindowBridge.exitFillScreen(window)
            } else {
                // Borderless fill-screen, not a native full-screen Space: steadier on this Mac.
                self.madeWindowFullScreen = true
                self.playerWindowFullScreen = true
                PlayerWindowBridge.enterFillScreen(window)
            }
        }
        #else
        if playerOccupiesWindow {
            exitPlayerFullScreen()
        } else {
            enterPlayerFullScreen()
        }
        #endif
    }

    func enterPlayerFullScreen() {
        guard let kind = selectedAsset?.kind, kind == .video || kind == .image else { return }
        #if os(macOS)
        HangRecorder.shared.note("fullscreen enter")
        if selectedAsset != nil {
            PlayerWindowBridge.open()
        }
        DispatchQueue.main.async {
            guard let window = Self.playerNSWindow(),
                  window.styleMask.contains(.fullScreen) == false,
                  PlayerWindowBridge.isFillScreen(window) == false
            else { return }
            self.madeWindowFullScreen = true
            self.playerWindowFullScreen = true
            PlayerWindowBridge.enterFillScreen(window)
        }
        #else
        playerOccupiesWindow = true
        #endif
    }

    func exitPlayerFullScreen() {
        #if os(macOS)
        playerWindowFullScreen = false
        leaveWindowFullScreenIfNeeded()
        #else
        playerOccupiesWindow = false
        leaveWindowFullScreenIfNeeded()
        #endif
    }

    #if os(macOS)
    /// The player window, found by identifier only. Matching "any visible window that isn't the
    /// library" can pick up panels or helper windows and toggle the wrong one.
    private static func playerNSWindow() -> NSWindow? {
        NSApp.windows.first { Self.isPlayerNSWindow($0) }
    }

    /// Called by the player window's enter/exit full-screen notifications, so the in-player
    /// button stays in step with the title bar button.
    func playerWindowFullScreenDidChange(_ isFullScreen: Bool) {
        playerWindowFullScreen = isFullScreen
        if isFullScreen == false { madeWindowFullScreen = false }
    }
    #endif

    private func leaveWindowFullScreenIfNeeded() {
        #if os(macOS)
        guard madeWindowFullScreen else { return }
        HangRecorder.shared.note("fullscreen leave")
        madeWindowFullScreen = false
        DispatchQueue.main.async {
            if let window = Self.playerNSWindow() ?? NSApp.keyWindow {
                if PlayerWindowBridge.isFillScreen(window) {
                    PlayerWindowBridge.exitFillScreen(window)
                }
                if window.styleMask.contains(.fullScreen) {
                    window.toggleFullScreen(nil)
                }
            } else {
                PlayerWindowBridge.clearPresentationOptionsIfNeeded()
            }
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

    /// Always use the Mac-local Application Support folder for the index and source list.
    /// Switching between local and `/Volumes/home/MediaShelf` made sources appear/disappear.
    private static func defaultSupportDirectory() -> URL {
        let local = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("MediaShelf", isDirectory: true)
        try? FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        mergeNASSourcesIntoLocalIfNeeded(local: local)
        return local
    }

    /// One-time: pull source entries from the old NAS index so nothing is lost after we stop using it.
    private static func mergeNASSourcesIntoLocalIfNeeded(local: URL) {
        let marker = local.appendingPathComponent(".merged-nas-sources-v1")
        guard FileManager.default.fileExists(atPath: marker.path) == false else { return }
        let nasIndex = URL(fileURLWithPath: "/Volumes/home/MediaShelf/index.json")
        let localIndex = local.appendingPathComponent("index.json")
        defer {
            FileManager.default.createFile(atPath: marker.path, contents: Data())
        }
        guard FileManager.default.fileExists(atPath: nasIndex.path),
              let nasData = try? Data(contentsOf: nasIndex),
              let nasJSON = try? JSONSerialization.jsonObject(with: nasData) as? [String: Any],
              let nasSources = nasJSON["sources"] as? [[String: Any]]
        else { return }

        var localJSON: [String: Any] = [:]
        if let localData = try? Data(contentsOf: localIndex),
           let parsed = try? JSONSerialization.jsonObject(with: localData) as? [String: Any]
        {
            localJSON = parsed
        }
        var localSources = localJSON["sources"] as? [[String: Any]] ?? []
        let existingRoots = Set(localSources.compactMap { source -> String? in
            guard let uri = source["rootURI"] as? String else { return nil }
            return URL(fileURLWithPath: uri).standardizedFileURL.path
        })

        var added = false
        for source in nasSources {
            guard let uri = source["rootURI"] as? String else { continue }
            let root = URL(fileURLWithPath: uri).standardizedFileURL.path
            guard existingRoots.contains(root) == false else { continue }
            localSources.append(source)
            added = true
        }
        guard added else { return }

        localJSON["sources"] = localSources
        if localJSON["assets"] == nil { localJSON["assets"] = [] }
        if localJSON["thumbs"] == nil { localJSON["thumbs"] = [] }
        if localJSON["favorites"] == nil { localJSON["favorites"] = [] }
        if localJSON["favoriteCategories"] == nil { localJSON["favoriteCategories"] = [] }
        guard let out = try? JSONSerialization.data(withJSONObject: localJSON, options: [.prettyPrinted]),
              (try? out.write(to: localIndex, options: .atomic)) != nil
        else { return }
    }
}
