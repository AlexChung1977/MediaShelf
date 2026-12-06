import Foundation

public struct LibrarySnapshot: Sendable, Equatable {
    public var sources: [MediaSourceConfig]
    public var assets: [MediaAsset]
    public var connectionStates: [UUID: ConnectionState]

    public init(
        sources: [MediaSourceConfig] = [],
        assets: [MediaAsset] = [],
        connectionStates: [UUID: ConnectionState] = [:]
    ) {
        self.sources = sources
        self.assets = assets
        self.connectionStates = connectionStates
    }
}

public actor LibraryService {
    public let index: MediaIndexStore
    public let indexer: MediaIndexer
    public let thumbnails: ThumbnailService
    public let credentials: CredentialStore

    private var liveSources: [UUID: any MediaSource] = [:]
    private let supportDirectory: URL
    private var thumbnailBusy = false
    private var thumbnailAgain = false
    private var thumbnailsPaused = false
    private var latestThumbnailPriority: Set<UUID> = []
    /// Sources whose last connection attempt failed, mapped to when background code may dial them again.
    private var reconnectAfter: [UUID: Date] = [:]
    /// Connection attempts in flight, so concurrent callers share one dial instead of stacking more.
    private var connecting: [UUID: Task<Void, Error>] = [:]
    /// How long background work waits after a failed connection before trying that source again.
    public static let offlineRetryInterval: TimeInterval = 600

    public init(supportDirectory: URL, credentials: CredentialStore = SharedCredentialStore()) {
        self.supportDirectory = supportDirectory
        self.credentials = credentials
        let indexURL = supportDirectory.appendingPathComponent("index.json")
        let thumbDir = supportDirectory.appendingPathComponent("Thumbs", isDirectory: true)
        self.index = MediaIndexStore(fileURL: indexURL)
        self.indexer = MediaIndexer(index: index)
        self.thumbnails = ThumbnailService(index: index, cacheDirectory: thumbDir)
    }

    public func bootstrap() async throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try await index.load()
        for source in await index.allSources() {
            _ = try? await activate(config: source)
        }
    }

    /// Writes index changes that were deferred for background batching (see `MediaIndexStore.scheduleSave`).
    public func flushIndex() async {
        try? await index.flush()
    }

    public func snapshot(
        sourceId: UUID? = nil,
        kind: MediaKind? = nil,
        pathPrefix: String? = nil
    ) async -> LibrarySnapshot {
        let sources = await index.allSources()
        let assets = await index.assets(sourceId: sourceId, kind: kind, pathPrefix: pathPrefix)
        var states: [UUID: ConnectionState] = [:]
        for source in sources {
            if let live = liveSources[source.id] {
                states[source.id] = await live.connectionState
            } else {
                states[source.id] = .idle
            }
        }
        return LibrarySnapshot(sources: sources, assets: assets, connectionStates: states)
    }

    @discardableResult
    public func addSource(
        name: String,
        kind: SourceKind,
        rootURI: String,
        username: String? = nil,
        password: String? = nil
    ) async throws -> MediaSourceConfig {
        let account: String? = {
            guard password != nil else { return nil }
            return "mediashelf.\(kind.rawValue).\(UUID().uuidString)"
        }()
        if let password, let account {
            try credentials.savePassword(password, account: account)
        }

        let config = MediaSourceConfig(
            name: name,
            kind: kind,
            rootURI: rootURI,
            username: username,
            credentialAccount: account
        )
        await index.upsertSource(config)
        try await index.save()
        _ = try await activate(config: config)
        return config
    }

    public func removeSource(id: UUID) async throws {
        if let live = liveSources.removeValue(forKey: id) {
            await live.disconnect()
        }
        if let config = await index.source(id: id), let account = config.credentialAccount {
            try? credentials.deletePassword(account: account)
        }
        for path in await index.thumbFilePaths(sourceId: id) {
            try? FileManager.default.removeItem(atPath: path)
        }
        await index.deleteSource(id: id)
        try await index.save()
    }

    public func reorderSources(_ ids: [UUID]) async throws {
        await index.reorderSources(ids)
        try await index.save()
    }

    /// Connects a source. `force` is for explicit user actions (the 連線 button); background callers
    /// leave it false and are held off for `offlineRetryInterval` after a failure.
    public func connect(sourceId: UUID, force: Bool = false) async throws {
        guard let config = await index.source(id: sourceId) else {
            throw MediaShelfError.notFound(sourceId.uuidString)
        }
        _ = try await activate(config: config)
        try await ensureConnected(sourceId: sourceId, force: force)
    }

    /// Single gate for every network dial. Concurrent callers join the attempt already in flight,
    /// and after a failure background callers get `sourceOffline` without touching the network
    /// until the retry interval passes. An explicit user action passes `force: true` to bypass it.
    private func ensureConnected(sourceId: UUID, force: Bool = false) async throws {
        guard let source = liveSources[sourceId] else {
            throw MediaShelfError.notConnected
        }
        let state = await source.connectionState
        if state == .online || state == .degraded { return }
        if let attempt = connecting[sourceId] {
            try await attempt.value
            return
        }
        if force == false, let retryAt = reconnectAfter[sourceId], Date() < retryAt {
            throw MediaShelfError.sourceOffline(source.config.name)
        }
        let attempt = Task { try await source.connect() }
        connecting[sourceId] = attempt
        do {
            try await attempt.value
            reconnectAfter[sourceId] = nil
        } catch {
            reconnectAfter[sourceId] = Date().addingTimeInterval(Self.offlineRetryInterval)
            connecting[sourceId] = nil
            throw error
        }
        connecting[sourceId] = nil
    }

    public func scan(sourceId: UUID, recursive: Bool = true, forceReconnect: Bool = false) async throws -> ScanProgress {
        guard liveSources[sourceId] != nil else {
            throw MediaShelfError.notConnected
        }
        try await ensureConnected(sourceId: sourceId, force: forceReconnect)
        guard let source = liveSources[sourceId] else {
            throw MediaShelfError.notConnected
        }
        var progress = try await indexer.scan(source: source, recursive: recursive)
        // Listing can lag on NAS — also drop index rows whose files are gone on disk.
        let pruned = try await pruneMissingAssets(sourceId: sourceId, save: false)
        progress.removedAssets += pruned
        await purgeOrphanThumbFiles()
        if progress.removedAssets > 0 || pruned > 0 {
            try await index.save()
        }
        return progress
    }

    /// Whether an item's file is on disk. `.unknown` means the source can't be checked right now
    /// (offline NAS, WebDAV, simulated), so the item must not be treated as gone.
    public enum AssetFileStatus: Sendable, Equatable {
        case present
        case missing
        case unknown
    }

    public func fileStatus(of asset: MediaAsset) async -> AssetFileStatus {
        guard let source = liveSources[asset.sourceId],
              let root = await source.localFileURL(at: "")
        else { return .unknown }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return .unknown }
        // With the root reachable, a file that can't be found is really gone.
        guard let url = await localFileURL(for: asset) else { return .missing }
        return FileManager.default.fileExists(atPath: url.path) ? .present : .missing
    }

    /// Removes one item from the library (not from disk), along with its posters.
    public func removeAssetFromLibrary(id: UUID) async throws {
        let thumbPaths = await index.removeAsset(id: id)
        await thumbnails.purgeFiles(assetId: id, recordedPaths: thumbPaths)
        await index.saveSoon()
    }

    /// Drops library items whose files no longer exist, and deletes their thumbnails.
    @discardableResult
    public func pruneMissingAssets(sourceId: UUID? = nil, save: Bool = true) async throws -> Int {
        let candidates: [MediaAsset]
        if let sourceId {
            candidates = await index.assets(sourceId: sourceId)
        } else {
            candidates = await index.assets()
        }
        var removed = 0
        // A source only counts as checkable while its root is reachable on disk. An unmounted
        // NAS, a WebDAV source, or a simulated source has no local root — never treat "can't
        // look" as "file is gone", or one offline share would wipe its whole index.
        var checkable: [UUID: Bool] = [:]
        for asset in candidates {
            if checkable[asset.sourceId] == nil {
                if let source = liveSources[asset.sourceId],
                   let root = await source.localFileURL(at: "") {
                    var isDirectory: ObjCBool = false
                    checkable[asset.sourceId] = FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory)
                        && isDirectory.boolValue
                } else {
                    checkable[asset.sourceId] = false
                }
            }
            guard checkable[asset.sourceId] == true else { continue }
            let url = await localFileURL(for: asset)
            let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            guard exists == false else { continue }
            let thumbPaths = await index.removeAsset(id: asset.id)
            await thumbnails.purgeFiles(assetId: asset.id, recordedPaths: thumbPaths)
            removed += 1
        }
        if save {
            await purgeOrphanThumbFiles()
            if removed > 0 {
                try await index.save()
            }
        }
        return removed
    }

    public func purgeOrphanThumbFiles() async {
        let known = Set(await index.assets().map(\.id))
        _ = await thumbnails.purgeOrphanFiles(knownAssetIDs: known)
    }

    public func listDirectory(sourceId: UUID, path: String) async throws -> [DirectoryEntry] {
        try await ensureConnected(sourceId: sourceId)
        guard let source = liveSources[sourceId] else {
            throw MediaShelfError.notConnected
        }
        return try await source.listDirectory(at: path)
    }

    /// Adds media from a folder listing to the index without scanning the rest of the source.
    @discardableResult
    public func importListedMedia(sourceId: UUID, entries: [DirectoryEntry]) async throws -> Int {
        guard let source = liveSources[sourceId] else { return 0 }
        return try await indexer.importEntries(source: source, entries: entries)
    }

    /// Holds background thumbnail reads so the viewer gets the whole NAS link.
    public func setThumbnailsPaused(_ paused: Bool) {
        thumbnailsPaused = paused
    }

    /// True when grid posters are still waiting to be generated (no work means no status message).
    public func hasPendingThumbnails() async -> Bool {
        await index.pendingThumbs(limit: 1, variants: [.grid]).isEmpty == false
    }

    public func processThumbnails(
        limit: Int = 16,
        priorityAssetIDs: [UUID] = [],
        onBatch: (@Sendable ([UUID]) async -> Void)? = nil
    ) async {
        latestThumbnailPriority = Set(priorityAssetIDs)
        if thumbnailBusy {
            thumbnailAgain = true
            return
        }
        thumbnailBusy = true
        defer { thumbnailBusy = false }
        let provider: @Sendable (UUID) async -> (any MediaSource)? = { [weak self] id in
            await self?.liveSources[id]
        }
        repeat {
            thumbnailAgain = false
            let priority = latestThumbnailPriority
            await drainThumbnails(videosOnly: false, limit: limit, priority: priority, provider: provider, onBatch: onBatch)
            await thumbnails.requeueUnusableVideoPosters(sourceProvider: provider)
            await drainThumbnails(videosOnly: true, limit: min(limit, 8), priority: priority, provider: provider, onBatch: onBatch)
        } while thumbnailAgain
    }

    /// Drops near-black / near-white video posters once so generation can pick a better frame.
    @discardableResult
    public func requeueBlankVideoPosters() async -> Int {
        let provider: @Sendable (UUID) async -> (any MediaSource)? = { [weak self] id in
            await self?.liveSources[id]
        }
        return await thumbnails.requeueBlankVideoPosters(sourceProvider: provider)
    }

    private func drainThumbnails(
        videosOnly: Bool,
        limit: Int,
        priority: Set<UUID>,
        provider: @escaping @Sendable (UUID) async -> (any MediaSource)?,
        onBatch: (@Sendable ([UUID]) async -> Void)?
    ) async {
        var spins = 0
        while spins < 500 {
            while thumbnailsPaused {
                try? await Task.sleep(for: .milliseconds(500))
            }
            let done = await thumbnails.processQueue(
                sourceProvider: provider,
                limit: limit,
                variants: [.grid],
                videosOnly: videosOnly,
                priorityAssetIDs: priority
            )
            if done == 0 { break }
            spins += 1
            let updated = await thumbnails.takeUpdatedAssetIDs()
            if let onBatch { await onBatch(updated) }
        }
    }

    public func favoriteIDs() async -> [UUID] {
        await index.favoriteIDs()
    }

    public func favoriteCategories() async -> [FavoriteCategory] {
        await index.allFavoriteCategories()
    }

    public func favoriteAssets(categoryId: UUID? = nil, kind: MediaKind? = nil) async -> [MediaAsset] {
        let ids: [UUID]
        if let categoryId {
            ids = await index.categoryAssetIDs(categoryId)
        } else {
            ids = await index.favoriteIDs()
        }
        var items: [MediaAsset] = []
        for id in ids {
            if let asset = await index.asset(id: id) {
                if let kind, asset.kind != kind { continue }
                items.append(asset)
            }
        }
        return items
    }

    /// Every directory that contains indexed media for this source, including intermediate parents.
    public func folderPaths(sourceId: UUID) async -> [String] {
        let assets = await index.assets(sourceId: sourceId)
        var paths = Set<String>()
        for asset in assets {
            var path = (asset.relativePath as NSString).deletingLastPathComponent
            while path != ".", path.isEmpty == false {
                paths.insert(path)
                let parent = (path as NSString).deletingLastPathComponent
                if parent == path { break }
                path = parent
            }
        }
        return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    @discardableResult
    public func toggleFavorite(assetId: UUID, categoryId: UUID? = nil) async throws -> Bool {
        let isFavorite = await index.toggleFavorite(assetId: assetId, categoryId: categoryId)
        try await index.save()
        return isFavorite
    }

    @discardableResult
    public func setFavoriteMembership(assetId: UUID, categoryId: UUID, included: Bool) async throws -> Bool {
        let isFavorite = await index.setMembership(assetId: assetId, categoryId: categoryId, included: included)
        try await index.save()
        return isFavorite
    }

    @discardableResult
    public func addFavoriteCategory(name: String) async throws -> FavoriteCategory? {
        guard let category = await index.addCategory(name: name) else { return nil }
        try await index.save()
        return category
    }

    public func renameFavoriteCategory(id: UUID, name: String) async throws {
        await index.renameCategory(id: id, name: name)
        try await index.save()
    }

    public func deleteFavoriteCategory(id: UUID) async throws {
        await index.deleteCategory(id: id)
        try await index.save()
    }

    public func thumbPath(assetId: UUID, variant: ThumbVariant) async -> String? {
        await thumbnails.thumbURL(assetId: assetId, variant: variant)?.path
    }

    /// Moves files to the system Trash (or deletes them on volumes without Trash) and drops them from the index.
    @discardableResult
    public func trashAssets(_ ids: [UUID]) async throws -> Int {
        var done = 0
        var lastError: Error?
        for id in ids {
            guard let asset = await index.asset(id: id) else { continue }
            guard let url = await localFileURL(for: asset) else {
                throw MediaShelfError.unsupported("這個來源不能刪除檔案。")
            }
            do {
                // File I/O off the main actor so a busy NAS file cannot stall the UI.
                try await Task.detached(priority: .userInitiated) {
                    try Self.removeFileFromDisk(url)
                }.value
            } catch {
                lastError = error
                // Retry once after a short pause — AVPlayer / SMB can keep the handle briefly.
                try? await Task.sleep(for: .milliseconds(350))
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.removeFileFromDisk(url)
                    }.value
                } catch {
                    lastError = error
                    continue
                }
            }
            let thumbPaths = await index.removeAsset(id: id)
            await thumbnails.purgeFiles(assetId: id, recordedPaths: thumbPaths)
            done += 1
        }
        if done > 0 { await index.saveSoon() }
        if done == 0 {
            throw lastError ?? MediaShelfError.unsupported("無法刪除檔案。")
        }
        return done
    }

    /// Prefer Trash; fall back to permanent delete when the volume (often NAS SMB) has no Trash.
    private static func removeFileFromDisk(_ url: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }

        var trashError: Error?
        do {
            var resulting: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            trashError = error
        }

        if fm.fileExists(atPath: url.path) {
            var coordinateError: NSError?
            var deleteError: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &coordinateError) { coordinated in
                do {
                    try fm.removeItem(at: coordinated)
                } catch {
                    deleteError = error
                }
            }
            if let coordinateError { throw coordinateError }
            if let deleteError { throw deleteError }
        }

        if fm.fileExists(atPath: url.path) {
            throw trashError ?? MediaShelfError.unsupported("無法刪除檔案（可能仍被占用或無權限）。")
        }
    }

    /// Moves files into `destination` on disk.
    /// Reassigns the index entry to any existing local source that covers the new path.
    /// Never creates a new sidebar source for the destination folder.
    /// `onProgress` reports byte-level progress (bytes copied, speed, files finished) while moving.
    /// Moves inside one volume are instant renames; moves across volumes (e.g. Mac → NAS) are
    /// streamed in chunks so large files report real progress.
    @discardableResult
    public func moveAssets(
        _ ids: [UUID],
        to destination: URL,
        onProgress: (@Sendable (MoveProgress) -> Void)? = nil
    ) async throws -> Int {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw MediaShelfError.notFound(destination.path)
        }

        // Plan up front so the total byte count is known before the first byte moves.
        var plan: [(id: UUID, name: String, source: URL, size: Int64)] = []
        for id in ids {
            guard let asset = await index.asset(id: id) else { continue }
            guard let sourceURL = await localFileURL(for: asset) else {
                throw MediaShelfError.unsupported("這個來源不能移動檔案。")
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?
                .flatMap { $0 }?.int64Value ?? asset.byteSize
            plan.append((id, asset.displayName, sourceURL, size))
        }
        let totalFiles = plan.count
        let totalBytes = plan.reduce(Int64(0)) { $0 + max($1.size, 0) }
        let reporter = MoveProgressReporter(totalFiles: totalFiles, totalBytes: totalBytes, sink: onProgress)
        reporter.start()

        var done = 0
        var lastError: Error?
        var finishedBytes: Int64 = 0
        for (offset, item) in plan.enumerated() {
            guard var asset = await index.asset(id: item.id) else { continue }
            let id = item.id
            let name = item.name
            let sourceURL = item.source
            reporter.beginFile(index: offset, name: name, bytesBefore: finishedBytes)
            let target = uniqueURL(in: destination, preferredName: sourceURL.lastPathComponent)
            do {
                try await Self.moveFileOnDisk(from: sourceURL, to: target) { copied in
                    reporter.update(copiedInFile: copied)
                }
            } catch {
                lastError = error
                try? await Task.sleep(for: .milliseconds(400))
                do {
                    try await Self.moveFileOnDisk(from: sourceURL, to: target) { copied in
                        reporter.update(copiedInFile: copied)
                    }
                } catch {
                    lastError = error
                    finishedBytes += max(item.size, 0)
                    reporter.endFile(index: offset, bytesAfter: finishedBytes)
                    continue
                }
            }
            finishedBytes += max(item.size, 0)
            reporter.endFile(index: offset, bytesAfter: finishedBytes)
            if let home = await coveringLocalSource(for: target) {
                let leftOriginalSource = home.config.id != asset.sourceId
                asset.sourceId = home.config.id
                asset.relativePath = home.relativePath
                asset.displayName = target.lastPathComponent
                await index.upsertAsset(asset)
                _ = try? await activate(config: home.config)
                // Path changed — drop old posters so the grid cannot show a stale image.
                if leftOriginalSource {
                    await thumbnails.purgeFiles(assetId: id)
                }
            } else {
                // Destination is outside every library source — keep the file, drop the index row.
                let thumbPaths = await index.removeAsset(id: id)
                await thumbnails.purgeFiles(assetId: id, recordedPaths: thumbPaths)
            }
            done += 1
        }
        reporter.finish()
        if done > 0 { await index.saveSoon() }
        if done == 0 {
            throw lastError ?? MediaShelfError.unsupported("無法移動檔案。")
        }
        return done
    }

    /// Moves one file. Same volume → rename. Different volume → chunked copy with progress, then delete source.
    private static func moveFileOnDisk(
        from source: URL,
        to destination: URL,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                throw MediaShelfError.io("目標已有同名檔案。")
            }
            if sameVolume(source, destination.deletingLastPathComponent()) {
                try renameCoordinated(from: source, to: destination)
                let size = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?
                    .flatMap { $0 }?.int64Value ?? 0
                onBytes(size)
                return
            }
            try copyWithProgress(from: source, to: destination, onBytes: onBytes)
        }.value
    }

    private static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey]
        guard let first = try? a.resourceValues(forKeys: keys).volumeIdentifier as? NSObject,
              let second = try? b.resourceValues(forKeys: keys).volumeIdentifier as? NSObject
        else { return false }
        return first.isEqual(second)
    }

    private static func renameCoordinated(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        var coordinateError: NSError?
        var moveError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: source,
            options: .forMoving,
            writingItemAt: destination,
            options: .forReplacing,
            error: &coordinateError
        ) { src, dst in
            do {
                try fm.moveItem(at: src, to: dst)
            } catch {
                moveError = error
            }
        }
        if let coordinateError { throw coordinateError }
        if let moveError { throw moveError }
        if fm.fileExists(atPath: source.path) {
            throw MediaShelfError.io("檔案仍被占用，無法移動。")
        }
    }

    /// Streams the file in 8 MB chunks into a `.partial` file, verifies the size, renames it
    /// into place, and only then removes the source — a failure never loses the original.
    private static func copyWithProgress(
        from source: URL,
        to destination: URL,
        onBytes: @Sendable (Int64) -> Void
    ) throws {
        let fm = FileManager.default
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).mediashelf-partial")
        try? fm.removeItem(at: partial)
        guard fm.createFile(atPath: partial.path, contents: nil) else {
            throw MediaShelfError.io("無法在目標資料夾建立檔案（可能沒有寫入權限）。")
        }
        let expected = (try? fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?
            .flatMap { $0 }?.int64Value ?? 0
        do {
            let input = try FileHandle(forReadingFrom: source)
            let output = try FileHandle(forWritingTo: partial)
            defer {
                try? input.close()
                try? output.close()
            }
            var copied: Int64 = 0
            let chunk = 8 * 1024 * 1024
            while true {
                let data = try autoreleasepool { try input.read(upToCount: chunk) ?? Data() }
                if data.isEmpty { break }
                try output.write(contentsOf: data)
                copied += Int64(data.count)
                onBytes(copied)
            }
            try output.synchronize()
            if expected > 0, copied != expected {
                throw MediaShelfError.io("複製的大小不符（\(copied) / \(expected)），已保留原檔。")
            }
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        do {
            try fm.moveItem(at: partial, to: destination)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        if let date = (try? fm.attributesOfItem(atPath: source.path))?[.modificationDate] as? Date {
            try? fm.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
        }
        do {
            try fm.removeItem(at: source)
        } catch {
            // Could not remove the original — undo the copy so there are not two files.
            try? fm.removeItem(at: destination)
            throw MediaShelfError.io("已複製但無法刪除原檔，已還原：\(error.localizedDescription)")
        }
    }

    private func relativePath(for file: URL, sourceId: UUID) async -> String? {
        guard let source = liveSources[sourceId],
              let root = await source.localFileURL(at: "")
        else { return nil }
        let rootPath = root.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        guard filePath == rootPath || filePath.hasPrefix(rootPath + "/") else { return nil }
        if filePath == rootPath { return "" }
        return String(filePath.dropFirst(rootPath.count + 1))
    }

    /// Longest source whose local folder contains `file` (local folders and mounted SMB shares).
    /// A file moved into an SMB folder stays in the library instead of being dropped with its favorites.
    private func coveringLocalSource(for file: URL) async -> (config: MediaSourceConfig, relativePath: String)? {
        let filePath = file.standardizedFileURL.path
        var candidates: [(config: MediaSourceConfig, root: URL)] = []
        for config in await index.allSources() {
            guard let root = localRoot(for: config) else { continue }
            candidates.append((config, root))
        }
        let match = candidates
            .filter { _, root in
                filePath == root.path || filePath.hasPrefix(root.path + "/")
            }
            .max { $0.root.path.count < $1.root.path.count }
        guard let match else { return nil }
        let relative: String
        if filePath == match.root.path {
            relative = ""
        } else {
            relative = String(filePath.dropFirst(match.root.path.count + 1))
        }
        return (match.config, relative)
    }

    /// Folder on this Mac that holds the source's files, or nil when it is not reachable as a local path.
    private func localRoot(for config: MediaSourceConfig) -> URL? {
        switch config.kind {
        case .localFolder:
            return URL(fileURLWithPath: config.rootURI).standardizedFileURL
        case .smb:
            #if os(macOS)
            // Mounted shares appear under /Volumes/<share>; this matches SMBSource.localFileURL.
            guard let location = try? SMBLocation.parse(uri: config.rootURI) else { return nil }
            let volume = URL(fileURLWithPath: "/Volumes/\(location.share)", isDirectory: true)
            guard FileManager.default.fileExists(atPath: volume.path) else { return nil }
            let root = location.pathInsideShare.isEmpty
                ? volume
                : volume.appendingPathComponent(location.pathInsideShare, isDirectory: true)
            return root.standardizedFileURL
            #else
            return nil
            #endif
        default:
            return nil
        }
    }

    private func uniqueURL(in directory: URL, preferredName: String) -> URL {
        let base = (preferredName as NSString).deletingPathExtension
        let ext = (preferredName as NSString).pathExtension
        var candidate = directory.appendingPathComponent(preferredName)
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            candidate = directory.appendingPathComponent(name)
            index += 1
        }
        return candidate
    }

    public func contents(of asset: MediaAsset, maxBytes: Int? = nil) async throws -> Data {
        try await ensureConnected(sourceId: asset.sourceId)
        guard let source = liveSources[asset.sourceId] else {
            throw MediaShelfError.notConnected
        }
        return try await source.readData(at: asset.relativePath, maxBytes: maxBytes)
    }

    /// Registers one file already on disk under an existing local source.
    /// If no library source covers the file, plays it via a session-only source
    /// that is **not** added to the sidebar (avoids littering sources like "11").
    public func adoptFile(at url: URL) async throws -> MediaAsset {
        let file = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), isDirectory.boolValue == false else {
            throw MediaShelfError.notFound(file.path)
        }
        let kind = MediaKindDetector.detect(fileName: file.lastPathComponent)
        guard kind == .image || kind == .video else {
            throw MediaShelfError.unsupported(file.lastPathComponent)
        }

        if let home = await coveringLocalSource(for: file) {
            try? await connect(sourceId: home.config.id)
            if let existing = await index.findAsset(sourceId: home.config.id, relativePath: home.relativePath) {
                return existing
            }
            let asset = await makeAsset(
                sourceId: home.config.id,
                relativePath: home.relativePath,
                file: file,
                kind: kind
            )
            await index.upsertAsset(asset)
            await thumbnails.enqueueVisible(assetIds: [asset.id])
            try await index.save()
            let assetID = asset.id
            Task { await processThumbnails(priorityAssetIDs: [assetID]) }
            return asset
        }

        // Outside every source: session playback only — never create a sidebar source.
        let parent = file.deletingLastPathComponent().standardizedFileURL
        let config = MediaSourceConfig(
            name: "外部檔案",
            kind: .localFolder,
            rootURI: parent.path
        )
        liveSources[config.id] = LocalFolderSource(config: config)
        try await liveSources[config.id]?.connect()
        return await makeAsset(
            sourceId: config.id,
            relativePath: file.lastPathComponent,
            file: file,
            kind: kind
        )
    }

    private func makeAsset(
        sourceId: UUID,
        relativePath: String,
        file: URL,
        kind: MediaKind
    ) async -> MediaAsset {
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        var asset = MediaAsset(
            sourceId: sourceId,
            relativePath: relativePath,
            displayName: file.lastPathComponent,
            kind: kind,
            byteSize: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
            modifiedAt: attrs?[.modificationDate] as? Date ?? Date()
        )
        if kind == .image, let info = MediaImaging.probeImage(url: file) {
            asset.width = info.pixelWidth
            asset.height = info.pixelHeight
            asset.hdrKind = info.hdrKind
            asset.colorPrimaries = info.colorPrimaries
        } else if kind == .video, let info = await MediaImaging.probeVideo(url: file) {
            asset.hdrKind = info.hdrKind
            asset.durationSeconds = info.durationSeconds
        }
        return asset
    }

    public func localFileURL(for asset: MediaAsset) async -> URL? {
        guard let source = liveSources[asset.sourceId] else { return nil }
        return await source.localFileURL(at: asset.relativePath)
    }

    /// Optional local folder for tests / CLI. Does not add simulated SMB hosts.
    public func installDemoSources(localFolder: String? = nil) async throws {
        guard let localFolder else { return }
        let existing = await index.allSources()
        let already = existing.contains { $0.kind == .localFolder && $0.rootURI.contains(localFolder) }
        if already == false {
            _ = try await addSource(
                name: "本機資料夾",
                kind: .localFolder,
                rootURI: localFolder
            )
        }
    }

    private func activate(config: MediaSourceConfig) async throws -> any MediaSource {
        if let existing = liveSources[config.id] { return existing }
        #if os(macOS)
        // After the share is mounted, browse it as a local /Volumes folder.
        // That avoids the slow per-file SMB metadata calls of a remote client path.
        if config.kind == .smb,
           let location = try? SMBLocation.parse(uri: config.rootURI),
           location.host.lowercased() != "nas.local"
        {
            let password: String? = {
                guard let account = config.credentialAccount else { return nil }
                return try? credentials.loadPassword(account: account)
            }()
            let transport = MountedSMBTransport()
            try await transport.connect(
                host: location.host,
                share: location.share,
                username: config.username,
                password: password
            )
            var path = "/Volumes/\(location.share)"
            if location.pathInsideShare.isEmpty == false {
                path += "/" + location.pathInsideShare
            }
            let folder = MediaSourceConfig(
                id: config.id,
                name: config.name,
                kind: .localFolder,
                rootURI: path,
                username: config.username,
                credentialAccount: config.credentialAccount,
                createdAt: config.createdAt,
                lastScanAt: config.lastScanAt
            )
            let source = LocalFolderSource(config: folder)
            liveSources[config.id] = source
            return source
        }
        #endif
        let source = try MediaSourceFactory.make(config: config, credentials: credentials)
        liveSources[config.id] = source
        return source
    }
}
