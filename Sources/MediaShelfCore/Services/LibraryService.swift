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

    public func connect(sourceId: UUID) async throws {
        guard let config = await index.source(id: sourceId) else {
            throw MediaShelfError.notFound(sourceId.uuidString)
        }
        let source = try await activate(config: config)
        try await source.connect()
    }

    public func scan(sourceId: UUID, recursive: Bool = true) async throws -> ScanProgress {
        guard let source = liveSources[sourceId] else {
            throw MediaShelfError.notConnected
        }
        let scanState = await source.connectionState
        if scanState == .idle || scanState == .offline {
            try await source.connect()
        }
        let progress = try await indexer.scan(source: source, recursive: recursive)
        return progress
    }

    public func listDirectory(sourceId: UUID, path: String) async throws -> [DirectoryEntry] {
        guard let source = liveSources[sourceId] else {
            throw MediaShelfError.notConnected
        }
        let listState = await source.connectionState
        if listState != .online && listState != .degraded {
            try await source.connect()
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

    public func processThumbnails(
        limit: Int = 16,
        priorityAssetIDs: [UUID] = [],
        onBatch: (@Sendable () async -> Void)? = nil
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

    private func drainThumbnails(
        videosOnly: Bool,
        limit: Int,
        priority: Set<UUID>,
        provider: @escaping @Sendable (UUID) async -> (any MediaSource)?,
        onBatch: (@Sendable () async -> Void)?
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
            if let onBatch { await onBatch() }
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

    /// Moves files to the system Trash and drops them from the library index.
    @discardableResult
    public func trashAssets(_ ids: [UUID]) async throws -> Int {
        var done = 0
        for id in ids {
            guard let asset = await index.asset(id: id) else { continue }
            guard let url = await localFileURL(for: asset) else {
                throw MediaShelfError.unsupported("這個來源不能刪除檔案。")
            }
            var resulting: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            let thumbPaths = await index.removeAsset(id: id)
            for path in thumbPaths {
                try? FileManager.default.removeItem(atPath: path)
            }
            done += 1
        }
        if done > 0 { try await index.save() }
        return done
    }

    /// Moves files into `destination` on disk. Keeps index entries when the folder is still under the same source.
    @discardableResult
    public func moveAssets(_ ids: [UUID], to destination: URL) async throws -> Int {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw MediaShelfError.notFound(destination.path)
        }
        var done = 0
        for id in ids {
            guard var asset = await index.asset(id: id) else { continue }
            guard let sourceURL = await localFileURL(for: asset) else {
                throw MediaShelfError.unsupported("這個來源不能移動檔案。")
            }
            let target = uniqueURL(in: destination, preferredName: sourceURL.lastPathComponent)
            try FileManager.default.moveItem(at: sourceURL, to: target)
            if let relative = await relativePath(for: target, sourceId: asset.sourceId) {
                asset.relativePath = relative
                asset.displayName = target.lastPathComponent
                await index.upsertAsset(asset)
            } else {
                let thumbPaths = await index.removeAsset(id: id)
                for path in thumbPaths {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
            done += 1
        }
        if done > 0 { try await index.save() }
        return done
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
        guard let source = liveSources[asset.sourceId] else {
            throw MediaShelfError.notConnected
        }
        let state = await source.connectionState
        if state != .online && state != .degraded {
            try await source.connect()
        }
        return try await source.readData(at: asset.relativePath, maxBytes: maxBytes)
    }

    /// Registers one file already on disk. Reuses a local folder that contains it, otherwise adds that folder as a source and indexes only this file.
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

        let parent = file.deletingLastPathComponent().standardizedFileURL
        let locals = await index.allSources().filter { $0.kind == .localFolder }
        let match = locals
            .map { source in (source, URL(fileURLWithPath: source.rootURI).standardizedFileURL) }
            .filter { _, root in
                parent.path == root.path || parent.path.hasPrefix(root.path + "/")
            }
            .max { $0.1.path.count < $1.1.path.count }

        let config: MediaSourceConfig
        let relative: String
        if let match {
            config = match.0
            relative = String(file.path.dropFirst(match.1.path.count + 1))
        } else {
            let folderName = parent.lastPathComponent.isEmpty ? "檔案" : parent.lastPathComponent
            config = try await addSource(name: folderName, kind: .localFolder, rootURI: parent.path)
            relative = file.lastPathComponent
        }

        try? await connect(sourceId: config.id)
        if let existing = await index.findAsset(sourceId: config.id, relativePath: relative) {
            return existing
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        var asset = MediaAsset(
            sourceId: config.id,
            relativePath: relative,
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
        await index.upsertAsset(asset)
        await thumbnails.enqueueVisible(assetIds: [asset.id])
        try await index.save()
        let assetID = asset.id
        Task { await processThumbnails(priorityAssetIDs: [assetID]) }
        return asset
    }

    public func localFileURL(for asset: MediaAsset) async -> URL? {
        guard let source = liveSources[asset.sourceId] else { return nil }
        return await source.localFileURL(at: asset.relativePath)
    }

    /// Seeds a demo SMB LAN source + optional local folder for first-run UX.
    public func installDemoSources(localFolder: String? = nil) async throws {
        let existing = await index.allSources()
        if existing.contains(where: { $0.kind == .smb && $0.name == "NAS · LAN (Demo)" }) == false {
            _ = try await addSource(
                name: "NAS · LAN (Demo)",
                kind: .smb,
                rootURI: "smb://nas.local/media",
                username: "demo",
                password: "demo"
            )
        }
        if existing.contains(where: { $0.kind == .webdav && $0.name == "NAS · Away (WebDAV Demo)" }) == false {
            // Not auto-connected; user fills real URL later. Stored as template-less — skip if no server.
            // Provide a bookmark-style placeholder source using local simulation via invalid host is confusing.
            // Instead only document in UI. Optional: add when user taps.
        }
        if let localFolder {
            let already = existing.contains { $0.kind == .localFolder && $0.rootURI.contains(localFolder) }
            if already == false {
                _ = try await addSource(
                    name: "本機資料夾",
                    kind: .localFolder,
                    rootURI: localFolder
                )
            }
        }
    }

    private func activate(config: MediaSourceConfig) async throws -> any MediaSource {
        if let existing = liveSources[config.id] { return existing }
        let source = try MediaSourceFactory.make(config: config, credentials: credentials)
        liveSources[config.id] = source
        return source
    }
}
